"""Check product text and status, then report page and per-unit latency separately."""
import argparse
from collections import Counter
import json
from pathlib import Path
from analysis import distribution, load, require


def pages(path, corpus):
    records = load(path)
    require(records[0]['event']=='startup', 'missing initialization')
    result, stats = {}, {}
    for reading in ['initial','repeat']:
        rows = [r for r in records[1:] if r['reading']==reading]
        require([k for row in rows for k in row['ids']]==[u['id'] for u in corpus], 'missing or reordered ids')
        first, half, whole, each, values = [], [], [], [], {}
        for r in rows:
            count = len(r['ids'])
            require(r['event']=='product' and all(len(r[k])==count for k in ('elapsed','status','errors','out')),
                    'incomplete product row')
            ready = []
            for i,key in enumerate(r['ids']):
                status, output, error = r['status'][i], r['out'][i], r['errors'][i]
                values[key] = [status, output, error]
                if status=='translated' and output.strip() and not error:
                    ready.append(r['elapsed'][i])
            each.extend(ready)
            if ready:
                first.append(min(ready))
            if len(ready) >= (count+1)//2:
                half.append(sorted(ready)[(count-1)//2])
            whole.append(r['ms'])
        result[reading] = values
        stats[reading] = dict(status=Counter(v[0] for v in values.values()),
            unchanged=sum(values[u['id']][1]==u['source'] for u in corpus),
            first=distribution(first), half=distribution(half), total=distribution(whole),
            units=distribution(each), duration=round(sum(whole),2), cpu=round(sum(r['cpu'] for r in rows),2),
            peakMB=round(max(r['peakMB'] for r in rows),1))
    stats['repeatDifferences'] = [i for i,v in result['initial'].items() if v!=result['repeat'][i]]
    return result, stats


def compare(corpus, baseline, candidate):
    left, a = pages(baseline,corpus)
    right, b = pages(candidate,corpus)
    changes = {r:[i for i,v in left[r].items() if v!=right[r][i]] for r in left}
    return dict(baseline=a,candidate=b,changes=changes)


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('corpus',type=Path)
    p.add_argument('baseline',type=Path)
    p.add_argument('candidate',type=Path)
    args = p.parse_args()
    report = compare(json.loads(args.corpus.read_text()),args.baseline,args.candidate)
    print(json.dumps(report,ensure_ascii=False,indent=2))
    if any(report['changes'].values()) or any(report[k]['repeatDifferences'] for k in ('baseline','candidate')):
        raise SystemExit('Check the listed IDs for changes')
