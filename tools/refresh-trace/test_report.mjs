import {readFileSync} from 'node:fs';
import {runInNewContext} from 'node:vm';
import assert from 'node:assert/strict';
import {performance} from 'node:perf_hooks';
const source=readFileSync(new URL('../../Sources/Rearview/RefreshTraceReport.swift',import.meta.url),'utf8');
const code=source.split('// MODEL BEGIN')[1].split('\n').slice(1).join('\n').split('// MODEL END')[0];
const {summarizeTrace,unionDuration,resolveReference,buildReferenceIndex,isUnchanged,summaryReason,timelineMarkers,heldPaint}=runInNewContext(code+';({summarizeTrace,unionDuration,resolveReference,buildReferenceIndex,isUnchanged,summaryReason,timelineMarkers,heldPaint})');
let checks=0;
function test(name,fn){fn();checks++;console.log('✓ '+name)}
const row=(event,time=0,fields={},task='t',capture='c')=>({event,time,fields,task,capture,boxes:[],values:{}});
test('held clips are presentation evidence, never counted as recognition or final output',()=>{
 const a={kind:'held',rect:[2,3,40,12]},b={kind:'held',rect:[8,30,60,14]};
 const shown={...row('translation.hold.drawn',1,{oldestMs:'11',changed:'1'},null),boxes:[a,b]};
 const end={...row('translation.hold.end',2,{oldestMs:'73'},null),boxes:[{...a,kind:'released'}]};
 const data=heldPaint([shown,shown,end]);
 assert.equal(data.active,1);assert.equal(data.released,1);assert.equal(data.changed,1);assert.equal(data.oldest,73);
 assert.equal(data.boxes[1].rect[1],30);assert.equal(heldPaint([]).boxes.length,0);
 assert.equal(heldPaint([shown,end,shown]).released,0);
});
const capture=row('capture',0,{frameID:'1',mode:'ocr',provider:'yomi'},undefined);capture.task=null;
const task=(method='partial')=>[capture,row('task.started',.1),row('ocr.actual',.2,{strategy:method}),row('display.submitted',.3,{axScrollPreview:'false'}),row('processing.phase',.31,{phase:'completed'}),row('task.ended',.32,{outcome:'completed'}),row('display.drawn',.4,{windowVisible:'true',hasComposite:'true',axScrollPreview:'false'})];
const summary=rows=>summarizeTrace(rows).summaries[0];
test('actual strategy and independent completion',()=>{const m=summary(task());assert.equal(m.method,'partial');assert.equal(m.status,'completed');assert.equal(m.final,400);assert.ok(Math.abs(m.selected.elapsed-220)<.001)});
test('scroll candidate does not mean reuse',()=>{assert.equal(summary([...task('full'),row('scroll',.15,{accepted:'true'})]).method,'full')});
test('committed scroll wins over crop requests',()=>{assert.equal(summary([...task(),row('ocr.partial.committed',.29,{strategy:'scroll',kind:'partial'})]).method,'scroll')});
test('partial fallback to full',()=>{assert.equal(summary([...task(),row('ocr.actual',.28,{strategy:'full'})]).method,'full')});
test('cancel keeps method',()=>{const m=summary([capture,row('task.started'),row('ocr.actual',.1,{strategy:'full'}),row('processing.cancelled',.2),row('processing.finished',.21)]);assert.equal(m.method,'full');assert.equal(m.status,'cancelled')});
test('finished alone is not success or cancellation',()=>{assert.equal(summary([capture,row('task.started'),row('processing.finished',1)]).status,'unknown')});
test('unchanged capture remains visible',()=>{const m=summary([capture,row('capture.skipped',.1,{reason:'unchanged'},null)]);assert.equal(m.status,'skipped');assert.equal(m.reason,'unchanged')});
test('interval waiting without task',()=>{assert.equal(summary([capture,row('frame.queued',.1,{reason:'refresh_interval'},null)]).status,'waiting')});
test('replaced capture keeps the reason it initially waited',()=>{const es=[capture,row('frame.queued',.01,{reason:'refresh_in_progress'},null),row('capture.replaced',.09,{replacementFrameID:'2'},null)];const m=summary(es);assert.equal(m.status,'skipped');assert.equal(m.method,'none');assert.equal(m.reason,'refresh_in_progress');assert.equal(m.followupReason,'replaced');assert.equal(summaryReason(m),'이전 갱신 진행 중 대기 → 최신 캡처로 대체');assert.equal(m.events.length,es.length);m.events.forEach((r,i)=>assert.equal(r,es[i]))});
test('first wait cause wins when later wait conditions change',()=>{const m=summary([capture,row('frame.queued',.01,{reason:'refresh_interval'},null),row('frame.queued',.02,{reason:'refresh_in_progress'},null),row('capture.replaced',.09,{},null)]);assert.equal(m.reason,'refresh_interval');assert.equal(summaryReason(m),'갱신간격 대기 → 최신 캡처로 대체')});
test('replacement without recorded waiting does not invent a cause',()=>{const m=summary([capture,row('capture.replaced',.09,{},null)]);assert.equal(m.reason,'replaced');assert.equal(summaryReason(m),'최신 캡처로 대체')});
test('direct skip and unfinished wait retain their existing classifications',()=>{const skipped=summary([capture,row('capture.skipped',.01,{reason:'paused'},null)]),waiting=summary([capture,row('frame.queued',.01,{reason:'refresh_in_progress'},null)]);assert.equal(summaryReason(skipped),'일시정지');assert.equal(skipped.status,'skipped');assert.equal(summaryReason(waiting),'이전 갱신 진행 중 대기');assert.equal(waiting.status,'waiting')});
test('wait overlap counted once',()=>{assert.ok(Math.abs(unionDuration([[0,.2],[.1,.3],[.5,.6]])-400)<.001)});
test('open wait is not zero',()=>{const m=summary([capture,row('wait.started',.1,{waitID:'w'},null)]);assert.equal(m.wait,null);assert.equal(m.waitIncomplete,true)});
test('preview is not final result',()=>{const m=summary([capture,row('task.started'),row('ax.scroll_preview'),row('display.drawn',.2,{windowVisible:'true',axScrollPreview:'true'})]);assert.equal(m.first,null);assert.equal(m.method,'none')});
test('latest successful drawn attempt preferred',()=>{const es=task();es.push(row('task.started',.5,{},'second'),row('task.ended',.6,{outcome:'cancelled'},'second'));const m=summary(es);assert.equal(m.selected.id,'t');assert.equal(m.attempts.length,2)});
test('draw with invisible window excluded',()=>{const es=task();es.at(-1).fields.windowVisible='false';assert.equal(summary(es).final,null)});
test('recording end incomplete differs from failure',()=>{assert.equal(summary([capture,row('task.started'),row('processing.incomplete',1)]).status,'incomplete')});
test('zero-valued AX error counters not errors',()=>{assert.equal(summary([capture,row('ax.incomplete_reasons',1,{processingFrameID:'10',missing:'0'})]).hasProblem,false)});
test('10000 captures summarized without quadratic frame scans',()=>{const rows=[];for(let i=0;i<10000;i++)rows.push(row('capture',i/12,{frameID:String(i)},null,'c'+i),row('capture.skipped',i/12,{reason:'unchanged'},null,'c'+i));const start=performance.now();assert.equal(summarizeTrace(rows).summaries.length,10000);console.log('  10000 frames: '+(performance.now()-start).toFixed(1)+'ms')});
test('all views resolve recorded comparison reference',()=>{const a={...capture,capture:'old',fields:{...capture.fields,frameID:'1'}},b={...capture,capture:'new',fields:{...capture.fields,frameID:'2'}};const m={capture:b,index:1,events:[row('ocr.plan',1,{referenceFrameID:'1'},null,'new')]};const r=resolveReference(m,'regions',new Map(),buildReferenceIndex([a,b]),[a,b]);assert.equal(r.capture.capture,'old');assert.equal(r.actual,true)});
test('scroll reference remains actual baseline rather than adjacent capture',()=>{const cs=[1,2,3].map(i=>({...capture,capture:'c'+i,fields:{...capture.fields,frameID:String(i)}}));const r=resolveReference({capture:cs[2],index:2,events:[row('scroll',1,{referenceFrameID:'1',referenceCapture:'outside-recording'})]},'scroll',new Map(),buildReferenceIndex(cs),cs);assert.equal(r.capture.capture,'c1');assert.equal(r.actual,true)});
test('missing baseline is not replaced by an unrelated capture',()=>{const a={...capture,capture:'a',fields:{frameID:'1'}},b={...capture,capture:'b',fields:{frameID:'2'}};const r=resolveReference({capture:b,index:1,events:[row('comparison',1,{referenceFrameID:'999'})]},'comparison',new Map(),buildReferenceIndex([a,b]),[a,b]);assert.equal(r.capture,null);assert.equal(r.title,'직전 갱신');assert.equal(r.actual,false);assert.ok(r.missing.includes('999'))});
test('references never cross capture stream',()=>{const a={...capture,fields:{frameID:'1',stream:'a'}},b={...capture,fields:{frameID:'2',stream:'b'}};assert.equal(resolveReference({capture:b,index:1,events:[]},'original',new Map(),buildReferenceIndex([a,b]),[a,b]).capture,null)});
test('unchanged exclusion retains actual refinement work',()=>{assert.equal(isUnchanged({method:'none',reason:'unchanged'}),true);assert.equal(isUnchanged({method:'full',reason:'unchanged'}),false)});
test('view selects its own reference without cross-stage fallback',()=>{const cs=[1,2,3].map(i=>({...capture,capture:'c'+i,fields:{frameID:String(i)}}));const m={capture:cs[2],index:2,previousDraw:row('display.drawn',0,{},null,'c1'),events:[row('change.analyzed',0,{referenceCapture:'c2'}),row('comparison',0,{referenceCapture:'outside-recording',referenceFrameID:'999'}),row('ax.plan',0,{referenceCapture:'c1'})]};const keys=new Map(cs.map(c=>[c.capture,c]));const get=layer=>resolveReference(m,layer,keys,buildReferenceIndex(cs),cs);assert.equal(get('original').capture.capture,'c2');assert.equal(get('grid').capture.capture,'c2');assert.equal(get('comparison').capture,null);assert.equal(get('regions').capture.capture,'c1');assert.equal(get('result').capture.capture,'c1');assert.equal(get('result').title,'직전 표시');assert.equal(get('yomi').capture.capture,'c3');assert.equal(get('scroll').capture,null)});
test('settle and unchanged markers coexist without changing method or outcome',()=>{
 const es=[capture,row('change.analyzed',0,{kind:'unchanged'},null),row('capture.skipped',.01,{reason:'unchanged'},null),row('ax.settle.started',.02,{},null),...task('full').slice(1)];
 const m=summary(es);assert.equal(m.method,'full');assert.equal(m.status,'completed');const marks=timelineMarkers(m);assert.equal(marks.settled,true);assert.equal(marks.unchanged,true);assert.equal(marks.label,'안=');
});
test('unchanged is distinct from unexecuted and unknown',()=>{
 const idle=summary([capture,row('change.analyzed',0,{kind:'unchanged'},null),row('capture.skipped',.1,{reason:'unchanged'},null)]);assert.equal(timelineMarkers(idle).label,'=');assert.equal(idle.method,'none');
 assert.equal(timelineMarkers(summary([capture,row('capture.replaced',.1,{},null)])).label,'');
 assert.equal(timelineMarkers(summary(task('full'))).label,'');
});
test('settle marker belongs only to the first task started after settle',()=>{
 const es=[...task('full'),row('ax.settle.started',.5,{},null),row('task.started',.6,{},'settle'),row('ax.actual',.7,{strategy:'full'},'settle'),row('task.ended',.8,{outcome:'completed'},'settle'),row('task.started',.9,{},'later')];
 const m=summary(es);assert.equal(timelineMarkers(m,m.attempts.find(t=>t.id==='t')).settled,false);assert.equal(timelineMarkers(m,m.attempts.find(t=>t.id==='settle')).settled,true);assert.equal(timelineMarkers(m,m.attempts.find(t=>t.id==='later')).settled,false);
 const ready=summary([...task('full'),row('ax.settle.ready',.5,{},null)]);assert.equal(timelineMarkers(ready).settled,false);
});
test('a deferred stroke can be accepted later without another capture',()=>{
 const m=summary([capture,row('change.analyzed',.01,{kind:'unchanged',reason:'caret_candidate'},null),
  row('capture.skipped',.01,{reason:'unchanged'},null),row('change.analyzed',.81,{kind:'localOrScroll',reason:'persistent_bar'},null),
  row('task.started',.82),row('task.ended',.9,{outcome:'completed'})]);
 assert.equal(m.change,'localOrScroll');assert.equal(m.decision,'persistent_bar');
 assert.equal(m.status,'completed');assert.equal(isUnchanged(m),false);assert.equal(summaryReason(m),'');
});
test('submission, draw with no paint, and translated progressive draw are distinct',()=>{
 const m=summary([capture,row('ocr.preview.submitted',.01,{},null),row('ocr.preview.drawn',.02,{painted:'0'},null),
  row('ocr.preview.submitted',.03,{},null),row('ocr.preview.drawn',.04,{painted:'2'},null),
  row('ocr.preview.submitted',.05,{},null)]);
 assert.equal(m.preview.submitted,3);assert.equal(m.preview.drawn,2);assert.equal(m.preview.painted,1);
 assert.equal(m.first,null);assert.equal(m.final,null);
});
test('an explicit AX settle request belongs to its own task',()=>{
 const m=summary([capture,row('refresh.request',.01,{trigger:'ax_settle'}),row('task.started',.02),
  row('task.ended',.4,{outcome:'completed'}),row('task.started',.6,{},'next')]);
 assert.equal(timelineMarkers(m,m.attempts[0]).settled,true);assert.equal(timelineMarkers(m,m.attempts[1]).settled,false);
});
test('an undrawable atomic result is attributed to its task without claiming a draw',()=>{
 const m=summary([{...capture,fields:{mode:'ax',style:'atomic'}},row('task.started',.01),
  row('ax.atomic.deferred',.02),row('task.ended',.03,{outcome:'completed'}),
  row('task.started',.3,{},'next')]);
 assert.equal(m.attempts[0].deferred,true);assert.equal(m.attempts[0].finalDraw,null);
 assert.equal(m.attempts[1].deferred,false);assert.equal(m.preview.drawn,0);
});
test('a restored confirmed screen is drawn without claiming another recognition',()=>{
 const m=summary([{...capture,fields:{mode:'ocr',provider:'hybrid'}},row('processing.start',.01),
  row('ocr.restored',.02,{referenceFrameID:'3'}),row('display.submitted',.03),
  row('display.drawn',.04,{windowVisible:'true',hasComposite:'true'})]);
 assert.equal(m.engine,'hybrid');assert.equal(m.method,'none');assert.equal(m.status,'completed');
 assert.equal(m.final,40);assert.equal(m.preview.drawn,0);
});
console.log(checks+' report model checks passed');
