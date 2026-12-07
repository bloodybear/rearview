"""Explicit live Notion validation. Run after packaging the signed development app.
Uses a fixture replay followed by one background down/up scroll; logs stay local.
"""
import argparse,json,subprocess,sys,time
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('--output',required=True);args=p.parse_args()
repo=Path(__file__).resolve().parents[2];root=repo/'notion-fixtures';out=Path(args.output).resolve();out.mkdir(parents=True,exist_ok=True)
sys.path.insert(0,str(root/'tools'))
from run_ax_prototype import replay_with_repair

def run(command,name):
 r=subprocess.run(command,cwd=repo,capture_output=True,text=True)
 (out/(name+'.log')).write_text(r.stdout+'\n'+r.stderr)
 return r

def orca(*parts,name):
 r=run(['orca','computer',*parts,'--json'],name);r.check_returncode();result=json.loads(r.stdout)
 if not result.get('ok'):raise RuntimeError(result)
 return result['result']

def wait_file(path,process):
 deadline=time.monotonic()+150
 while not path.exists():
  if process.poll() is not None:raise RuntimeError('Collector exited; see collector logs')
  if time.monotonic()>deadline:raise TimeoutError(str(path))
  time.sleep(.2)

process=None
try:
 replay=replay_with_repair(root,'rich-r04',['rich-document'],run,{})
 data=json.loads(replay.stdout)
 if replay.returncode not in [0,2] or any(step['status']!='verified' and not(step['item']=='zoom' and step['status']=='unsupported') for step in data['steps']):raise RuntimeError('Fixture replay not verified; see replay log')
 launch=['/usr/bin/open','-n','-g','-W','-a',str(repo/'dist/Rearview-dev.app'),'--stdout',str(out/'collector.stdout'),'--stderr',str(out/'collector.stderr'),'--args','--verify-ax-scroll-boundaries','--root',str(root),'--run-id',data['runId'],'--boundary-output',str(out),'--command-status-file',str(out/'collector.status')]
 process=subprocess.Popen(launch,cwd=repo)
 wait_file(out/'ready-1',process)
 windows=orca('list-windows','--app','notion.id',name='windows')
 (out/'window-observation.json').write_text(json.dumps(windows,ensure_ascii=False,indent=2))
 # Window index is pinned from the replay's observed requested size, not active app.
 candidates=windows.get('windows',[])
 if not candidates:raise RuntimeError('No Notion window')
 match=[w for w in candidates if abs(w.get('width',0)-1024)<2 and abs(w.get('height',0)-700)<2]
 if len(match)!=1:raise RuntimeError('Cannot identify replay window; inspect window-observation.json')
 window=match[0];selector=['--window-id',str(window['id'])] if window.get('id') not in [None,'none'] else ['--window-index',str(window.get('index',0))]
 for phase,direction in [(1,'down'),(2,'up')]:
  if phase==2:wait_file(out/'ready-2',process)
  state=orca('get-app-state','--app','notion.id',*selector,'--query','scroll area','--no-screenshot',name=f'{phase}-before')
  # The replay establishes a 1024x700 window; the native tree must confirm a
  # document/scrollable ancestor before targeting its interior by local coordinate.
  tree=state.get('snapshot',{}).get('treeText','')
  if not tree or not any(s in tree for s in ['scroll area','ScrollArea','WebArea']):raise RuntimeError('Document viewport not observed')
  result=orca('scroll','--app','notion.id',*selector,'--x','500','--y','400','--direction',direction,'--pages','0.3','--no-screenshot',name=f'{phase}-scroll')
  # Actual effect is independently checked by full AX geometry and cache/full equality.
  (out/f'continue-{phase}').write_text('continue')
 code=process.wait(timeout=150)
 if code or not (out/'collector.status').exists() or (out/'collector.status').read_text().strip()!='0':raise RuntimeError('Live collector verification failed; see verification.json and collector.stderr')
 print(out/'verification.json')
except Exception as error:
 (out/'driver-error.txt').write_text(str(error))
 if process is not None and process.poll() is None:
  # Only stop this explicit verifier; never stop the user's running Rearview.
  process.terminate()
 raise
