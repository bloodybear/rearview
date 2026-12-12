"""Build a blinded local review, then audit model labels against saved ratings."""
from collections import Counter, defaultdict
import argparse
import json
import hashlib
from pathlib import Path
import random
from analysis import collect, engine_stats, require


def fingerprint(rows):
    return hashlib.sha256(json.dumps(rows, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def prepare(corpus, paths, size=1, seed=437):
    names = list(paths)
    stats, outputs = {}, {}
    for name, path in paths.items():
        stats[name] = engine_stats(corpus, path)
        _, groups = collect(corpus, path)
        outputs[name] = groups[size, 0][0]
    rng = random.Random(seed)
    entries = []
    for unit in corpus:
        keys = names[:]
        rng.shuffle(keys)
        alternatives = [dict(outputs[key][unit['id']], model=key) for key in keys]
        entries.append(dict(unit, alternatives=alternatives))
    rng.shuffle(entries)
    # One copy per group per pass, irrespective of warnings or model agreement.
    groups = defaultdict(list)
    for e in entries:
        groups[e['group']].append(e)
    rows = []
    while any(groups.values()):
        for group in sorted(groups):
            if groups[group]:
                rows.append(groups[group].pop())
    token = fingerprint([(e['id'],e['source'],e['code'],[(a['model'],a['raw'],a['errors'])
                                                          for a in e['alternatives']]) for e in rows])
    return dict(token=token, names=names, size=size, stats=stats, entries=rows)


def audit(data, review):
    require(review['token'] == data['token'], 'ratings do not match the order and outputs')
    totals = defaultdict(Counter)
    confusion = Counter()
    used = set()
    incomplete = 0
    for e in data['entries']:
        if e['id'] not in review['ratings']:
            continue
        used.add(e['id'])
        ratings = review['ratings'][e['id']]
        require(isinstance(ratings,list) and len(ratings) == len(e['alternatives']), 'missing score')
        require(all(v is None or type(v) is int and v in range(5) for v in ratings), 'grade must be 0..4')
        if None in ratings:
            incomplete += 1
            continue
        scores = {}
        for x,grade in zip(e['alternatives'], ratings):
            engine = x['model']
            scores[engine] = grade
            totals[engine]['n'] += 1
            totals[engine][str(grade)] += 1
            if grade >= 2:
                totals[engine]['majorOrWorse'] += 1
            confusion[('true' if bool(x['flags']) == (grade >= 2) else 'false') +
                      ('Positive' if x['flags'] else 'Negative')] += 1
        if 'Apple' in scores:
            for model,grade in scores.items():
                if model != 'Apple':
                    totals[model]['tie' if grade == scores['Apple'] else 'better' if grade < scores['Apple'] else 'worse'] += 1
    require(used == set(review['ratings']), 'unrecognized review ids')
    return dict(totals=totals, flags=confusion, rows=len(used)-incomplete, incomplete=incomplete)


def blinded(data, count):
    yield data['token']
    for e in data['entries'][:count]:
        yield f"{e['id']} {e['group']} {e['source']}"
        if e.get('clean') and e['source'] != e['clean']:
            yield '  OCR 전 ' + e['clean']
        if e['code']:
            yield '  대상 ' + ' | '.join(e['segments'])
        for i, a in enumerate(e['alternatives']):
            yield f"  {chr(65+i)} " + ' | '.join(a['raw'])


def page(data, review=None):
    if review:
        data['audit'] = audit(data,review)
        data['review'] = review
    doc = Path(__file__).with_name('review.html').read_text()
    return doc.replace('__DATA__', json.dumps(data, ensure_ascii=False).replace('<', r'\u003c'))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('corpus',type=Path)
    p.add_argument('output',type=Path)
    p.add_argument('engines',nargs='+',help='Apple=apple.jsonl Candidate=local.jsonl')
    p.add_argument('--size',type=int,default=1)
    p.add_argument('--sample',type=int,default=30)
    p.add_argument('--review',type=Path)
    a = p.parse_args()
    paths = dict(s.split('=',1) for s in a.engines)
    require(len(paths)==len(a.engines)>=2,'need distinct model names')
    data = prepare(json.loads(a.corpus.read_text()),paths,a.size)
    review = json.loads(a.review.read_text()) if a.review else None
    a.output.with_suffix('.blind.txt').write_text('\n'.join(blinded(data,a.sample)))
    a.output.write_text(page(data,review))
    if review:
        print(json.dumps(data['audit'],ensure_ascii=False,indent=2))
