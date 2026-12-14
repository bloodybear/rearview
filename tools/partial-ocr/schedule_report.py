#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Audit native scheduling experiments without filling missing or failed cells."""
import argparse, collections, html, json, math, statistics
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('root',type=Path);a=p.parse_args();root=a.root

def quantile(values,q=.95):
    return sorted(values)[max(0,math.ceil(len(values)*q)-1)] if values else None

def stat(values):
    return {'n':len(values),'median':statistics.median(values) if values else None,'p95':quantile(values)}

def number(v):return '—' if v is None else f'{v:.1f}'

applied={}
for path in root.glob('*/control.json.events.jsonl'):
    for line in path.read_text().splitlines():
        try:
            e=json.loads(line);serial=e['serial'];applied[serial]=min(applied.get(serial,float('inf')),e['appliedAt'])
        except (ValueError,KeyError):pass
cells=[]
for path in sorted(root.glob('*/live.json')):
    name=path.parent.name
    if not name.startswith(('core-','fresh-','workloads-')):continue
    d=json.loads(path.read_text());runs=d['runs'];rows=d['rows']
    if not runs:
        cells.append({'cell':name,'verified':False,'reason':'no completed run','rows':rows});continue
    run=runs[0];commands=run['burstCommands'];displays=run.get('burstDisplays',[])
    inputs=[e for e in commands if e.get('serial') in applied]
    dimensions=sorted({(e['fields']['width'],e['fields']['height']) for e in run['events'] if e['name']=='capture.received'})
    capture_geometry=';'.join(w+'×'+h for w,h in dimensions)
    full=d['minimumIntervalMS'];part=d['partialMinimumIntervalMS']
    policy='legacy-100' if d['legacySchedule'] else f'full{full}-part{part}'
    errors=[]
    if not (path.parent/'success.json').exists():errors.append('process not independently verified')
    if len(rows)!=24 or any(r['timeout'] for r in rows):errors.append('incomplete timed inputs')
    if len(inputs)!=40:errors.append('source did not apply all 40 burst inputs')
    if not run['burstSettled']:errors.append('final content or drain not confirmed')
    if quantile([c['scheduleLateMS'] for c in commands])>50:errors.append('burst input producer late by >50ms p95')
    cells.append({'cell':name,'stage':name.split('-')[0],'profile':'compact' if d['compact'] else 'primary','scenario':d['scenario'],
        'policy':policy,'captureGeometry':capture_geometry,'verified':not errors,'errors':errors,'rows':rows,'drawMS':stat([r['drawLatencyMS'] for r in rows if not r['timeout']]),
        'ocrSpanMS':stat([r['ocrMS'] for r in rows if 'ocrMS' in r]),'preOCRMS':stat([r['preOCRMS'] for r in rows if 'preOCRMS' in r]),
        'postOCRMS':stat([r['postOCRMS'] for r in rows if 'postOCRMS' in r]),
        'burst':{'inputs':len(commands),'sourceApplied':len(inputs),'visibleDuringInput':sum(e['uptime']<=commands[-1]['started'] for e in displays) if commands else 0,
            'visibleIncludingDrain':len(displays),'inputCPUPercent':run.get('burstInputCPUPercent'),'inputLateMS':stat([c['scheduleLateMS'] for c in commands]),
            'sourceApplyDelayMS':stat([(applied[c['serial']]-c['started'])*1000 for c in inputs]),'settled':run['burstSettled']},
        'eventCounts':dict(collections.Counter(e['name'] for e in run['events']))})

groups=collections.defaultdict(list)
for c in cells:
    if c.get('verified'):groups[(c['stage'],c['profile'],c['scenario'],c['policy'],c['captureGeometry'])].append(c)
aggregates=[]
for (stage,profile,scenario,policy,geometry),group in sorted(groups.items()):
    values=[r['drawLatencyMS'] for c in group for r in c['rows']]
    aggregates.append({'stage':stage,'profile':profile,'scenario':scenario,'policy':policy,'captureGeometry':geometry,'repeats':len(group),
        'drawMS':stat(values),'visibleDuringInput':[c['burst']['visibleDuringInput'] for c in group],
        'inputCPUPercent':[c['burst']['inputCPUPercent'] for c in group]})
# The adoption gate requires independently completed forward/reverse runs on both fixtures
# and both full intervals; missing evidence cannot select the unlimited default.
gates=[]
for profile in ['primary','compact']:
    for full in [200,500]:
        base=next((r for r in aggregates if r['stage']=='core' and r['profile']==profile and r['policy']==f'full{full}-part100'),None)
        unlimited=next((r for r in aggregates if r['stage']=='core' and r['profile']==profile and r['policy']==f'full{full}-part0'),None)
        gate={'profile':profile,'fullMS':full,'passed':False}
        if base and unlimited and base['repeats']>=2 and unlimited['repeats']>=2:
            visible0=statistics.mean(unlimited['visibleDuringInput']);visible100=statistics.mean(base['visibleDuringInput'])
            throughput=visible0/visible100-1 if visible100 else 0
            latency=1-unlimited['drawMS']['p95']/base['drawMS']['p95']
            cpu=statistics.mean(unlimited['inputCPUPercent'])/statistics.mean(base['inputCPUPercent'])
            regression=unlimited['drawMS']['p95']/base['drawMS']['p95']-1
            gate.update({'throughputGain':throughput,'p95Gain':latency,'cpuRatio':cpu,'p95Regression':regression,
                'passed':(throughput>=.1 or latency>=.1) and cpu<=1.5 and regression<=.05})
        else:gate['reason']='missing complete paired repetitions'
        gates.append(gate)
selection={'defaultPartialMS':0 if all(g['passed'] for g in gates) else 100,'coreGates':gates,
    'provisional':not all('reason' not in g for g in gates),'note':'0ms requires additional workload/fresh-text safety verification. No missing evidence is treated as a pass.'}
summary={'cells':cells,'aggregates':aggregates,'selection':selection}
(root/'schedule-summary.json').write_text(json.dumps(summary,ensure_ascii=False,indent=2))
lines=['<!doctype html><html lang="ko"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Yomi 갱신 정책 검증</title>',
'<style>body{font:16px system-ui;margin:32px auto;padding:0 20px;max-width:1200px;line-height:1.6}.scroll{overflow:auto}table{border-collapse:collapse;width:100%;font-size:14px}th,td{border:1px solid #ccc;padding:8px;text-align:right}a{color:#1769aa}img{max-width:100%}.fail{color:#b11}</style>',
'<h1>Yomi 전체·부분 갱신 정책 검증</h1>',
'<p>주 문서: 1440×900pt, 2열×22행×36자, 약 1,600자, 16pt. 보조 문서: 1200×800pt, 2열×20행×32자, 문단·표·코드 혼합. 12fps 실제 ScreenCaptureKit, Yomi CJK worker 4, 설치된 일본어→한국어 번역, atomic 표시를 사용한다. 비대상 보호 정책은 각 raw JSON에 기록한다.</p>',
'<p>각 조건은 준비 2회·단발 수정 24회·150ms 간격 연속 입력 40회를 실행하고 역순으로 반복한다. 새 원문 조건의 단발 입력 간격은 2초, 캐시 조건은 1초다. 연속 표시는 입력 중 실제 composite draw를 작업 프레임별로 한 번만 센다. 중간 입력은 합쳐질 수 있으므로 표시 수는 입력별 인식 성공률이 아니다.</p>',
'<p>입력 생산자는 메인 스레드와 분리하고 타이머 tolerance를 0으로 지정했다. CPU는 독립 입력 구간 앱 프로세스 전체의 한 코어 기준이며 진단 비용을 포함한다. 표시·OCR 구간 시간과 카운터는 측정 중 별도로 저장하므로 최근 5,000개 진단 이벤트 보존 한계의 영향을 받지 않는다. 조회 중 코드서명·AX 상태 수집을 실행하지 않는다. 이전 전체 스냅샷 조회 및 메인 스레드 입력 실험은 별도 폴더에 보존하고 선정 근거에서 제외한다. OCR span에는 부분 실패 후 전체 복귀 대기가 포함될 수 있다. 새 정책과 구 정책은 같은 개발 빌드의 예약 정책만 바꿔 비교한다.</p>',
f'<p>완료된 조건: {sum(c.get("verified",False) for c in cells)} / 기록된 조건 {len(cells)}. 현재 부분 간격 후보: {selection["defaultPartialMS"]}ms. '+('측정 진행 중.' if selection['provisional'] else '코어 비교가 완료됐으며 아래 기준으로 결정한다.')+'</p>',
'<p>캡처 해상도가 다른 조건은 별도로 집계한다. 마지막 compact/broad 역순 3건은 1200×832(1배), 나머지 compact는 2400×1664(2배), primary는 2880×1864(2배)다. 기본값 결정용 core는 모두 2배다. 표의 캡처 크기는 원시 JSON의 captureGeometry에 보존한다.</p><h2>채택 기준</h2><p>부분 0ms는 두 문서·전체 200/500ms 모두에서, 부분 100ms 대비 연속 표시 수 또는 p95가 10% 이상 개선되고 CPU 비율 1.5 이하, p95 회귀 5% 이내일 때만 기본값 후보가 된다. 새 원문·스크롤·대규모 변경·최종 내용 반영의 안전성도 통과해야 한다. 통과하지 않으면 100ms를 유지한다. 전체 간격의 기존 기본값 500ms와 저장된 사용자 값, 공용 부분 갱신 기본 꺼짐을 보존한다.</p>',
'<div class="scroll"><table><tr><th>단계</th><th>문서</th><th>변경</th><th>정책</th><th>캡처 px</th><th>반복</th><th>표시 중앙/p95 ms</th><th>입력 중 표시 수</th><th>CPU %</th></tr>']
for r in aggregates:
    lines.append('<tr>'+''.join('<td>'+html.escape(str(v))+'</td>' for v in [r['stage'],r['profile'],r['scenario'],r['policy'],r['captureGeometry'],r['repeats'],number(r['drawMS']['median'])+' / '+number(r['drawMS']['p95']),', '.join(map(str,r['visibleDuringInput'])),', '.join(number(v) for v in r['inputCPUPercent'])])+'</tr>')
lines+=['</table></div><h2>실패·미완료 기록</h2>']
failed=[c for c in cells if not c.get('verified')]
lines+=[f'<p class="fail">{html.escape(c["cell"])}: {html.escape(str(c.get("errors",c.get("reason"))))}</p>' for c in failed]
if not failed:lines+=['<p>현재 기록에서 실패한 조건 없음. 아직 생성되지 않은 조건의 성공을 뜻하지 않는다.</p>']
lines+=['<h2>원시 자료</h2><p><a href="schedule-summary.json">통합 JSON</a> · <a href="core-state.json">코어 실행 상태</a> · <a href="fresh-state.json">새 원문 실행 상태</a> · <a href="workloads-state.json">변경 유형 실행 상태</a> · <a href="regression-lifecycle.log">초기 회귀 테스트</a></p>']
for c in cells:
    lines.append(f'<a href="{html.escape(c["cell"])}/live.json">{html.escape(c["cell"])}</a><br>')
lines+=['<h2>설정 화면</h2><img src="settings-yomi.png" alt="Yomi 전체 및 부분 OCR 최소 간격 설정"><p>이미지는 UI 테스트에서 0ms 저장·엔진 전환·꺼짐 비활성화를 검증한 상태다. 제품 기본값을 나타내지 않는다.</p>',
'<p>합성 문서의 결과이며 다른 기기·문서·번역 공급자의 최적값을 보장하지 않는다. 중간 인식의 문구·공백 차이와 모델 오인식은 보정하지 않는다. 실패한 시도는 원시 자료와 함께 보존한다.</p></html>']
# Append only evidence that actually exists; missing final checks stay visible.
if lines and lines[-1].endswith('</html>'):lines[-1]=lines[-1][:-7]
lines+=['<h2>최종 제품 검증</h2>']
validation=root/'product-verification.json'
if validation.exists():
    proof=json.loads(validation.read_text())
    lines.append('<p>'+html.escape(str(proof.get('summary','검증 자료 확인 필요')))+' · <a href="product-verification.json">검증 근거 JSON</a></p>')
else:
    lines.append('<p>최종 제품 빌드·설정 재실행·초기화·최종 내용 대조 검증은 아직 완료로 확인되지 않았다.</p>')
post=root/'post-guard-probes/state.json'
if post.exists():
    proof=json.loads(post.read_text())
    lines.append('<p>빈 ROI 안전성 보완 후 최종 앱 재검증: '+str(sum(c['passed'] for c in proof['cells']))+' / '+str(len(proof['cells']))+' 조건. <a href="post-guard-probes/state.json">실행 기록</a> · <a href="final-build-manifest.json">최종 빌드 해시</a></p>')
    for c in proof['cells']:
        folder=Path(c['path']).relative_to(root)
        lines.append('<p><a href="'+str(folder)+'/final-content-audit.json">'+str(folder)+'</a></p>')
smoke=root/'final-native-smoke/results/live.json'
if smoke.exists():
    proof=json.loads(smoke.read_text())
    lines.append('<p>보완 후 두 엔진 × 부분 갱신 켬/끔 실제 표시 검사: '+str(len(proof['runs']))+' 조건, '+str(len(proof['rows']))+'회 단발 입력. <a href="final-native-smoke/results/live.json">최종 실행</a> · <a href="final-native-smoke/results-pre-empty-guard/failure.json">보완 전 Vision 누락 실패 기록</a>. 기존 텍스트가 있던 crop의 빈 결과는 같은 엔진 전체 OCR로 확인하며, 실제 삭제도 전체 인식 비용이 들 수 있다. 이는 빈 ROI가 없었던 행렬 이후의 안전성 보완이다.</p>')
for phase in ['write','verify-reset']:
    path=root/'ui-validation'/f'settings-{phase}.json'
    if path.exists():
        proof=json.loads(path.read_text())
        lines.append('<p><a href="ui-validation/settings-'+phase+'.json">실제 앱 설정 '+phase+' 결과</a></p><img src="ui-validation/settings-'+phase+'.png" alt="실제 앱 설정 검증 화면">')
        if phase=='verify-reset':lines.append('<p>초기화 후 기본 엔진이 Vision인 것을 검사한 다음 Yomi를 다시 선택한 화면이다. 부분 기능은 기본 꺼짐이며 부분 간격은 비활성 상태다.</p>')
audit_state=root/'final-probes/state.json'
if audit_state.exists():
    proof=json.loads(audit_state.read_text())
    lines.append('<p>최종 내용/구간 검사: '+str(sum(c['status']=='verified' for c in proof['cells']))+' / '+str(len(proof['cells']))+' 완료. <a href="final-probes/state.json">실행 상태</a></p>')
    for c in proof['cells']:
        folder=c['path'];path=root/folder/'final-content-audit.json'
        if path.exists():
            audit=json.loads(path.read_text())
            differences=sum(check['prefixDistance']>0 or check['coverage']<1-1e-9 or ''.join(check['expectedFullText'].split())!=check['mergedText'] for check in audit['checks'])
            lines.append('<p><a href="'+html.escape(folder)+'/final-content-audit.json">'+html.escape(folder)+'</a>: 통과='+str(audit['passed'])+', 대조 '+str(audit['referenceLines'])+'줄, 원시 차이 '+str(differences)+'줄.</p>')
    lines.append('<p>최종 대조는 같은 마지막 이미지의 독립 전체 OCR과 비교한다. 수평 커버리지 95%와 첫 네 글자 편집거리 1 이내를 검사하고 원시 문자열·좌표·차이를 모두 보존한다. 공백·OCR 분할 차이를 허용하는 검사이며 완전한 번역 품질 점수가 아니다.</p>')
phases=root/'phase-summary.json'
if phases.exists():
    proof=json.loads(phases.read_text())
    lines.append('<h2>짧은 실행의 구간 분해</h2><p><a href="phase-summary.json">원본 구간 JSON</a>. 원본 확인 시각은 AppKit display() 완료 확인이며 광학적 모니터 scanout이 아니다. 아래 수치는 서로 겹치는 CPU·벽시계 구간을 포함하므로 단순 합산하지 않는다.</p><div class="scroll"><table><tr><th>문서/새 원문/변경</th><th>원본 확인</th><th>확인→캡처</th><th>변환·메인 큐</th><th>수신→기존 감지</th><th>비교/계획</th><th>비교 후 준비</th><th>간격 대기</th><th>OCR 활성</th><th>번역 벽시계</th><th>합성</th><th>전체 ms</th></tr>')
    for r in proof['rows']:
        if 'missing' in r:
            lines.append('<tr><td colspan="12">'+html.escape(str(r))+'</td></tr>');continue
        values=[str(r['profile'])+'/'+str(r['freshCondition'])+'/'+str(r['changed']),number(r['commandToSourceAckMS']),number(r['sourceAckToCaptureCallbackMS']),number(r['captureConversionAndMainQueueMS']),number(r.get('receiveToCoarseChangeAnalyzedMS')),number(r['comparisonCPUTimeMS'])+'/'+number(r['planningCPUTimeMS']),number(r.get('comparisonCompletedToRecognitionStartMS')),number(r['plannedIntervalWaitMS']),number(r['recognitionActiveMS']),number(r['translationWallMS']),number(r['nativeCompositionMS']),number(r['commandToDrawMS'])]
        lines.append('<tr>'+''.join('<td>'+html.escape(v)+'</td>' for v in values)+'</tr>')
    lines.append('</table></div>')
lines.append('<p>기존 native 수치의 전체 스냅샷 조회 비용과 메인 스레드 입력 생산 영향은 별도 보존하고 이 정책 선정에서 제외했다. 실제로 관측한 새 원문 조건은 개정 번호를 바꾼 문자열과 원문 복원의 교대이며, 임의의 새로운 긴 문서 전체를 대표하지 않는다. 기기·글꼴·문서·번역 공급자별 최적값을 보장하지 않는다.</p></html>')
(root/'report.html').write_text('\n'.join(lines))
print(json.dumps({'verified':sum(c.get('verified',False) for c in cells),'recorded':len(cells),'selection':selection},ensure_ascii=False))
