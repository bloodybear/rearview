# AX 오버레이 표시 지연 비교 · 2026-12-12

실험 브랜치의 d5872d2에서 보고서 실행기가 실제 표시 설정을 읽도록 수정했다. 이전 실행기는 점진 표시를 전달해도 세션 기본값 atomic을 사용했다. 해당 기록은 점진 표시 비교에서 제외했다. 12f7cd4에서 방문한 AX 노드를 CFHash와 CFEqual로 색인하고, 문단 완료 때마다 정렬하던 결과를 원래 순서로 저장했다. 점진 표시에서는 번역 가능한 결과가 오기 전 비대상 문단만으로 중간 렌더링을 시작하는 일을 줄였다. 3b58c25에서 제품 후보를 되돌렸다.

## 숫자를 읽는 법

일→한, Yomi 보정, 12 FPS, AX 전체 250ms·부분 50ms·안정 200ms를 사용했다. 경량 실행에서 입력 중 실제로 보인 AX 번역 프레임의 첫 draw와 캡처 콜백을 연결했다. 최신 표시율은 draw 이전에 추가 변화가 감지되지 않은 캡처 수를 입력 시간으로 나눴다. 캡처 사이에 발생한 변화와 판독 오류는 놓칠 수 있다. CPU는 실행 중 전체 프로파일 표본의 평균이다. 마지막 입력 후 지표는 입력 종료 이후 수신한 캡처의 첫 draw이므로 최종 셀 정확성까지 보증하지 않는다.

|표 점진 표시 · 6회 이동|첫 표시 p95 ms|최신 표시/s|최장 공백 ms|입력 종료 후 ms|CPU %|
|---|---:|---:|---:|---:|---:|
|기준 3|317.6|1.19|1624|555|66.3|
|후보 3|261.6|1.71|677|365|72.5|
|후보 4|286.7|1.23|614|431|71.0|
|기준 4|304.1|1.43|707|534|73.6|

표에서 첫 표시 p95 개선 폭은 17.6%, 5.7%였다. 각 조건 11~12개 draw로 꼬리 지연의 표본이 작다. 첫 쌍은 입력 시간도 5.04초와 4.10초로 달랐다. 별도 상세 추적에서 직전 화면과 같은 고유 문구의 표시 p95는 356→341ms, 새 문구는 722→629ms였다. 반복 문구는 제외했다. 관측 개수가 다르며 문구를 셀 ID 대신 사용한 보조 검사다.

일반 문서는 첫 표시 p95가 276→210ms였다. 긴 문서는 126→207ms, 역순 재검증에서도 160→226ms였다. 표 최신 표시율의 개선 방향이 바뀌었고 긴 문서의 지연 증가가 5% 허용치를 넘었다. 단독 방문 검사에서 실제 Notion 객체 912개의 중복 판정이 평균 11.23→0.13ms로 단축됐으나 결합 변경을 채택할 근거는 부족하다. 한 번에 표시한 표의 완전한 기록에서는 기준 641ms와 후보 621·699ms였다. 일부 긴 실행은 이벤트 앞부분이 유실되어 비교에서 제외했다.

최소 간격 종료와 작업 완료 시 세션은 대기 중인 최신 프레임을 이미 재검사한다. 입력이 없던 시간과 구별해 입증된 불필요한 수백 ms 대기를 발견하지 못했다. 보정·번역 정책이나 최소 간격을 바꾸지 않았다. 주요 세 문서의 고정 화면 선택 원문과 박스는 기준과 35·48·3건 모두 일치했다. 자동 검사 135건 중 132건 통과, 외부 입력 필요 3건 건너뜀. Notion 원본 데이터베이스 편집과 모든 중간 화면의 픽셀별 검수는 미실시다. 변경 영역 재조회, 고정 헤더, 늦은 결과 폐기는 자동 검사로 확인했다.

## 재현

Notion 시나리오 재생 직후 아래 실행기에 해당 result.json을 전달한다. 대상은 database-wrap-middle, rich-r04, reading-big-middle이다. 서로 다른 서명 앱 경로와 매번 새로운 결과 경로를 지정한다. 기준→후보와 후보→기준을 모두 실행한다.

```sh
python3 tools/partial-ocr/drive_ax_scroll.py "$replay" "$out" --app "$app" --style progressive --short --light
python3 tools/partial-ocr/ax_light_metrics.py "$out"
python3 tools/partial-ocr/drive_ax_scroll.py "$replay" "$detail" --app "$app" --style progressive --short
python3 tools/partial-ocr/ax_scroll_cells.py "$detail"
python3 tools/partial-ocr/ax_scroll_latency.py "$detail"
```

저장한 측정 자료는 [.local/yomi-temporal/live](../../.local/yomi-temporal/live/)의 ax-short-*, ax-light-*, ax-cell-*에 있다. [빌드와 테스트 로그](../../.local/ax-refresh-next/)에는 전면 앱 변경으로 실패한 재생 기록, 수식 반복 갱신 시간 초과와 단일 수집 재실행 기록을 남겼다.

## 단일 셀과 첫 표시 확인

별도 AppKit 프로세스에 실제 텍스트 필드 두 개를 배치했다. AX로 읽은 위치와 크기를 바탕으로 두 셀의 캐시 경계를 만들고, 첫 셀 수정·삭제·재입력 세 경우에 실제 값을 전체 읽기와 대조했다. 세 경우 모두 변경 셀 1회 조회, 옆 셀 1회 재사용, 값 차이 0건이었다. 이 검사는 변경 영역을 직접 지정해 제품 AXPartialReads의 무효화 경로를 확인한다. Notion의 자체 AX 트리 생성이나 캡처 변화 감지는 포함하지 않는다.

```sh
mkdir -p .local/ax-refresh-next
swiftc tools/partial-ocr/ax-cell/main.swift -o .local/ax-refresh-next/Cell
REARVIEW_CELL_FIXTURE="$PWD/.local/ax-refresh-next/Cell" swift test --filter AXCellChangeTests
```

상세 추적의 입력 시작 후 첫 가시 번역 프레임을 표본 확인했다. [기준](../../.local/ax-refresh-next/ax-cell-base5-0.png)과 [후보](../../.local/ax-refresh-next/ax-cell-new5-0.png) 모두 원문이 남아 있다. 첫 번역 draw는 표 전체의 판독 완료 시점보다 이를 수 있다. 스크롤 위치가 달라 두 이미지에서 셀별 오배치 증가 여부는 확정할 수 없다. 최종 경로의 [단일 수집 보고서](../../notion-fixtures/evaluations/batch-20261211T230256.860193Z/index.html)는 표·일반·긴 문서·수식 4/4 성공했다. [반복 수집 실패 기록](../../notion-fixtures/evaluations/batch-20261211T224822.178516Z/index.html)은 별도로 보존했다.
