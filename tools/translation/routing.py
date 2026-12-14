"""Compare a single busy queue with overlapping JA→KO engines on local input."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import time

from analysis import collect, distribution, require
from observe import service


def partition(units, case, limit):
    # No model-specific examples or ground-truth hints. Keep code in one piece.
    small = [u for u in units if not u['code'] and len(u['source']) <= limit]
    ids = {u['id'] for u in small}
    other = [u for u in units if u['id'] not in ids]
    require(small and other and len(ids) == len(small), 'need distinct short and long inputs')
    apple = {'single': units, 'shortFirst': small + other, 'preview': units, 'split': other}[case]
    return {'apple': apple, 'other': small if case in ('preview','split') else []}


def combine(units, case, runs):
    def unpack(rows):
        (entries, batches), = rows.values()
        for batch in batches:
            for i in batch['ids']:
                yield i, (batch['offset'] + entries[i]['ms'], entries[i])
    jobs = {k:dict(unpack(v)) for k,v in runs.items()}
    first, done, replacements, interim, failed = [], [], [], [], []
    for unit in units:
        i = unit['id']
        primary = jobs['apple'].get(i)
        second = jobs.get('other',{}).get(i)
        require((primary or second) and (case == 'preview' or not (primary and second)), 'invalid routing')
        final = primary or second
        if not final[1]['complete']:
            failed.append(i)
        else:
            done.append(final[0])
        arrivals = [x for x in (primary, second) if x and x[1]['complete']]
        if arrivals:
            first.append(min(x[0] for x in arrivals))
        if primary and second and second[1]['complete'] and (not primary[1]['complete'] or second[0] < primary[0]):
            interim.append(i)
            if primary[1]['complete'] and primary[1]['raw'] != second[1]['raw']:
                replacements.append(i)
    batches = {k:next(iter(v.values()))[1] for k,v in runs.items()}
    return dict(case=case, total=len(units), secondary=len(jobs.get('other',{})), failed=failed,
                secondaryFailures=[i for i,v in jobs.get('other',{}).items() if not v[1]['complete']],
                delivered=len(first), firstMS=round(min(first),2) if first else None,
                within200=sum(t <= 200 for t in first), within1000=sum(t <= 1000 for t in first),
                firstVisibleMS=distribution(first), finalMS=distribution(done),
                lastFinalMS=round(max(done),2) if done else None, interim=interim, replacements=replacements,
                workMS={k:round(b[-1]['offset']+b[-1]['ms'],2) for k,b in batches.items()},
                cpuMS={k:round(sum(v['cpu'] for v in b),2) for k,b in batches.items()})


def measure(args, units, case, path):
    path.mkdir()
    jobs = {}
    groups = partition(units, case, args.limit)
    with ExitStack() as stack:
        for name, group in groups.items():
            if not group:
                continue
            source = path/(name+'.json')
            source.write_text(json.dumps(group, ensure_ascii=False))
            if name == 'apple':
                cmd = [args.lab, 'engine', source, '4', '1']
            else:
                cmd = [args.python, '-B', Path(__file__).with_name('engines.py'), args.engine, source,
                       '--models', args.models, '--sizes', '1', '--threads', str(args.threads)]
            out = path/(name+'.jsonl')
            err = stack.enter_context((path/(name+'.err')).open('w'))
            proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=stack.enter_context(out.open('w')),
                                    stderr=err, env=dict(os.environ, REARVIEW_LAB_BARRIER='1'))
            def close(child=proc):
                if child.poll() is None:
                    child.kill()
                child.wait()
                child.stdin.close()
            stack.callback(close)
            jobs[name] = proc, out
        deadline = time.monotonic()+120
        for proc,out in jobs.values():
            while not out.read_bytes().endswith(b'\n'):
                require(proc.poll() is None and time.monotonic()<deadline, f'check {out} initialization')
                time.sleep(.025)
        before = service()
        start = time.monotonic()
        for proc,_ in jobs.values():
            proc.stdin.write(b'start\n')
            proc.stdin.flush()
        release = (time.monotonic()-start)*1000
        for proc,out in jobs.values():
            require(proc.wait(timeout=300) == 0, f'check {out}')
        after = service()
        result = combine(units, case, {k:collect(groups[k],out)[1] for k,(_,out) in jobs.items()})
        result['releaseMS'] = round(release,3)
        result['serviceCPUMS'] = round((after['seconds']-before['seconds'])*1000) if (
            before and after and before['pid']==after['pid']) else None
        return result


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('lab', type=Path)
    p.add_argument('corpus', type=Path)
    p.add_argument('output', type=Path)
    p.add_argument('--python', type=Path, default=Path('.local/mt/env/bin/python'))
    p.add_argument('--models', type=Path, default=Path('.local/mt/models'))
    p.add_argument('--engine', choices=['aihubq', 'm2m'], default='aihubq')
    p.add_argument('--threads', type=int, default=6)
    p.add_argument('--limit', type=int, default=10)
    a = p.parse_args()
    corpus = json.loads(a.corpus.read_text())
    a.output.mkdir()
    cases = ['single','shortFirst','preview','split']
    with (a.output/'summary.jsonl').open('w') as log:
        for n,variant in enumerate(cases+cases[::-1]):
            row = measure(a,corpus,variant,a.output/f'{n}-{variant}')
            print(json.dumps(row),file=log,flush=True)
