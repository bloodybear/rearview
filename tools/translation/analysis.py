"""Audit the shape and completeness of comparable runs before summarizing them."""
from collections import Counter, defaultdict
import argparse
import hashlib
import json
import math
from pathlib import Path
import statistics as stats
import re
import unicodedata


def require(ok, message):
    if not ok:
        raise ValueError(message)


def p95(values):
    return sorted(values)[math.ceil(.95*len(values))-1]


def distribution(values):
    return {'n': len(values), 'median': round(stats.median(values), 3), 'p95': round(p95(values), 3)} if values else None


def load(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines()]


def normalize(s):
    return unicodedata.normalize('NFKC', s).strip()


def flags(source, result, error=None):
    """Triage only. In particular, dates, mixed-language strings and units can be paraphrased."""
    a, b = normalize(source), normalize(result)
    findings = []
    if error:
        findings.append('실행 오류')
    if not b:
        return findings+['빈 결과']
    if a == b:
        findings.append('원문 유지')
    if re.search('[ぁ-ゖァ-ヺ]', b):
        findings.append('가나 잔류')
    if not re.search('[가-힣]', b):
        findings.append('한글 없음')
    if any(b.count(symbol) > a.count(symbol) for symbol in ('<unk>', '[UNK]', '\uFFFD')):
        findings.append('알 수 없는 토큰')
    if (len(re.findall('[\U0001F300-\U0001FAFF]', a)) >= 2 and
            not re.search('[\U0001F300-\U0001FAFF]', b)):
        findings.append('그림 기호 누락')
    for pattern, warning in [(r'https?://[^\s<>()\[\]{}]+', 'URL 차이'),
                             (r'[A-Za-z][A-Za-z0-9]*_[A-Za-z0-9_]+', '식별자 차이')]:
        if Counter(re.findall(pattern,a)) != Counter(re.findall(pattern,b)):
            findings.append(warning)
    # Only flag a currency that is explicit in the source. Avoid treating a
    # Korean word ending in 원 (e.g. 직원) as a monetary expression.
    for source, target in [(r'(?:[0-9一二三四五六七八九十百千万億]\s*円|¥|\bJPY\b)', r'엔|¥|JPY'),
                           (r'(?:[0-9]\s*ウォン|₩|\bKRW\b)', r'원|₩|KRW'),
                           (r'(?:[0-9]\s*ドル|\$|\bUSD\b)', r'달러|\$|USD')]:
        if re.search(source,a) and not re.search(target,b):
            findings.append('통화 확인')
            break
    def numbers(text):
        return Counter(re.findall(r'\d+(?:\.\d+)?', re.sub(r'(?<=\d),(?=\d{3}(?:\D|$))', '', text)))
    if numbers(a) != numbers(b):
        findings.append('숫자 차이')
    if re.search(r'ない|ません|禁止|不可|できず|せず|なくて', a) and not re.search(
            r'안\s|않|못|없|금지|불가|마세|말아|말 것|아니|아닌|아닙|없이|불허', b):
        findings.append('부정 확인')
    if len(a) >= 16 and len(b)/len(a) < .38:
        findings.append('누락 의심')
    if len(b) >= 20 and (len(b) > len(a)*3 or re.search(r'(.{3,24})\1{3,}', b)):
        findings.append('반복·확장')
    return findings


def collect(corpus, path):
    records = load(path)
    require(records and corpus, 'empty input')
    startup = records[0]
    require(startup['event'] == 'startup', 'missing startup')
    by_id = {r['id']: r for r in corpus}
    require(len(by_id) == len(corpus), 'duplicate corpus id')
    groups = defaultdict(list)
    for record in records[1:]:
        require(record['event'] == 'batch' and record['engine'] == startup['engine'], 'wrong engine')
        require(record['size'] > 0 and record['round'] >= 0, 'invalid batch or round')
        groups[record['size'],record['round']].append(record)
    require(groups, 'empty benchmark')
    sizes = {n for n, _ in groups}
    rounds = max(r for _, r in groups) + 1
    require(len(groups) == len(sizes) * rounds, 'missing round or batch size')
    output = {}
    for (size, r), batches in groups.items():
        ids = [i for b in batches for i in b['ids']]
        require(ids == list(by_id), f'{path} incomplete or reordered corpus ({size}, {r})')
        require(all(len(b['ids']) == min(size, len(ids)-j*size) for j,b in enumerate(batches)), 'batch size mismatch')
        results = {}
        for b in batches:
            n = sum(len(by_id[i]['segments']) for i in b['ids'])
            require(len(b['out']) == len(b['elapsed']) == n, 'missing output')
            require(b['ms'] > 0 and all(v == -1 or 0 <= v <= b['ms']+.001 for v in b['elapsed']), 'invalid times')
            at = 0
            for i in b['ids']:
                unit = by_id[i]
                stop = at+len(unit['segments'])
                values = b['out'][at:stop]
                errors = [b.get('errors', {}).get(str(k)) or (b.get('error','missing') if b['elapsed'][k]<0 else None)
                          for k in range(at,stop)]
                warnings = [flags(src, val, err) for src, val, err in zip(unit['segments'], values, errors)]
                # Preserve and expose the raw model segments. Never infer correctness from agreement.
                when = max(b['elapsed'][at:stop])
                results[i] = dict(raw=values, flags=sorted(set(sum(warnings, []))), errors=errors,
                                  ms=when, complete=not any(errors) and all(v.strip() for v in values))
                at = stop
        output[size,r] = (results, batches)
    return startup, output


def engine_stats(corpus, path):
    startup, output = collect(corpus,path)
    stats_by_size = {}
    chars = sum(len(t) for u in corpus for t in u['segments'])
    for size in sorted({key[0] for key in output}):
        runs = [v for (n,_), v in output.items() if n == size]
        batches = sum((bs for _,bs in runs),[])
        successes, first, changed = [], [], []
        for results, bs in runs:
            for b in bs:
                usable = [results[i]['ms'] for i in b['ids'] if results[i]['complete']]
                if usable:
                    first.append(min(usable))
                changed_rows = [results[i]['ms'] for i in b['ids'] if results[i]['complete']
                                and '원문 유지' not in results[i]['flags'] and '한글 없음' not in results[i]['flags']]
                if changed_rows:
                    changed.append(min(changed_rows))
            successes.extend(r['ms'] for r in results.values() if r['complete'])
        duration = [sum(b['ms'] for b in bs) for _,bs in runs]
        warnings = Counter(w for results, _ in runs for r in results.values() for w in r['flags'])
        by_group = defaultdict(list)
        for results, _ in runs:
            for u in corpus:
                by_group[u['group']].append(results[u['id']])
        group_latency = {g:dict(latency=distribution([r['ms'] for r in rs if r['complete']]),
                                failed=sum(not r['complete'] for r in rs)) for g,rs in by_group.items()}
        stats_by_size[size] = dict(rounds=len(runs), units=len(corpus), characters=chars,
            batchCount=len(batches), first=distribution(first), changedFirst=distribution(changed),
            duration=distribution(duration), rate=round(chars*1000/stats.median(duration),1),
            latency=distribution(successes), batch=distribution([b['ms'] for b in batches]),
            failed=len(corpus)*len(runs)-len(successes), warnings=warnings, groups=group_latency,
            cpuPercent=round(100*sum(b['cpu'] for b in batches)/sum(duration),1),
            peakMB=round(max(b['peakMB'] for b in batches),1))
    return dict(startup=startup, sizes=stats_by_size)


def broker_cases(path):
    records = load(path)
    require(records and records[0]['event']=='startup', 'missing startup')
    expected = dict(idle=24, table=24, body=24, mix=9, change=1, burst=1, followUp=1, cache=2, reuse=3)
    cases = defaultdict(list)
    for row in records[1:]:
        require(row['event']=='broker' and len(row['values']) == expected.get(row['case'])
                and all(row['values']), 'bad broker result')
        require(0 <= row['first'] <= row['total'] and row['calls'], 'invalid broker timing')
        for call in row['calls']:
            require(call and call['count'] == len(call['times']) == len(call['characters'])
                    and all(call['start'] <= t <= call['end'] for t in call['times']), 'missing model response')
        cases[row['case']].append(row)
    require(set(cases) == set(expected), 'missing case')
    count = len(cases['table'])
    for rows in cases.values():
        require(count and [r['round'] for r in rows]==list(range(count)), 'incomplete rounds')
    return cases


def replacement_times(row):
    # A follow-up can arrive in the middle of the run, before the initial
    # foreground group drains. Use its recorded callback, not the last call.
    reply = row['since'] + row['details']['modelReturn']
    calls = [c for c in row['calls'] if c['start'] <= reply <= c['end']]
    require(len(calls) == 1 and row['since'] <= calls[0]['start'] <= reply, 'missing replacement call')
    return (calls[0]['start'] - row['since'], reply - calls[0]['start'],
            row['first'] - row['details']['modelReturn'])


def broker_stats(*paths):
    cases = defaultdict(list)
    for path in paths:
        for name, rows in broker_cases(path).items():
            cases[name].extend(rows)
    result = {}
    for name, rows in cases.items():
        result[name] = {k:distribution([r[k] for r in rows]) for k in ('first','total','cpu')}
        result[name]['calls'] = distribution([len(r['calls']) for r in rows])
        result[name]['submitted'] = distribution([sum(c['count'] for c in r['calls']) for r in rows])
        if name in ('change','burst','followUp'):
            timings = list(zip(*(replacement_times(r) for r in rows)))
            for key, values in zip(('untilSubmitted','model','delivery'), timings):
                result[name][key] = distribution(values)
        for k in ('queue','latencies','delivery','hits','edit'):
            if k in rows[0]['details']:
                result[name][k] = distribution([v for r in rows for v in
                    ([r['details'][k]] if k == 'edit' else r['details'][k])])
        result[name]['hashes'] = sorted({hashlib.sha256(json.dumps(r['values']).encode()).hexdigest() for r in rows})
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', type=Path, nargs='+')
    parser.add_argument('--corpus', type=Path, help='Engine input file. Omit for broker logs.')
    parser.add_argument('--pool-broker', action='store_true', help='Pool repetitions from a single build.')
    args = parser.parse_args()
    if args.pool_broker:
        if args.corpus:
            parser.error('pooling requires broker logs')
        results = broker_stats(*args.files)
    else:
        data = json.loads(args.corpus.read_text()) if args.corpus else None
        results = {str(f): engine_stats(data,f) if data is not None else broker_stats(f) for f in args.files}
    print(json.dumps(results, ensure_ascii=False, indent=2))
