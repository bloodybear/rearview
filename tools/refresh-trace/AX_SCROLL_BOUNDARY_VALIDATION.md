# AX 세로 스크롤의 가로 넘침 판정

## 변경

`AXPartialReads.prepare`는 이동 전·후 footprint 전체의 가로 포함을 요구하지 않는다. 이미지에서 검증한 본문과 양수 너비로 겹치고, 본문 소속이며, 이동 전·후의 전체 세로 범위가 1pt 여유 안에 들어와야 한다. 좌표를 안전하게 변환할 수 있어야 하며 이동 후 변경 영역과 겹치면 새로 읽는다.

관측 영역 밖의 움직이는 컨테이너를 고정 요소라고 추정하지 않는다. 본문 밖 고정 요소의 비이동 재사용은 유지한다. 원본 문단·라인·footprint는 자르지 않고 이동 재사용 좌표의 y만 변경한다. 실제 AX 뷰포트를 얻기 위한 추가 호출은 없다.

추적에 `sourceRect`, `projectedRect`, `movesWithBody`, `reason`을 추가했다. 기존 `rect`와 `kind`는 유지한다. `reuseDecisions`는 사유별 집계이며 추적이 켜졌을 때만 만든다. 박스 툴팁과 `ax.actual` 상세에서 사유를 볼 수 있다.

## 자동 검사

`swift test --filter 'AXPartialCollectionTests|testAXScrollReuse'` — 21건 통과. 로그 `/tmp/ax-scroll-boundary-tests.log`.

- 왼쪽·오른쪽·양쪽 넘침과 양방향 이동: 캐시 적중, x·원본 footprint 보존, 추가 native read 없음.
- 이동 전/후 상하 경계·변경 영역·고정 영역·알 수 없는 좌표·관측 영역 밖 움직임: 재수집 유지.
- 연속 이동 누적과 여러 속성 묶음 좌표 이동: 기존 검사 유지.
- 사용자 524번 프레임 좌표의 16개 컨테이너: 기하학적 후보 14개, 상하 경계 제외 2개. 이 검사는 과거 AX 객체의 캐시 적중을 재현한 것이 아니다.

## 실제 고정 보고서

- `rich-r04`, `rich-tab-checks`에 대해 개발 앱 빌드·서명 → 재생 → 실제 AX 수집 → 제품 번역 → 네이티브 표시 → 기존 고정 HTML 생성을 실행했다. 일괄 실행 첫 시도에서 rich-r04의 사이드바·스크롤 상태 검증이 실패했으며 기록을 보존했다.
- rich-tab-checks 성공: `notion-fixtures/evaluations/20261207T015116Z-e1ee0d28f5c2/B5460E8D-5DDA-4B7E-8820-7933DDADC726/index.html`.
- rich-r04만 재시도 후 성공: `notion-fixtures/evaluations/20261207T015247Z-462ddaa6a637/4A293E2B-477A-48E0-91CC-9C2D75BE4DB2/index.html`.
- 로그 `/tmp/ax-boundary-scenarios.log`, `/tmp/ax-boundary-r04-retry.log`. 전체 시나리오 묶음으로 확대하지 않았다.

## 실제 재사용/전체 수집 비교 방법

개발 전용 `--verify-ax-scroll-boundaries`는 공개 NativeSessionAXProvider를 그대로 사용한다. 일반 시나리오 재생으로 확인된 창의 현재 AX를 읽고, 현재 문단 오른쪽보다 20pt 좁게 선택 영역을 정한다. 전체 수집 기준을 commit한 뒤 배경 스크롤을 수행한다. 같은 위치에서 새로 전체 수집해 이동량을 관측하고, 이전 기준을 사용한 세로 이동 재사용을 요청한다. 이것은 픽셀 이동 추정 알고리즘의 성능 검증과 별개로, 이번 AX 읽기 캐시 경계 판정을 검사한다.

텍스트가 같은 고유 문단의 좌표 이동으로 세로 이동량을 검증하며, 최소 3개 일치와 일관된 이동량을 요구한다. 수집 원문·문단/원본 박스·라인 텍스트/범위/박스가 전체 수집과 같은지 비교한다(좌표 오차 허용 0.75pt). 최소 하나 이상의 이동 컨테이너와 실제 재사용 read가 있어야 통과한다. 위·아래 두 번 검사하고 실제 스냅샷과 집계를 로컬에 저장한다. 제품 설정이나 fixture 본문을 변경하지 않는다.

```sh
REARVIEW_SIGNING_IDENTITY='Rearview Development' scripts/package_app.sh dev
python3 tools/refresh-trace/verify_ax_scroll_boundaries.py --output .local/ax-scroll-boundary/live
```

## 보존한 도구 검증 실패

- `live-1`: 재생의 정상적인 zoom unsupported 반환 코드 2를 검증 드라이버가 실패로 취급했다. 기존 실행기의 허용 조건과 동일하게 수정했으며 다른 재생 실패는 계속 차단한다.
- `live-2`, `live-3`: 배경 스크롤 후 비교에 필요한 유효 이동량 조건을 만족하지 않아 실행이 중단됐다. 캐시 재사용 성공으로 세지 않는다. 검증 도구는 전체 스냅샷과 측정 이동량을 남기도록 보완했다.

캡처·원본 데이터는 커밋하지 않는다. 부분/스크롤 처리의 모든 시각적 품질이나 임의의 문서·중첩 스크롤 영역을 검증했다고 주장하지 않는다.

## 실제 검증 결과

`.local/ax-scroll-boundary/live-4/verification.json`의 두 단계가 통과했다. 선택 영역은 문단 오른쪽보다 20pt 좁다. 스냅샷은 같은 폴더의 `baseline`, `1-full`, `1-reuse`, `2-full`, `2-reuse`에 있다.

| 이동 | 실제 전략 | 이동 재사용 컨테이너 | 재사용 read | 전체 수집과 비교 | 전체 → 재사용 경과시간 | 전체 → 재사용 native read |
|---|---|---:|---:|---|---|---|
| -160pt | scroll | 5 | 436 | 28문단, 차이 0 | 115.9 → 113.1ms | 2399 → 2744 |
| +160pt | scroll | 6 | 482 | 22문단, 차이 0 | 105.8 → 80.3ms | 2419 → 1937 |

이동 전 상하 경계로 각각 24/41개, 이동 후 경계로 각각 2개를 제외했다. 원문·문단/원본 박스·라인 텍스트/범위/좌표가 전체 수집과 일치했다(좌표 허용치 0.75pt). 모든 raw AX 관측값이나 번역 품질 일치 검증은 아니다.

단회 순차 측정으로 캐시·수집 순서 영향을 포함한다. 첫 단계의 native read는 오히려 증가했으므로 성능이 항상 개선된다고 주장하지 않는다. 판정 단계는 메모리에서 검사하며 추가 AX 조회는 없다. 이번 검증은 가로 넘침 때문에 재사용이 전부 막히던 문제의 해소와 결과 일치를 확인한 것이다.

최종 회귀 검사 21건 통과: `/tmp/ax-scroll-boundary-final-tests.log`. 보고서 모델 검사 21건도 통과했다. 개발 앱 strict codesign 검증 성공. 검증 전용 경로는 개발 빌드에만 포함된다. 최신 도구 빌드·서명 로그는 `/tmp/ax-boundary-verifier-package.log`다.

실제 GUI 검증에는 `orca-computer-use` 스킬의 배경 스크롤을 사용했고 입력 효과는 후속 AX 좌표로 검증했다. 자료는 로컬에 보존했으며 커밋하지 않았다.
