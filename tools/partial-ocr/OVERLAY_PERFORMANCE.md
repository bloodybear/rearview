# 오버레이 갱신 실험

2026-12-12. 기준 커밋은 `5938981`, 스크롤 후보는 `81654e0`이다. 같은 Mac에서 2× 캡처, 일→한 번역, 원자적 표시, 12 FPS 기본 설정으로 측정했다. 별도 표기가 없으면 OCR 입력은 2880×1864 픽셀이다. 제품 후보는 실험 커밋에 보존했다.

## OCR 오버레이

같은 입력으로 캡처 상한을 12, 24, 24, 12 FPS 순서로 바꿨다. 조건별 단발 변경 12회와 150ms 간격 입력 40회의 버스트 두 번이다. 단발 지연은 픽스처가 변경을 반영한 시점부터 해당 위치의 변경 텍스트를 인식한 프레임이 가시 창에 실제 그려진 시점까지다. 버스트에서는 인식 작업 프레임마다 첫 가시 composite draw를 센다. 모든 버스트에서 최종 안정 상태를 확인했다. 각 프레임의 번역 의미와 좌표를 전수 검수하지 않았으므로 표시 FPS는 품질까지 검증한 유효 FPS의 상한이다.

|엔진·입력|12→24 FPS 표시율|원본 반영→draw p95 (ms)|입력 중 CPU (%)|정지 구간 CPU (%)|
|---|---:|---:|---:|---:|
|Yomi 단일 문장|6.5→6.5|174→151|59→81|32→51|
|Yomi 스크롤|6.5→6.7|179→164|73→98|31→51|
|Vision 단일 문장|6.5→6.5|258→200|92→118|31→49|
|Vision 스크롤|1.2→1.2|952→897|171→199|31→50|

24 FPS는 단발 반응을 앞당기지만 상시 CPU 부담이 커서 기본값으로 채택하지 않았다. 첫 12 FPS 스크롤 실행에서 인식 중앙값은 Vision 721ms, Yomi 15ms였다. 별도 신규 텍스트 조건에서 Vision 전체 최소 간격을 500→200ms로 낮춰도 표시율은 모두 2.0 FPS, 원본 반영→draw p95는 각각 821·831ms였다. 인식 도중 다음 작업이 대기하는 조건에서는 최소 간격만 줄여 얻는 이득이 작았다. 신규 텍스트 실험은 스크롤 후보 빌드에서 수행해 이전 표와 직접 비교할 수 없다.

## AX 스크롤

세 문서에서 각 12회 양방향 스크롤을 실행했다. 저장 이미지 5쌍 중 첫 네 쌍의 이동은 기본 픽셀 추정과 Vision 등록에서 모두 −80, +80, −160, +160px이었다. 이동 영역에 남은 고정 샘플이 5·3·6·6개여서 재사용을 거부했다. 마지막 −922px는 높이의 1/3 탐색 범위 밖이다. 등록 알고리즘을 교체해도 검증 통과 수는 0/5였다.

고정 샘플이 모두 이동 지지점의 상하 바깥에 있을 때만 이동 영역을 좁히는 후보는 저장 이미지와 실환경에서 모두 2/5를 통과했다. 실제 AX 전체 대조와 내용·좌표가 5/5 일치했다. 통과한 두 건 모두 `no_reusable_containers`로 전체 수집했다.

|문서|실제 번역 draw/s 기준→후보|캡처→draw 중앙값 (ms)|최장 공백 (ms)|
|---|---:|---:|---:|
|일반 문서 rich-r04|2.59→3.75|194→181|1742→747|
|긴 문서 reading-big-middle|3.69→3.59|120→121|459→869|
|표 database-wrap-middle|2.96→2.92|252→247|1106→1125|

일반 문서를 역순으로 다시 측정했을 때 후보는 3.28 draw/s·710ms 최장 공백, 기준은 1.07 draw/s·5627ms였다. 같은 12회 입력을 보내는 데 걸린 시간이 각각 약 7.6초와 15초로 달랐다. 일반 문서에서 개선 방향은 반복됐으나 후보 효과의 크기는 분리하기 어렵다. 긴 문서의 최장 공백은 오히려 커졌고 표의 개선도 없어 공통 기본 경로 채택을 보류했다. 일반 문서·표의 고정 번역 이미지에서 본문과 셀 배치를 표본 확인했다. 스크롤 중 모든 draw의 오배치 시간을 측정한 것은 아니다.

각 실행의 스크롤 호출 시간과 중간 원본 화면 수는 조금씩 다르다. 상세 추적을 켠 AX 결과를 OCR 경량 측정과 직접 비교할 수 없다. 기준판 일반 문서·표에서 마지막 단계 export가 진행 중인 문단을 translation_timeout으로 기록했다. 해당 프레임을 성공한 번역으로 보정하지 않았다. 별도의 고정 보고서 두 묶음은 각각 3/3 성공했다. 후보 라이브 측정은 마지막 입력 후 2초간 관측하고 export했다.

표 기준판에서는 실제 foreground 모델 요청 네 배치의 모델 경과시간 중앙값이 403ms, 번역 큐 1.7ms, AX 합성 3.0ms, 미러 합성 4.4ms였다. 큐·합성만 개선해서 최초 번역을 200ms 이내로 만들 수 있는 예산은 아니다. 보정용 Yomi는 기존대로 AX 수집과 병행했다. 캡처 이미지의 소유권을 유지하면서 Swift Data 브리지를 제거한 별도 2880×1864 버퍼 실험은 양쪽 픽셀 완전 일치, 교대 순서 각 30회에서 변환 중앙값 5.77→5.80ms여서 폐기했다.

## 재현과 결과 위치

개발 서명 환경에서 저장소 루트를 기준으로 실행한다. 출력 디렉터리는 실행별로 새 경로를 지정한다.

```sh
scripts/local/package_app.sh dev
python3 tools/partial-ocr/compare_overlay.py .local/overlay-ab
python3 tools/partial-ocr/summarize_overlay.py .local/overlay-ab
python3 tools/partial-ocr/compare_overlay.py .local/overlay-interval --provider vision --scenario scroll --fresh-text --compare-interval
```

AX 고정 보고서의 실행 인자는 `python3 notion-fixtures/tools/run_ax_prototype.py rich-r04 reading-big-middle database-wrap-middle --collector rearview --ax-measure-live-draw --ax-coordinate-correction yomi --reuse-replay-app`이다. 서명 환경을 로드한 뒤 실행한다. 실제 스크롤은 대상 시나리오를 재생한 직후 `python3 tools/partial-ocr/drive_ax_scroll.py <해당 result.json> <새 결과 디렉터리>`로 실행하고 `summarize_ax_scroll.py`에 결과 디렉터리를 전달한다.

- [기준 고정 보고서](../../notion-fixtures/evaluations/batch-20261211T220033.536087Z/index.html) · [후보 고정 보고서](../../notion-fixtures/evaluations/batch-20261211T221206.377548Z/index.html)
- [OCR 원자료와 재생 로그](../../.local/overlay-refresh-performance/) · [실제 AX 스크롤 추적](../../.local/yomi-temporal/live/)
