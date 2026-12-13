#!/usr/bin/env python3
"""Native Yomi scheduling matrix. Resume skips only independently successful cells."""
import argparse, datetime, hashlib, json, math, plistlib, subprocess, time
from pathlib import Path

parser=argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--provider', choices=['vision','yomi'], default='yomi')
parser.add_argument('--partials', nargs='+', type=int)
parser.add_argument('--fulls', nargs='+', type=int)
parser.add_argument('--stage', choices=['core','fresh','workloads'], required=True)
args=parser.parse_args()
root=args.root.resolve();root.mkdir(parents=True,exist_ok=True)
repo=Path(__file__).resolve().parents[2]
app=repo/'dist/Rearview-dev.app/Contents/MacOS/Rearview'
fixture=repo/'.local/ocr-large/fixture-next'
policies=[('legacy-100',100,100,True),('full200-part100',200,100,False),('full200-part0',200,0,False),('full500-part100',500,100,False),('full500-part0',500,0,False)]
if args.provider == 'vision':
    policies=[(f'legacy-{full}',full,full,True) for full in [500,200]]+[(f'full{full}-part{partial}',full,partial,False) for full in [500,200] for partial in [0,50,100,200,500]]
if args.fulls is not None: policies=[p for p in policies if p[1] in args.fulls]
# Fresh text also covers the retained 500ms full default.
if args.stage=='fresh': policies=policies
if args.provider == 'vision' and args.partials is not None:
    policies=[p for p in policies if p[3] or p[2] in args.partials]
if args.stage=='workloads' and args.provider=='yomi': policies=policies[:3]
scenarios=['distant'] if args.stage in ['core','fresh'] else ['sentence','many','add-delete','scroll','broad']
binary_hash=hashlib.sha256(app.read_bytes()).hexdigest()
fixture_hash=hashlib.sha256(fixture.read_bytes()).hexdigest()
bundle='io.github.bloodybear.rearview.dev'
preference_keys=['ocr.vision.partialMinimumIntervalMilliseconds','ocr.yomi.partialMinimumIntervalMilliseconds','ocr.partialUpdates.enabled','ocr.provider','ocr.automatic.strategy','captureTargetFPS','mirrorFollowsSelectionSize','translationDisplayMode','mirror.dockingState','mirror.lastUndockedFrame','realtimeOCRIntervalMilliseconds','ocr.yomi.minimumIntervalMilliseconds','refreshMode']
preference_keys += [f"ocr.{mode}.{key}" for mode in ["realtime","refinement"] for key in ["engine","level","minimumTextHeight","revision","languageCorrection","autoLanguage","imageScale"]]
preference_keys += [f"ocr.{mode}.partialUpdates.enabled" for mode in ["vision","yomi","hybrid"]]
def preferences():
    result=subprocess.run(['defaults','export',bundle,'-'],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
    values=plistlib.loads(result.stdout) if result.returncode==0 else {}
    return {k:values[k] for k in preference_keys if k in values}
def restore(values):
    for key in preference_keys:
        if key not in values:subprocess.run(['defaults','delete',bundle,key],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);continue
        value=values[key]
        kind='-bool' if isinstance(value,bool) else ('-int' if isinstance(value,int) else ('-float' if isinstance(value,float) else '-string'))
        text=('true' if value else 'false') if isinstance(value,bool) else str(value)
        subprocess.run(['defaults','write',bundle,key,kind,text],check=True)
manifest={'binarySHA256':binary_hash,'fixtureSHA256':fixture_hash,'harnessVersion':4,'eventPolling':'events-only; no signing or AX queries','inputProducer':'detached task; zero timer tolerance','sourceSHA256':{str(p.relative_to(repo)):hashlib.sha256(p.read_bytes()).hexdigest() for p in [repo/'Sources/Rearview/SessionCoordinator.swift',repo/'Sources/Rearview/OCRComparisonLiveRunner.swift',repo/'Sources/Rearview/OCRRefreshSchedule.swift',repo/'Sources/Rearview/Models.swift',repo/'Sources/Rearview/CaptureImageRenderer.swift']}}
(root/'measured-build.json').write_text(json.dumps(manifest,indent=2))
state={'preferencesBefore':preferences(),'provider':args.provider,'binarySHA256':binary_hash,'fixtureSHA256':fixture_hash,'stage':args.stage,'started':datetime.datetime.now().isoformat(),'cells':[]}
statepath=root/f'{args.stage}-state.json'
def write():
    temp=statepath.with_suffix('.tmp');temp.write_text(json.dumps(state,indent=2));temp.replace(statepath)
write()
for profile in ['primary','compact']:
    directory=root/profile;directory.mkdir(exist_ok=True)
    pidfile=directory/'fixture.pid';control=directory/'control.json'
    # Dedicated process per stage. Never kill a process merely because a stale PID exists.
    with (directory/f'fixture-{args.stage}.log').open('w') as fixture_log:
        process=subprocess.Popen([str(fixture),str(pidfile),str(control),'--document']+(['--compact-document'] if profile=='compact' else []),stdout=fixture_log,stderr=subprocess.STDOUT)
        try:
            for _ in range(100):
                if process.poll() is not None: raise RuntimeError('fixture exited')
                if pidfile.exists() and pidfile.read_text()==str(process.pid): break
                time.sleep(.05)
            time.sleep(.3)
            for scenario in scenarios:
                for repeat in range(2):
                    for name,full,partial,legacy in (policies if repeat==0 else list(reversed(policies))):
                        cell=root/f'{args.stage}-{profile}-{scenario}-{name}-r{repeat}'
                        success=cell/'success.json'
                        if success.exists() and json.loads(success.read_text()).get('binarySHA256')==binary_hash and json.loads(success.read_text()).get('fixtureSHA256')==fixture_hash:
                            state['cells'].append({'cell':cell.name,'status':'previously_verified'});write();continue
                        if cell.exists():
                            archive=root/'superseded-attempts';archive.mkdir(exist_ok=True)
                            cell.rename(archive/(cell.name+'-'+str(time.time_ns())))
                        cell.mkdir(exist_ok=True)
                        command=[str(app),'--verify-comparison-live',str(process.pid),str(control),str(cell),'--document',('--vision-only' if args.provider=='vision' else '--yomi-only'),'--only-enabled','--interval',str(full),'--partial-interval',str(partial),'--repeats','24','--burst','--scenario',scenario]
                        if legacy:command+=['--legacy-ocr-schedule']
                        if profile=='compact':command+=['--compact-document']
                        if args.stage=='fresh':command+=['--fresh-text']
                        entry={'binarySHA256':binary_hash,'fixtureSHA256':fixture_hash,'cell':cell.name,'status':'running','command':command,'started':datetime.datetime.now().isoformat()};state['cells'].append(entry);write()
                        saved_preferences=preferences()
                        start=time.monotonic()
                        with (cell/'process.log').open('w') as log:
                            try: result=subprocess.run(command,stdout=log,stderr=subprocess.STDOUT,timeout=180);code=result.returncode
                            except subprocess.TimeoutExpired:code=124
                        if code==124 or code<0:restore(saved_preferences)
                        entry['exitCode']=code;entry['seconds']=time.monotonic()-start
                        valid=False
                        if code==0 and (cell/'live.json').exists():
                            data=json.loads((cell/'live.json').read_text())
                            valid=len(data['rows'])==24 and len(data['runs'])==1 and all(not r['timeout'] for r in data['rows']) and all(r['burstSettled'] and len(r['burstCommands'])==40 for r in data['runs'])
                        if valid:
                            run=data['runs'][0]
                            late=sorted(c['scheduleLateMS'] for c in run['burstCommands'])
                            valid=late[math.ceil(len(late)*.95)-1]<=50
                            source=[json.loads(line) for line in Path(str(control)+'.events.jsonl').read_text().splitlines()]
                            applied={e['serial'] for e in source}
                            valid=valid and all(c['serial'] in applied for c in run['burstCommands'])
                        entry['status']='verified' if valid else 'failed'
                        if valid:success.write_text(json.dumps(entry,indent=2))
                        write();print(cell.name,entry['status'],flush=True)
        finally:
            process.terminate()
            try:process.wait(timeout=5)
            except subprocess.TimeoutExpired:process.kill();process.wait()
state['preferencesAfter']=preferences();state['preferencesRestored']=state['preferencesAfter']==state['preferencesBefore']
state['finished']=datetime.datetime.now().isoformat();write()
raise SystemExit(1 if any(e['status']=='failed' for e in state['cells']) else 0)
