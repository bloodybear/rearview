import assert from 'node:assert/strict';
import {mkdtempSync,writeFileSync,readFileSync,rmSync,symlinkSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {runInNewContext} from 'node:vm';
import {inspectTrace,parseArgs} from './inspect_trace.mjs';
const root=mkdtempSync(join(tmpdir(),'rearview-trace-inspector-'));
let count=0;
const test=(name,fn)=>{fn();count++;console.log('✓ '+name)};
let seq=0;
const row=(event,time,fields={},capture='c1',task=null)=>({sequence:++seq,event,time,fields,capture,task,boxes:[],values:{}});
const capture=(key,time,frame,stream='one')=>row('capture',time,{frameID:frame,session:'s',generation:'1',stream,image:'image.png'},key);
const rows=[capture('c0',0,'1'),row('task.started',.01,{},'c0','old'),row('task.ended',.08,{outcome:'completed'},'c0','old'),
 capture('c1',.02,'2'),row('frame.queued',.03,{reason:'refresh_in_progress'}),row('capture.replaced',.09,{replacementFrameID:'3'}),
 capture('c2',.1,'3'),row('task.started',.11,{},'c2','t2'),row('ax.actual',.12,{strategy:'scroll'},'c2','t2'),row('task.ended',.15,{outcome:'cancelled'},'c2','t2'),
 row('task.started',.2,{},'c2','t3'),row('ocr.actual',.21,{strategy:'full'},'c2','t3'),row('processing.phase',.22,{phase:'completed'},'c2','t3'),row('display.submitted',.23,{},'c2','t3'),row('display.drawn',.24,{windowVisible:'true',hasComposite:'true'},'c2','t3'),row('task.ended',.25,{outcome:'completed'},'c2','t3'),
 row('mystery.future',.26,{info:'new'},'c2','t3'),row('asset',.27,{label:'ax.json',file:'asset.json'},'c2','t3'),
 capture('c3',.3,'3','two'),row('comparison',.31,{referenceFrameID:'1'},'c3'),row('frame.queued',.32,{reason:'refresh_interval'},'c3'),
 row('recording.omission',.4,{reason:'disk'},null),row('recording.finished',.5,{failure:'write failed'},null)];
writeFileSync(join(root,'events.jsonl'),rows.map(JSON.stringify).join('\n')+'\n{broken\n');
writeFileSync(join(root,'index.html'),'throw Error("never execute")');
writeFileSync(join(root,'manifest.json'),JSON.stringify({schemaVersion:'1',reason:'limit'}));
writeFileSync(join(root,'image.png'),'placeholder');
writeFileSync(join(root,'asset.json'),JSON.stringify({lines:Array.from({length:5000},(_,i)=>({text:'語'.repeat(100),y:i}))}));
const inspect=(...args)=>inspectTrace(parseArgs([root,...args]));
try {
 test('initial wait and replacement preserved with evidence',()=>{const x=inspect('--capture','c1');assert.equal(x.items[0].reason,'refresh_in_progress');assert.equal(x.items[0].followupReason,'replaced');assert.ok(x.items.some(r=>r.event==='frame.queued'&&r.sequence));assert.equal(x.coverage.badRows,1);assert.equal(x.coverage.warnings,2)});
 test('selected attempt differs from default successful attempt',()=>{assert.equal(inspect('--capture','c2').items[0].task,'t3');const x=inspect('--capture','c2','--task','t2');assert.equal(x.items[0].status,'cancelled');assert.equal(x.items[0].method,'scroll');assert.throws(()=>inspect('--capture','c1','--task','t3'))});
 test('frame reuse cannot cross stream',()=>{const x=inspect('--capture','c3','--view','comparison');assert.equal(x.items[0].reference,null);assert.equal(x.items[0].reason,'refresh_interval');const y=inspect('--capture','c3','--view','scroll');assert.equal(y.items[0].reference,null)});
 test('unknown events discoverable and sequence selectable',()=>{const x=inspect('--capture','c2','--mode','events','--event','mystery.future');assert.equal(x.total,1);assert.equal(inspect('--mode','events','--sequence',String(x.items[0].sequence)).total,1)});
 test('bounded pages retain all events',()=>{let offset=0,total=0;do {const x=inspect('--capture','c2','--mode','events','--limit','2','--offset',String(offset));assert.ok(Buffer.byteLength(JSON.stringify(x))<12288);total+=x.items.length;if(x.nextOffset===null)break;assert.ok(x.nextOffset>offset);offset=x.nextOffset}while(true);assert.equal(total,inspect('--capture','c2','--mode','events').total);assert.equal(inspect('--capture','c2','--offset','999').omitted,0)});
 test('large asset narrow projection and slicing makes progress',()=>{const a=inspect('--capture','c2','--mode','assets');assert.ok(a.items.some(x=>x.file==='asset.json'));const big=inspect('--capture','c2','--mode','content','--asset','asset.json','--fields','lines');assert.equal(big.items.length,0);assert.equal(big.nextOffset,0);const x=inspect('--capture','c2','--mode','content','--asset','asset.json','--fields','lines','--slice','20:22');assert.equal(x.items[0].lines.totalLength,5000);assert.equal(x.items[0].lines.value[0].y,20);assert.ok(Buffer.byteLength(JSON.stringify(x))<12288)});
 test('missing saved image is discoverable rather than silently omitted',()=>{rmSync(join(root,'image.png'));const x=inspect('--capture','c2','--mode','assets');assert.ok(x.items.some(a=>a.file==='image.png'&&a.missing))});
 test('large object keys can be discovered without dumping the object',()=>{writeFileSync(join(root,'asset.json'),JSON.stringify(Object.fromEntries(Array.from({length:100},(_,i)=>['key'+i,'x'.repeat(500)]))));const x=inspect('--capture','c2','--mode','content','--asset','asset.json','--fields','$','--slice','80:82');assert.equal(x.items[0]['$'].totalLength,100);assert.deepEqual(Object.keys(x.items[0]['$'].value),['key80','key81'])});
 test('asset boundary and malformed inputs rejected',()=>{symlinkSync('/etc/hosts',join(root,'external'));for(const file of ['../outside','/etc/hosts','external'])assert.throws(()=>inspect('--capture','c2','--mode','content','--asset',file));for(const a of [['--offset','-1'],['--wat','a'],['--limit','31'],['--slice','4:2'],['--event']])assert.throws(()=>parseArgs([root,...a]));assert.throws(()=>inspect('--capture','absent'));});
 test('compact and legacy copied context select same task',()=>{for(const ctx of [{report:join(root,'index.html'),captureKey:'c2',taskID:'t2',view:'yomi'},{report:join(root,'index.html'),selection:{captureKey:'c2',taskID:'t2'},view:{id:'yomi'}}]){const file=join(root,'context.txt');writeFileSync(file,'Copied screen\n'+JSON.stringify(ctx));assert.equal(inspectTrace(parseArgs([file])).items[0].task,'t2')}});
 test('overview groups lifecycle without printing all rows',()=>{const x=inspect('--mode','overview');assert.equal(x.items.reduce((a,r)=>a+r.count,0),4);assert.ok(x.items.some(r=>r.reason==='refresh_in_progress'));});
 test('incomplete marker and malformed manifest remain visible',()=>{writeFileSync(join(root,'incomplete'),'');writeFileSync(join(root,'manifest.json'),'{');const x=inspect('--capture','c3');assert.equal(x.coverage.incomplete,true);assert.equal(x.coverage.manifestError,'Malformed manifest');assert.equal(x.items[0].timing.finalDrawMs,null)});
 // Exercise the exact product copy functions without opening a window or touching the clipboard.
 const source=readFileSync(new URL('../../Sources/Rearview/RefreshTraceReport.swift',import.meta.url),'utf8');
 const code=source.slice(source.indexOf('function reportPath('),source.indexOf('function setup()'));
 const elements=Object.fromEntries(['contextText','copyFallback','copyContext','copyStatus'].map(k=>[k,{hidden:true,focus(){},select(){this.selected=true},scrollIntoView(){}}]));
 const sandbox={URL,location:{href:'file:///tmp/report%20name/index.html'},selectedModel:()=>({capture:{capture:'c2'}}),selectedTask:()=>({id:'t3'}),layer:'yomi',hiddenKinds:new Set(),$:id=>elements[id],document:{execCommand:()=>false},navigator:{clipboard:{writeText:async()=>{throw Error('denied')}}}};
 const api=runInNewContext(code+';({currentContext,copyCurrentContext})',sandbox);
 test('compact copy preserves exact IDs and omits derivable details',()=>{const x=JSON.parse(api.currentContext().split('\n').slice(1).join('\n'));assert.deepEqual(x,{report:'/tmp/report name/index.html',captureKey:'c2',taskID:'t3',view:'yomi'});sandbox.hiddenKinds.add('before');assert.deepEqual(JSON.parse(api.currentContext().split('\n').slice(1).join('\n')).hiddenOverlays,['before'])});
 await api.copyCurrentContext();
 test('denied clipboard retains selected manual-copy fallback',()=>{assert.equal(elements.copyFallback.hidden,false);assert.equal(elements.contextText.selected,true);assert.equal(elements.copyContext.disabled,false);assert.ok(elements.copyStatus.textContent.includes('실패'))});
 sandbox.navigator.clipboard.writeText=async()=>{};
 await api.copyCurrentContext();
 test('successful clipboard acknowledges and hides fallback',()=>{assert.equal(elements.copyFallback.hidden,true);assert.ok(elements.copyStatus.textContent.startsWith('복사됨'))});
 console.log(count+' inspector/copy checks passed');
} finally {rmSync(root,{recursive:true,force:true})}
