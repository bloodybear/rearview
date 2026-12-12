"""Fetch pinned public weights only. Do not send the test corpus to any service."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import argparse
import hashlib
import json
import subprocess
from urllib.request import urlopen

REPOS = {
    'aihub': ('sappho192/aihub-ja-ko-translator', '68c1d2703c8f2c3c05be2da32a1559759b6b08b0',
              ['README.md', 'config.json', 'generation_config.json', 'src_tokenizer/', 'trg_tokenizer/',
               'onnx/encoder_model.onnx', 'onnx/decoder_model.onnx', 'onnx/decoder_with_past_model.onnx',
               'onnxq/encoder_model.onnx', 'onnxq/decoder_model.onnx', 'onnxq/decoder_with_past_model.onnx']),
    'm2m': ('facebook/m2m100_418M', '55c2e61bbf05dfb8d7abccdc3fae6fc8512fd636',
            ['README.md', 'config.json', 'generation_config.json', 'pytorch_model.bin',
             'sentencepiece.bpe.model', 'special_tokens_map.json', 'tokenizer_config.json', 'vocab.json']),
    'hy': ('mlx-community/Hy-MT2-1.8B-4bit', 'e5c6fe56c7b3bc77fae5ae92db31f2178f1e6912',
           ['LICENSE.txt', 'README.md', 'chat_template.jinja', 'config.json', 'generation_config.json',
            'model.safetensors', 'model.safetensors.index.json', 'tokenizer.json', 'tokenizer_config.json']),
}


def fetch(root, name):
    repo, rev, paths = REPOS[name]
    with urlopen(f'https://huggingface.co/api/models/{repo}/revision/{rev}?blobs=true', timeout=45) as f:
        meta = json.load(f)
    if meta['sha'] != rev:
        raise ValueError(f'Unexpected revision for {repo}')
    files = {item['rfilename']: item for item in meta['siblings']}

    def download(path):
        item = files[path]
        dest = root / name / path
        dest.parent.mkdir(parents=True, exist_ok=True)

        def matches(file):
            if not file.exists() or file.stat().st_size != item['size']:
                return False
            if 'lfs' in item:
                with file.open('rb') as f:
                    return hashlib.file_digest(f, 'sha256').hexdigest() == item['lfs']['sha256']
            return hashlib.sha1(f"blob {item['size']}\0".encode() + file.read_bytes()).hexdigest() == item['blobId']

        if not matches(dest):
            tmp = dest.with_suffix(dest.suffix + '.part')
            subprocess.run(['curl', '-fsSL', '--retry', '4', '--retry-all-errors', '--connect-timeout', '30',
                            '--speed-limit', '2048', '--speed-time', '90', '-o', str(tmp),
                            f'https://huggingface.co/{repo}/resolve/{rev}/{path}'], check=True)
            if not matches(tmp):
                raise ValueError(f'Checksum mismatch for {path}')
            tmp.replace(dest)
        print('verified', dest, flush=True)

    selected = [p for p in paths if not p.endswith('/')]
    for prefix in (p for p in paths if p.endswith('/')):
        selected += [p for p in files if p.startswith(prefix) and '..' not in Path(p).parts]
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(download, selected))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('models', nargs='+', choices=REPOS)
    args = parser.parse_args()
    for model in args.models:
        fetch(args.directory, model)
