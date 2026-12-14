# 갱신 추적 시각화 검증 — 2026-12-07

## 자동·브라우저 검사

- `swift test --filter 'RefreshTraceTests|testAXPartialAutomaticRefreshCommitsBaselineAndSettlesWithFullCollection|testAXScrollReuseFollowsCommittedFramesAndSettlesWithFullCollection|testYomiSeparateIntervalsWakeLatestFrameAndThrottleFailedPartial'` 및 Vision 대응 검사: XCTest 18건 성공. 로그 `/tmp/trace-final-integration-tests.log`.
- `node tools/refresh-trace/test_report.mjs`: 16건 성공. 취소와 처리 방식의 독립성, 실제 스크롤 적용, 전체 복귀, 종료 이벤트의 비성공 의미, 미완료 시간, 복수 작업, 비표시 draw 제외, 중복 대기 합집합을 검사했다. 1만 캡처 요약은 단일 로컬 실행 약 13ms이며 제품 처리 속도 벤치마크가 아니다.
- `python3 tools/refresh-trace/check_browser.py <page>`: Orca 브라우저 조작 19건 성공. 120개 합성 캡처에 대해 필터 AND/OR, 빈 결과, 필터 밖 직접 이동, 키보드·스크롤, 오버레이 토글, 접힌 상세, 가로 넘침 없음, 그래프 드래그를 확인했다. 로그 `/tmp/trace-browser-final-tests.json`.
- 합성 UI 보고서 `.local/refresh-trace/ui-review/index.html`의 시각 검토를 수행했다. 이는 반복된 예시 이미지와 합성 시간 자료이며 실제 OCR/CPU 성능 자료가 아니다.
- 첫 브라우저 검사에서 선택 포인터가 스크롤 컨테이너 밖으로 넘치는 문제를 확인·수정했다. 수정 후 19건 모두 통과했다.

## 실제 실행·배포 결과

- `rich-r04 --collector rearview --refresh-trace --ax-coordinate-correction yomi --ax-measure-live-draw --ax-repeat 1 --reuse-replay-app`: 1/1 성공, 선택 48개, 문단 번역 22개, 번역 실패 0. 빌드·재생·실제 AX 수집·제품 번역·실제 그리기·기존 고정 HTML 보고서를 완료했다.
- 고정 보고서: `notion-fixtures/evaluations/20261206T175954Z-3d5ab8a31357/4FE38F48-205E-4F61-B529-2363DA5D0B3B/index.html`.
- 추적 보고서: 같은 실행의 `refresh-traces/2F031275-1C10-4A71-BBF7-1B819DEEF92F/index.html`. 캡처 13개, 실제 갱신 1개, 변화 없음 생략 12개, 실제 그리기 1회, 저장 누락·미완료 0. 실제 브라우저에서 이미지 로드와 시간 카드(캡처→표시 691.8ms / 작업 686.1ms), 단계별 막대, 가로 넘침 없음, 최종 화면을 확인했다.
- 실제 AX 보고서 스크린샷: `.local/refresh-trace/ui-review/actual-ax-report.png`.
- 제품 OCRService의 `small-reverse` 재생을 Vision/Yomi 각각 스크롤 켬 한 조건씩 실행해 2/2 완료했다. 최신 결과 `.local/refresh-trace/ui-ocr-final/live.json`, 연속 기록 `.local/refresh-trace/ui-ocr-final-traces/`. 두 기록 모두 저장 누락·미완료 0. OS 캡처·실제 번역 지연은 제외하며 실제 draw가 없는 재생에서는 표시시간을 —로 유지한다.
- OCR 내부 간격 대기를 작업 ID에 연결한 보완 후 관련 대기 통합 검사 2개와 기록 검사 14개를 다시 통과했다(`/tmp/trace-final-wait-tests.log`). 명시적 작업 대기가 `deferred`로 기록되는 추가 검사도 통과했다(`/tmp/trace-deferred-test.log`). 중복 제외 대상 XCTest는 총 19건이다.
- 합성 1만 프레임을 실제 브라우저에 표시하고 5000번째 프레임 선택 약 8.2ms, 전체 결과 필터 갱신 약 142ms를 확인했다(`/tmp/trace-large-browser.json`). 프레임 이동 시 전체 목록을 재생성하지 않는다. 이 수치는 한 번의 로컬 UI 측정이다.
- 최종 개발 앱 패키징·서명: `dist/Rearview-dev.app`, 로그 `/tmp/trace-final-ui-package.log`. 추적 구현은 기존과 같이 개발 빌드 조건 안에 있다.
- 기존 보고서 재생성은 저널·manifest를 보존한다는 테스트를 통과했다. 최종 실제 보고서의 HTML과 현재 소스 템플릿 일치도 확인했다.

## 보존한 초기 실패

- `batch-20261206T175142.733134Z`: 빌드 중 소스 수정으로 개발 앱 패키징 실패. AX 수집 성공으로 세지 않았다.
- `batch-20261206T175419.625618Z`: 실제 수집·번역·완료 이벤트와 추적 356캡처가 존재하지만 반복 완료 대기에서 실행기를 종료했다. 명령 완료 영수증과 고정 보고서는 없으므로 전체 파이프라인 성공으로 세지 않았다. 자료·실패 기록을 보존했다.

- 추가 브라우저 검사에서 변경 비교만 하고 OCR을 생략한 프레임의 시간 막대, 스크롤 미리보기의 별도 표시시간과 본 결과 표시시간 구분을 확인했다. 복수 작업 선택기로 취소된 재시도의 전체갱신과 이전 성공 작업을 각각 확인했다.

## 한계

과거 기록에 없는 취소 사유·대기 시작/종료·실제 draw는 복원하지 않는다. 기존 `processing.finished`만으로 성공을 판정하지 않는다. 단계별 막대는 확인 가능한 구간만 표시하며 CPU 사용시간을 추정하지 않는다. 실제 시나리오 성공은 다른 문서·스크롤 패턴의 시각 품질 전반을 보장하지 않는다.

## 기준 비교·기본 필터 후속 개선

- 모든 보기의 기준 이미지 상시 표시, 같은 캡처 흐름의 번호를 통한 연결 복구, 실제 비교 기준 / 직전 캡처 선택기를 추가했다. 서로 다른 스트림의 이미지를 기준으로 연결하지 않는다.
- 스크롤 보기의 양쪽 번호 대응점(기준 주황 / 현재 초록), 단계별 ms 직접 표시, 기본 변경 없음 제외, 범례의 항목별 필터 상태 표시를 검증했다. 점은 기록된 이동량을 나타내는 비교 보조점이다.
- 순수 데이터 검사 21건, 후속 브라우저 조작 검사 27건 통과. 로그 `/tmp/trace-reference-mode-browser.json`, `/tmp/trace-reference-tests.log`.
- 최신 패키징 로그: `/tmp/trace-reference-mode-package.log`.

- 최종 선택기는 실제 비교 기준이 없을 때 직전 캡처를 자동으로 대신 표시하지 않는다. 직전 캡처 모드에서는 필터와 무관하게 바로 앞 수신 캡처를 표시한다. 스크롤 기준이 다르면 대응점은 생략한다. ‘32×24 감지’로 변화 감지 방식을 명시했다.

## AI 질문용 화면 정보 복사

- 탐색 줄의 복사 버튼으로 실제 클립보드 성공 응답을 확인했다. 보고서·events.jsonl 경로, captureKey·frameID·taskID·event sequence, 선택 보기·실제 기준/직전 캡처 선택과 이미지 경로, 엔진·시간·필터·배율·스크롤 위치를 보존한다.
- 클립보드 API와 기존 복사 방식이 모두 실패하는 조건을 주입해 직접 복사할 선택된 텍스트가 펼쳐지는 것도 확인했다. 복사 실패를 성공으로 표시하지 않는다.
- ‘변경 없음 숨김’이 details 밖에 존재하고 필터를 접어도 표시되는지 확인했다.
- 브라우저 회귀 검사 31건 통과: `/tmp/trace-clipboard-browser.json`. 기록기 XCTest 15건 통과: `/tmp/trace-clipboard-tests.log`. 제품 수집·OCR 스케줄링 변경은 없다.
- 개발 앱 패키징 로그: `/tmp/trace-clipboard-package.log`.
