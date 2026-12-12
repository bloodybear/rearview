"""Run a prepared local engine on the same model inputs as Lab.swift. No network inference."""
import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import resource
import time
import sys

OUTPUT = sys.stdout
os.environ['HF_HUB_OFFLINE'] = '1'
os.environ['TOKENIZERS_PARALLELISM'] = 'false'


def ms():
    return time.monotonic_ns() / 1e6


def peak():
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1048576  # macOS bytes


def emit(**data):
    print(json.dumps(data, ensure_ascii=False), file=OUTPUT, flush=True)


class AIHub:
    def __init__(self, args):
        import numpy as np
        import onnxruntime as ort
        from transformers import BertJapaneseTokenizer, PreTrainedTokenizerFast
        root = args.models / 'aihub'
        self.np = np
        self.source = BertJapaneseTokenizer.from_pretrained(root / 'src_tokenizer')
        self.target = PreTrainedTokenizerFast.from_pretrained(root / 'trg_tokenizer')
        config = json.loads((root / 'config.json').read_text())
        self.first = config['decoder_start_token_id']
        self.eos = config['decoder']['eos_token_id']
        self.max_length = config['encoder']['max_position_embeddings']
        directory = root / ('onnx' if args.engine == 'aihub' else 'onnxq')
        options = ort.SessionOptions()
        options.intra_op_num_threads = args.threads
        options.inter_op_num_threads = 1
        options.add_session_config_entry('session.intra_op.allow_spinning', '0')
        backends = ['CPUExecutionProvider']
        if args.device == 'coreml':
            if 'CoreMLExecutionProvider' not in ort.get_available_providers():
                raise ValueError('No CoreML EP installed')
            backends.insert(0, ('CoreMLExecutionProvider', {'ModelFormat': 'MLProgram'}))

        def load(name):
            session = ort.InferenceSession(str(directory / (name+'_model.onnx')), options, providers=backends)
            if args.device == 'coreml' and 'CoreMLExecutionProvider' not in session.get_providers():
                raise ValueError('CoreML EP failed to initialize')
            return session
        self.encoder = load('encoder')
        self.decoder = load('decoder')
        self.cached = load('decoder_with_past')
        self.inputs = {s: {i.name for i in s.get_inputs()} for s in (self.encoder, self.decoder, self.cached)}
        self.outputs = {s: [o.name for o in s.get_outputs()] for s in self.inputs}
        self.masked = all('encoder_attention_mask' in self.inputs[s] for s in (self.decoder, self.cached))

    def run(self, texts, receive):
        np = self.np
        tokens = self.source(texts, return_token_type_ids=False)['input_ids']
        groups = defaultdict(list)
        for i, ids in enumerate(tokens):
            if len(ids) > self.max_length:
                raise ValueError(f'input too long: {len(ids)}')
            # Do not let padded tokens influence cross-attention on an export without a decoder mask.
            groups[0 if self.masked else len(ids)].append(i)
        for members in groups.values():
            n = max(len(tokens[i]) for i in members)
            lengths = np.array([len(tokens[i]) for i in members])
            mask = (np.arange(n)[None, :] < lengths[:, None]).astype(np.int64)
            ids = np.array([tokens[i] + [self.source.pad_token_id]*(n-len(tokens[i])) for i in members], dtype=np.int64)
            fields = {'input_ids': ids, 'attention_mask': mask, 'token_type_ids': np.zeros_like(ids)}
            state = self.encoder.run(None, {k: fields[k] for k in self.inputs[self.encoder]})[0]
            output = [[] for _ in members]
            done = set()
            past = {}
            token = np.full((len(members), 1), self.first, dtype=np.int64)
            for step in range(min(500, max(48, 3*n+16))):
                session = self.cached if step else self.decoder
                args = dict(input_ids=token, encoder_hidden_states=state, encoder_attention_mask=mask, **past)
                values = session.run(None, {k: args[k] for k in self.inputs[session]})
                fields = dict(zip(self.outputs[session], values))
                token = fields['logits'][:, -1, :].argmax(-1).reshape(-1, 1).astype(np.int64)
                past = {k.replace('present.', 'past_key_values.'): v for k, v in fields.items()
                        if k.startswith('present.')}
                for i, value in enumerate(token[:, 0].tolist()):
                    if i in done:
                        continue
                    if value == self.eos:
                        done.add(i)
                        receive(members[i], self.target.decode(output[i]), None)
                    else:
                        output[i].append(value)
                if len(done) == len(members):
                    break
            for i in set(range(len(members))) - done:
                receive(members[i], self.target.decode(output[i]), 'length_limit')


class M2M:
    def __init__(self, args):
        from transformers import M2M100Tokenizer
        import ctranslate2 as ct
        self.tokenizer = M2M100Tokenizer.from_pretrained(args.models / 'm2m', src_lang='ja', tgt_lang='ko')
        self.beam = args.beam
        self.translator = ct.Translator(str(args.models / 'ct2'), device=args.device, compute_type=args.compute,
                                        inter_threads=1, intra_threads=args.threads)
        self.actual = self.translator.compute_type

    def run(self, texts, receive):
        src = [self.tokenizer.convert_ids_to_tokens(self.tokenizer.encode(t)) for t in texts]
        if any(len(t) > 1024 for t in src):
            raise ValueError('input too long')
        target = self.tokenizer.get_lang_token('ko')
        cap = min(512, max(48, 3 * max(map(len, src)) + 16))
        results = self.translator.translate_batch(src, target_prefix=[[target] for _ in src],
                                                  beam_size=self.beam, max_input_length=0, max_decoding_length=cap)
        for index, item in enumerate(results):
            raw = item.hypotheses[0]
            if not raw or raw[0] != target:
                raise ValueError('unexpected target prefix')
            output = self.tokenizer.decode(self.tokenizer.convert_tokens_to_ids(raw[1:]), skip_special_tokens=False)
            receive(index, output, 'length_limit' if len(raw) >= cap else None)


class Hy:
    def __init__(self, args):
        from mlx_lm import load, batch_generate, stream_generate
        self.model, self.tokenizer = load(str(args.models / 'hy'))
        self.batch = batch_generate
        self.stream = stream_generate

    def run(self, texts, receive):
        prompts = []
        for text in texts:
            prompt = ('Translate the following text into Korean. Note that you should only output '
                      'the translated result without any additional explanation:\n\n' + text)
            prompts.append(self.tokenizer.apply_chat_template(
                [{'role': 'user', 'content': prompt}], add_generation_prompt=True, tokenize=True))
        limits = [min(1024, max(48, 3*len(t)+16)) for t in texts]
        if len(prompts) == 1:
            parts = []
            for response in self.stream(self.model, self.tokenizer, prompt=prompts[0], max_tokens=limits[0]):
                parts.append(response.text)
            receive(0, ''.join(parts), 'length_limit' if response.finish_reason == 'length' else None)
        else:
            batch = self.batch(self.model, self.tokenizer, prompts, max_tokens=limits, return_token_ids=True)
            for i, text in enumerate(batch.texts):
                receive(i, text, 'length_limit' if len(batch.token_ids[i]) >= limits[i] else None)


def measure(engine, name, batch, size, r, origin):
    texts = [t for x in batch for t in x['segments']]
    outputs, times, errors = ['']*len(texts), [-1]*len(texts), {}
    cpu = time.process_time()
    start = ms()

    def receive(i, text, error):
        if times[i] != -1:
            raise ValueError('duplicate response')
        outputs[i], times[i] = text, ms()-start
        if error:
            errors[i] = error

    engine.run(texts, receive)
    total = ms()-start
    if -1 in times:
        raise ValueError('incomplete response')
    emit(event='batch', engine=name, size=size, round=r, ids=[e['id'] for e in batch], ms=total, out=outputs,
         elapsed=times, cpu=(time.process_time()-cpu)*1000, peakMB=peak(), errors=errors, offset=start-origin)


if __name__ == '__main__':
    # Core ML may log native framework diagnostics on stdout during model loading.
    OUTPUT = os.fdopen(os.dup(sys.stdout.fileno()), 'w')
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('engine', choices=['aihub', 'aihubq', 'm2m', 'hy'])
    p.add_argument('file', type=Path)
    p.add_argument('--models', type=Path, default=Path('.local/mt/models'))
    p.add_argument('--device', default='cpu', choices=['cpu', 'mps', 'coreml'])
    p.add_argument('--compute', default='int8')
    p.add_argument('--threads', type=int, default=4)
    p.add_argument('--beam', type=int, default=1)
    p.add_argument('--rounds', type=int, default=1)
    p.add_argument('--sizes', default='1,8')
    p.add_argument('--limit', type=int)
    args = p.parse_args()
    rows = json.loads(args.file.read_text())[:args.limit]
    if not all(x['direction'] == 'ja-ko' and x['segments'] and x['eligible'] for x in rows):
        raise ValueError('use the product-filtered lab corpus')
    sizes = list(map(int, args.sizes.split(',')))
    if not sizes or min(sizes) <= 0 or args.rounds <= 0:
        p.error('positive sizes and rounds required')
    load_start = ms()
    engine = {'m2m': M2M, 'hy': Hy, 'aihub': AIHub, 'aihubq': AIHub}[args.engine](args)
    ready = ms()
    warm = []
    engine.run(['翻訳の速度を調べています。'], lambda i, text, err: warm.append([text, err]))
    emit(event='startup', engine=args.engine, prepare=ready-load_start, first=ms()-ready, warm=warm, peakMB=peak(),
         threads=args.threads, device='mlx' if args.engine == 'hy' else args.device,
         compute=getattr(engine, 'actual', None), beam=args.beam, masked=getattr(engine, 'masked', None))
    if os.getenv('REARVIEW_LAB_BARRIER') == '1' and input() != 'start':
        raise ValueError('expected start signal')
    origin = ms()
    for r in range(args.rounds):
        for offset in range(len(sizes)):
            size = sizes[(r + offset) % len(sizes)]
            for i in range(0, len(rows), size):
                measure(engine, args.engine, rows[i:i+size], size, r, origin)
