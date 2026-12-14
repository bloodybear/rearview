"""Count cold text outputs delivered before the next update, with a hard 200ms cap."""
from collections import Counter, defaultdict
import argparse
import json
from pathlib import Path

from analysis import distribution, load, require
from compare_product import pages


def summarize(rows, reference):
    first, all_ready, returned, late = [], 0, [], 0
    status = Counter()
    mismatches = set()
    ids = [r['id'] for r in rows[0]['replies']]
    width = rows[0]['width']
    require(len(ids)==len(set(ids)) and set(ids)<=set(reference), 'repeated or unknown input')
    for row in rows:
        arrivals = row['arrivals']
        require(row['period']==200 and row['width']==width and len(arrivals)>=2 and
                (len(arrivals)-1)*width==len(ids) and [r['id'] for r in row['replies']]==ids, 'inconsistent run')
        for index,(start,end) in enumerate(zip(arrivals,arrivals[1:])):
            require(start < end, 'unordered arrivals')
            accepted = []
            for r in row['replies'][index*width:(index+1)*width]:
                require(r['tick']==index and r['at']>=start, 'reply predates input')
                status[r['status']] += 1
                if r['status']!='returned':
                    continue
                if not r['out'].strip() or reference[r['id']] != ['translated', r['out'], '']:
                    mismatches.add(r['id'])
                    continue
                if r['at'] < min(end, start+row['period']):
                    accepted.append(r['at']-start)
                else:
                    late += 1
            if accepted:
                first.append(min(accepted))
                returned.extend(accepted)
            all_ready += int(len(accepted)==width)
    return dict(ticks=len(rows)*len(ids)//width, width=width, first=distribution(first),
                anyReady=len(first), allReady=all_ready, units=distribution(returned), late=late,
                status=status, mismatches=sorted(mismatches), drain=distribution([r['drain'] for r in rows]),
                elapsed=distribution([r['arrivals'][-1]-r['arrivals'][0] for r in rows]))


def aggregate(paths, reference):
    cases = defaultdict(list)
    for p in paths:
        records = load(p)
        require(records[0]['event']=='startup' and len(records)==6 and
                [r['case'] for r in records[1:]]==['label','labels','sentence','sentences','page'],
                'incomplete cadence log')
        for row in records[1:]:
            require(row['event']=='cadence' and len(row['arrivals'])==21, 'incomplete ticks')
            cases[row['case']].append(row)
    return {k:summarize(v,reference) for k,v in cases.items()}


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('corpus',type=Path)
    p.add_argument('product',type=Path)
    p.add_argument('logs',type=Path,nargs='+')
    a = p.parse_args()
    baseline,_ = pages(a.product,json.loads(a.corpus.read_text()))
    print(json.dumps(aggregate(a.logs,baseline['initial']),ensure_ascii=False,indent=2))
