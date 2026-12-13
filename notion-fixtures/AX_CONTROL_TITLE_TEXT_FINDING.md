# AXTitle 컨트롤의 글자 요소 조사

## 범위

최종 선택된 `AXTitle` 컨트롤에서 실제 글자 요소와 그 좌표를 확보하는 경로를 조사한다. 대상 역할은 현재 Notion에서 관측한 `AXButton`, `AXPopUpButton`, `AXRadioButton`이다. 시나리오마다 같은 UI가 반복되므로 집계 건수는 시나리오별 관측 건수다.

실측 환경은 Notion 7.43.0, Electron Framework 45.1.0, macOS 26.4다. Electron 45.1.0의 DEPS가 지정하는 Chromium 버전은 156.0.8078.49다. 접근성 활성화에는 `AXManualAccessibility`를 사용했다. Electron 소스의 2초 debounce를 반영해 재생 전에 활성화하고 2.5초 후 진행한다. [Electron DEPS](https://github.com/electron/electron/blob/v45.1.0/DEPS), [Electron 접근성 활성화 구현](https://github.com/electron/electron/blob/v45.1.0/shell/browser/mac/electron_application.mm)

## 확보한 경로

### 시작점에서 이전 글자로 나갔다 돌아오기

1. 컨트롤의 `AXTextMarkerRangeForUIElement`를 얻는다.
2. CF 함수로 시작 마커를 복사한다.
3. `AXPreviousTextMarkerForTextMarker`를 조회한다.
4. 그 결과에서 `AXNextTextMarkerForTextMarker`를 조회한다.
5. `AXUIElementForTextMarker`로 글자 요소를 얻는다.
6. 반환 요소와 그 부모의 역할을 확인한다. 부모도 `AXStaticText`이면 부모의 원문과 프레임을 사용한다.

`AXStaticText`라는 macOS 역할에는 Chromium의 `inlineTextBox`도 대응한다. 마커가 반환한 줄 조각의 부모를 확인하면 원문 전체를 가진 `staticText` 요소를 확보할 수 있었다. 노드들을 좌표로 합치는 연산 없이 native 원문과 박스를 얻는 경로다.

앞으로 갔다 뒤로 돌아오는 기존 실험에서는 마커가 컨트롤에 남는 사례가 있었다. 이번 역방향 경로에서는 본문 버튼, DB 보기 탭, DB 셀, 사이드바 제목의 글자 요소가 반환됐다. 시작 쪽과 끝 쪽에서 각각 돌아오는 경로를 비교했다. [Chromium 마커 이동과 요소 조회 구현](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/platform/browser_accessibility_cocoa.mm)

### 줄 경계로 앵커 얻기

컨트롤 시작점의 `AXLineTextMarkerRangeForTextMarker`에서 시작 마커를 복사하거나, 컨트롤 끝점에서 `AXPreviousLineStartTextMarkerForTextMarker`를 조회하면 DB 상태와 열 제목의 글자 요소를 확보할 수 있었다.

`AXNextLineEndTextMarkerForTextMarker`는 사이드바 섹션 제목에서 동작했다. 경계를 넘는 이동에서 다른 UI의 글자 요소가 반환되는 사례도 실측했다. 반환된 역할만 확인하는 조건에는 이 오인식을 방지할 검증이 필요하다.

### 이미 관측한 인접 컨트롤을 앵커로 사용하기

상단 문서 탭에서는 제목 컨트롤 자신의 마커 경로가 글자 요소를 반환하지 못했다. 같은 탭 영역에 이미 관측된 닫기 버튼의 마커에서 이전 글자를 조회하고, 반환된 `AXStaticText`의 부모를 조회하면 탭 제목 전체의 글자 요소를 얻을 수 있었다.

연구 구현은 같은 surface에서 원래 컨트롤 프레임 안에 들어오는 다른 컨트롤을 기존 관측 트리에서 찾는다. 인접 후보는 최대 3개다. 후보 발견에는 추가 AX 조회를 사용하지 않는다. 원래 컨트롤과 연결되는지와 원문·프레임을 검증한다.

### 내부 AX 진단으로 실제 자손을 조회하기

`AXTextMarkerNodeDebugDescription`에 Chromium 내부의 `child_ids`와 `labelledby_ids`가 포함됐다. 이를 따라가면 macOS의 `AXChildren`에 생략된 `staticText`를 확인할 수 있었다.

이 경로는 실측한 56바이트 마커의 Chromium 156 직렬화 레이아웃을 사용한다. 시작 마커의 kind, anchor ID, child index, offset, affinity, tree ID 형식을 확인한 뒤, 같은 트리에서 실제로 반환된 자손 ID를 넣어 읽는다. 노드당 최대 64개 ID, 깊이 16까지 조사하며, 읽기 실패나 남은 분기가 있으면 미완료로 기록한다.

이 경로로 사이드바의 Home·Chat·Meetings와 SVG 다이어그램 안의 여러 글자 요소를 확보했다. 다이어그램 버튼의 AXTitle은 확대 동작을 설명하고, 내부 글자 요소들은 도형 안의 실제 원문을 제공했다.

Home의 글자 박스는 해당 컨트롤 안에 있었다. Chat·Meetings의 내부 글자 박스는 각 컨트롤의 프레임 밖에 있어 이슈별 화면에는 해당 글자 박스를 그리지 않았다. 원시 조사 결과에는 이 요소와 좌표를 보존한다.

이 방법의 의존 대상은 Chromium의 진단 문자열 형식과 마커 직렬화 레이아웃이다. 버전 변경 시 재검증할 항목으로 기록한다. 진단 문자열의 원문 필드는 자유로운 문자열을 포함하므로 필드 파싱의 견고성도 채택 검토 대상이다. [Chromium 진단 API](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/platform/browser_accessibility_cocoa.mm), [AXNodeData 문자열 출력](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/ax_node_data.cc)

## 함께 확인한 조회 경로

`AXChildren`, `AXChildrenInNavigationOrder`, `AXVisibleChildren`, `AXTitleUIElement`, `AXLinkedUIElements`, `AXOwns`와 관련 label 속성을 조회했다. 컨트롤 및 WebArea의 `AXUIElementsForSearchPredicate`와 줄·단어·문장·문단·서식 마커 경로도 비교했다. 노드별 응답은 조사 JSON에 보존한다.

Chromium의 검색은 platform 자식·부모·형제 경로를 사용한다. platform tree에서 생략된 글자 자손을 검색 한 번으로 복원하는 효과는 이번 실측에서 확인하지 못했다. [검색 초기화](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/platform/browser_accessibility_cocoa.mm), [검색 순회 구현](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/platform/one_shot_accessibility_tree_search.cc)

컨트롤 자체의 `AXBoundsForRange`는 실제 글자 요소에서 다시 조회하는 방식으로 바꿔 시험했다. Chromium의 해당 구현은 text 또는 atomic text field에서 unclipped text-range bounds를 제공한다. 글자 요소 확보가 이 좌표 경로를 사용할 수 있게 만든다. [범위 좌표 구현](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/platform/browser_accessibility_cocoa.mm)

## 검증 조건

원문이 컨트롤의 제목과 같은지 확인하는 방법과, 실제 부모 관계를 확인하는 방법을 각각 측정한다.

제목과 글자 요소의 원문이 다른 실측 사례가 있다.

- `Write a comment` 컨트롤의 글자 요소 원문은 `Comment`다.
- DB 설명 셀에서는 AXTitle의 공백 위치에 실제 글자 요소의 개행이 들어간다.
- `💡 Change callout icon` 컨트롤의 글자 요소 원문은 이모지다.
- 다이어그램 확대 버튼의 글자 요소 원문은 그림 안의 여러 레이블이다.

부모 관계 검증은 실제 글자 요소의 `AXParent`에서 시작한다. 원래 컨트롤을 만나면 소유 관계를 확인한다. 다른 컨트롤이나 WebArea·Window를 먼저 만나면 그 후보를 채택하지 않는다. 검사 한도는 16단계다. 추가 조회 수는 실제 부모 깊이에 따라 기록한다.

실험에서는 확보한 원문 전체를 마커 범위로 다시 확인하고 `AXBoundsForRange`로 좌표를 검증한다. 독립적으로 조회한 내부 자손 ID와 복구된 글자 요소 ID를 대조한다. `-node` 비교 경로는 원문·노드 프레임·소유 관계를 얻는 비용을 측정하고, 범위 조회를 통한 독립 검증은 측정 후 수행한다. 다른 비교 경로는 범위 검증 비용까지 측정한다.

## 마커 범위가 빈 사례

Home·Chat·Meetings는 글자 요소가 내부 트리에 존재하지만 컨트롤의 시작·끝 마커가 같은 빈 범위를 가리켰다. 문자 이동은 앞의 검색 단축키에서 뒤의 New page로 넘어갔다. 반복 이동에서도 해당 탭의 글자 요소를 방문하지 않았다.

Chromium은 일부 역할을 platform leaf로 취급하고, leaf의 이름이 `NameFrom::kAttribute`에서 왔을 때 text content를 빈 문자열로 계산한다. 실측한 사이드바 탭의 내부 역할은 `tab`이고 이름 출처는 `attribute`다. [leaf 판정](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/ax_node.cc), [text content 계산](https://github.com/chromium/chromium/blob/156.0.8078.49/ui/accessibility/ax_computed_node_data.cc)

같은 위치의 시작·끝 마커에서도 `CFEqual`이 false를 반환했다. v4 비교 경로에서는 마커 길이와 opaque 바이트의 동일성을 클라이언트 메모리에서 비교한다. 마커 내부 필드를 해석하는 과정은 이 동일성 검사에 필요하지 않다. 바이트가 같으면 인접 컨트롤이나 내부 진단 경로로 전환하는 방법을 측정한다. 추가 AX IPC 없이 반복 조회 비용을 줄이는 조건이다.

## 성능 측정 방식

- 최종 선택된 AXTitle의 동일 AX 핸들에서 측정한다.
- 각 경로를 순서와 역순으로 번갈아 7회 실행한다.
- 첫 샘플과 이후 6회 중앙값, AX 호출 수를 보존한다.
- 시나리오 단위 수치는 노드별 중앙값의 합이다.
- 기본 수집 시간과 조사 시간은 별도로 저장한다.
- v3에서는 기본 수집 이후 부모 관계 기반 마커 경로를 먼저 실행하고, 이후에 전수 진단을 실행한다. 앞선 기본 수집과 다른 컨트롤 조회가 일부 데이터를 warm 상태로 만들 수 있다.
- 활성화 대기, 시나리오 재생, 번역, 보고서 렌더링 시간은 마커 경로의 비용 집계에서 분리한다.

`opaque-owned`는 opaque 마커와 실제 부모 관계를 사용한다. `owned-internal`은 같은 경로에서 확보하지 못한 경우 내부 진단으로 자손 글자 요소들을 조회한다. `internal-owned-node`는 내부 자손 관계를 따라 전체 글자 요소를 확보하는 비용을 직접 측정한다. 여러 레이블을 포함한 SVG에서는 이 경로의 `textNodes` 목록도 검증한다. 제목 일치 기반 경로와도 비교한다.

## 실행과 산출물

조사 옵션을 지정하면 접근성 준비, 빌드, 재생, 수집, 표준 보고서와 이슈별 보고서 생성을 일괄 실행한다. 시나리오를 지정하면 해당 범위만 실행한다.

```sh
python3 notion-fixtures/tools/run_ax_prototype.py --control-title-study database-wrap-left navigation-sidebar-peek
```

수집 폴더의 `control-title-study.json`에는 노드별 API 응답, 원문, 프레임, 내부 소유 관계 대조에 필요한 ID, 측정값, 한도 초과 여부를 저장한다.

배치 폴더의 `control-title-text.html`과 `control-title-text.json`은 조사 결과를 집계한다. 글자 요소 보기에는 기존 HTML 템플릿을 사용한다. 팝업에서 원래 컨트롤 번호와 발견 경로를 확인할 수 있다. 현재 추출 결과 링크도 제공한다.

재실행 결과를 합칠 때는 `summarize_ax_control_text.py`의 `--include-batch`로 추가 배치를 지정한다. 시나리오별로 가장 최근의 성공한 증거를 사용하고 지정한 배치의 모든 실행 시도와 성공·실패 상태를 JSON에 보존한다.

## 이번 조사 결과

재실행 결과를 합쳐 지정한 43개 시나리오의 자료를 확보했다. 최종 선택 AXTitle 1,377건을 조사했다. 내부 자손 조사 미완료와 소유 관계·원문·프레임 대조 오류는 0건이다.

| 관측 결과 | 건수 |
| --- | ---: |
| 일반 마커 경로에서 글자 요소 확보 | 735 |
| 내부 진단에서 추가 글자 요소 확보 | 5 |
| 내부 AX 트리에 글자 요소 없음 | 613 |
| 글자 요소의 프레임이 1pt 등으로 수집 기준에 부족 | 18 |
| 글자 요소가 컨트롤 프레임 밖에 있음 | 6 |

반복되는 UI의 관측도 각각 센다. 글자 요소가 없는 분류는 해당 컨트롤의 내부 트리까지 조회해 확인했다. Home이 일반 마커로 방문되지 않는 사례와, SVG 내부 글자 요소 전체가 필요한 사례의 경로도 확보했다. I04 분기 그림과 I05 순서 그림에서는 각각 화면에 있는 글자 노드 11개를 내부 조회로 확보하고 검증했다.

[통합 조사 보고서](evaluations/batch-20261111T022413.796340Z/control-title-text.html), [집계 원본](evaluations/batch-20261111T022413.796340Z/control-title-text.json), [완료 점검](evaluations/batch-20261111T022413.796340Z/control-title-text-audit.json)

### 단순한 조건으로 구분할 수 있는 후보

이미 관측한 역할·조상 클래스·surface·프레임을 사용하는 조건이다. 조건 확인을 위한 AX 추가 조회를 줄이는 방향이다.

| 관측 조건 | 조회 후보 | 이번 증거 |
| --- | --- | --- |
| AXPopUpButton이며 조상에 notion-table-view-header-row가 있음 | 줄 마커 범위의 시작 앵커와 AXStaticText 부모 | 51건 모두 확보 |
| tabbar의 제목 컨트롤 안에 다른 컨트롤 프레임이 있음 | 기존 인접 컨트롤의 마커를 앵커로 사용 | 상단 탭 제목 확보 |
| sidebar의 AXRadioButton이며 마커 범위가 빔 | 내부 자손 조회 후 컨트롤과 교차하는 글자 프레임 확인 | Home 확보, Chat·Meetings는 프레임 밖 |
| AXButton이며 조상에 notion-code-block이 있음 | 내부 자손의 글자 요소 전체 조회 | 관측된 3건 모두 SVG, 여러 레이블 확보 |
| 그 외 | 이전 글자로 나갔다 돌아온 뒤 글자 부모와 소유 관계 확인 | 본문 버튼·DB 셀·보기 탭 등 |

헤더 51건에서 줄 범위 경로와 이전·다음 글자 경로를 같은 요소로 비교했다. 노드별 중앙값들의 중앙값은 각각 239μs와 340μs였다. 이 비교는 범위 원문·좌표 검증 비용을 포함한다. 헤더의 구조적 조건은 이 자료에서 확인한 조회 수 절감 후보다.

### 조회 비용과 적용 판단

간소화한 노드 확보 경로는 DB·미리보기·사이드바·SVG의 5개 시나리오에서 비교했다. 노드 원문·프레임·소유 관계 확보를 측정한 수치다.

| 경로 | 시나리오별 중앙값 합의 범위 | 최대 비용 시나리오에서 기본 수집 시간 대비 |
| --- | ---: | ---: |
| 일반 마커와 부모 관계 | 1.694–23.745ms | 7.30% |
| 내부 자손 진단 조회 | 3.281–20.594ms | 6.33% |

이 값은 반복 조회한 노드별 중앙값의 합이다. 기본 AX 수집 이후의 측정이고, 실제 제품 파이프라인 전체의 증가율은 별도 실측 대상이다. 공통 방법의 일괄 채택 판정은 보류한다. 사용자가 요구한 성능 기준을 만족한다고 단정하기에는 최대 추가 비용이 크다.

채택 검토 후보는 확인된 일반 마커 경로와, Home·SVG에 필요한 내부 조회 경로다. 내부 조회의 Chromium 직렬화 의존성과 노드별 비용을 함께 판단해야 한다. 현재 변경 범위는 연구용 조사 옵션, 보고서 집계, 재생기의 복구 동작이다.

### 실행·검증 한계

43개 모두 재생기의 줌 검증은 unsupported 상태다. 기존 실행 규칙에 따라 줌 미지원만 허용하고, 실제 캡처의 대상·창 프레임 일치, 수집 한도와 조사 범위를 검증했다. 메뉴가 열린 상태에서 배경 본문이 AX에 노출되지 않는 기존 한계도 개별 보고서에 남긴다.

캡처에서 글자가 보이지 않는 hover UI에도 글자 요소가 반환되는 기존 문제가 관측된다. 발견 경로와 AX 프레임을 보고서에 기록하며, 실제 표시 여부는 별도 검토 항목으로 남긴다.

일부 실행에서 창 상태 변화나 재생 실패가 발생했다. 통합 보고서는 시나리오별 최신 성공 자료를 사용하며, 지정한 배치의 실패 이력을 보존한다. 마지막 영향 범위 실행은 navigation-sidebar-peek, media-i04-diagram, media-i05-diagram의 3/3 수집·보고서 생성에 성공했다. 기존 Swift 테스트 27개도 통과했다.

재생기에서는 AXPopUpButton·AXRadioButton 앵커, 타임라인의 unclipped 범위 좌표와 입력 위치, 텍스트 관측값이 없는 DB의 경계 검증을 보완했다. Find가 표시한 검색어로 가상화된 블록을 드러내지 못한 실측 실패는 해당 문서를 직접 스크롤해 복구하도록 수정하고 세 시나리오를 다시 실행했다.

## 2026-11-11 실제 추출 경로 반영

사용자 요청에 따라 연구 전용이던 글자 요소 복구를 기본 `collect` 선택 단계에 연결했다. `ControlTextResolver`는 기존 AXVisibleOnly 필터 이후 실행하며 실제 AXStaticText 원문·프레임을 선택한다. 제목 일치 대신 실제 부모 관계를 확인한다. DB 헤더는 줄 시작, 문서 탭은 이미 관측한 내부 컨트롤의 마커, 일반 컨트롤은 문자 왕복 경로를 사용한다. Home 및 코드 블록의 SVG 버튼에는 형식 검증을 통과한 Chromium 내부 자손 경로를 적용한다. 부분 탐색은 전체 성공으로 취급하지 않는다.

복구된 요소는 원래 컨트롤 제목과 별개의 번역 단위다. `controlTextOwner`는 선택 영역·가림 처리·코드 블록 번역 정책을 계승하기 위한 출처이며, 실제 AXParent를 꾸며 넣지 않는다. 원래 제목과 복구 여부·조회 수는 원시 AX에 남긴다. 글자 범위가 비어 있고 대체 경로에서도 글자 요소가 없는 아이콘 컨트롤은 `empty_native_text_range`로 제외한다. 실제 글자 요소의 1pt 이하 또는 원래 컨트롤 밖 프레임도 근거를 남겨 제외한다.

복구 글자 요소는 기존 markers-local 라인 추출기로 전달한다. 상단 문서 제목의 복구 StaticText에서는 마커 줄 조회가 빈 범위이며 AXRangeForLine도 길이 0이었다. 효과 없는 추가 fallback은 넣지 않고 실패 상태와 글자 노드 박스를 보존한다. 라인 좌표는 자르지 않는다. Chromium 내부 경로의 버전 의존성과 hover UI의 기존 불확실성은 유지한다.

일반 일괄 실행도 재생 전에 AXManualAccessibility 준비 단계를 실행한다. 연구 옵션 없이 `python3 notion-fixtures/tools/run_ax_prototype.py` 한 번으로 현재 지정된 43개 재생·수집·번역·표준 보고서를 생성한다. Rearview 앱의 번역/추출 제품 코드는 이 반영에서 변경하지 않는다.

### 반영 후 실제 실행 결과

`run_ax_prototype.py --reuse-replay-app`으로 지정 43개를 순차 실행했다. 최초 41개 성공, `database-row-clipped-bottom`과 `database-timeline-right`는 스크롤 위치 검증 시간 초과로 AX 수집 전에 중단됐다. 이 두 시나리오만 다시 일괄 실행해 2개 모두 성공했다. 최초 실패 로그와 재시도 결과를 보존했다.

- 최종 표준 목록: `evaluations/batch-20261111T043323.667646Z/index.html`
- 최초 실행: `evaluations/batch-20261111T041805.285992Z/summary.json`
- 최종 집계 및 원시 출처: 최종 폴더의 `summary.json`, `control-text-selection-audit.json`
- 최종 43개 모두 대상·창 프레임 일치, 수집 한도 미초과, 원문과 UTF-16 라인 범위 대응 검사 통과.
- 최종 선택 1,833개, 라인 박스 1,722개. 복구 글자 요소 선택 762개 중 675개에서 라인 박스 732개를 얻었다. 나머지 87개는 문서·보기 제목의 빈 마커 줄 범위이며, 글자 요소 박스만 유지한다. AXTitle 대체 후보가 최종 선택에 남은 사례는 없다.
- 복구 단계의 capture별 추가 실측 시간은 평균 7.77ms, 범위 1.86–26.44ms였다. 비교 실험의 성능 우위나 전체 앱 지연 보장은 아니다.
- Swift AX 테스트 16개와 번역 단위/코드 보호 회귀 테스트 2개 통과. 표준 HTML에서 Home·SVG·DB 제목 원문 팝업, AX 정보 기본 접힘, 이미지 로드와 라인보기 확인.

최종 목록도 기존 `write_batch_index` 양식을 재사용한다. 전체 시나리오를 재실행하지 않고 재시도 성공 자료를 함께 참조하며 `previousAttempts`와 `sourceBatches`로 실패 이력을 남긴다. 기존 줌 검증 미지원, hover UI 가시성 불확실성, Home·SVG의 Chromium 내부 형식 의존성은 해결 완료로 간주하지 않는다.

## 2026-11-21 Notion 7.44 문서 탭 구조 대응

진단 `Rearview-Diagnostics-2026-11-21T01-36-39Z`의 최상단 문서 제목은 `AXRadioButton`의 AXTitle에 있지만 빈 native 범위로 제외됐다. 현재 Notion에서 직접 조회한 구조는 별도 `Tab Bar` WebArea가 아니라 문서 WebArea 안의 `notion-desktop-drag-area → … → AXTabGroup → AXRadioButton`이다. 탭 내부의 닫기 컨트롤도 관측되지 않아 이전 인접 컨트롤 경로를 적용할 수 없었다.

기본 수집에서 이미 읽은 역할·조상 클래스만으로 문서 탭을 판별한다. AXTitle 후보가 AXRadioButton이고 AXTabGroup 및 notion-desktop-drag-area 조상을 가지며 native 범위가 빈 경우에만 기존 내부 자손 탐색을 사용한다. 제목 문자열·좌표·컨트롤 클래스 추가 조회를 사용하지 않는다. 다른 빈 범위 컨트롤 및 범위가 비지 않은 문서 탭의 조회 경로는 유지한다. 별도 호출 수·깊이 예산 없이 기존 내부 형식 검증과 탐색 한도를 재사용한다. 진단의 chromiumInternalPath는 실제 내부 경로 시도 여부를 기록한다. 공통 수집기와 연구용 수집기에 동일하게 반영했으며 번역 구현·정책은 변경하지 않았다.

수정 전 직접 조사에서 문자 왕복은 제목을 복구하지 못했고, 다른 영역의 동일 제목도 반환됐다. 내부 자손 경로는 실제 제목 StaticText와 탭 소유 관계를 확보했다. 기존 43개 성공 자료(batch-20261111T232325.326327Z)의 AXRadioButton 37개는 모두 AXTabGroup 조상이 있었으나 desktop-drag-area 조상이 없어 새 경로 조건에 해당하지 않았다. 이는 저장 자료 대조이며 현재 전체 시나리오 재실행이나 미래 구조에 대한 보장이 아니다.

검증:

- `swift test --filter 'NotionAXCoreTests|NotionAXEvaluationTests'`: 84개, 2개 skipped, 실패 0개.
- `REARVIEW_SIGNING_IDENTITY='Rearview Development' python3 notion-fixtures/tools/run_ax_prototype.py --collector rearview media-i06 navigation-sidebar-peek rich-tab-checks`: 앱 빌드·서명, ensure, 재생, AX 수집, 제품 번역·렌더링 및 고정 HTML 생성 3/3 성공. [표준 실행 보고서](evaluations/batch-20261121T024628.995162Z/index.html).
- 첫 실행은 서명 환경변수 누락으로 재생 전에 중단됐다. 실패 기록은 `evaluations/batch-20261121T024609.701464Z/summary.json`에 보존하고, 키체인의 기존 인증서를 지정해 재실행했다.
- 위 기본 시나리오의 본문 캡처 영역은 최상단 탭을 포함하지 않는다. 따라서 rich-tab-checks 재생 결과를 보존한 별도 조사 run(`20261121T024827Z-8e1082e23c5a-document-tab-full-window`)에서 captureRegion만 전체 창으로 지정하고 제품 수집·번역·렌더링을 2회 수행했다. 원래 replay 결과를 덮어쓰지 않았으며 파생 result.json의 investigation에 원본 run과 선택 영역 변경을 명시했다. [전체 창 추가 보고서](evaluations/20261121T024827Z-8e1082e23c5a-document-tab-full-window/A6F43C48-9584-41A4-A350-4D6624447696/index.html).
- 추가 보고서의 탭 소유 노드 28은 내부 탐색 9회로 글자 노드 405를 복구했다. 일본어 제목의 한국어 번역 성공과 render-translated.png의 최상단 탭 표시를 확인했다. 다른 빈 범위 아이콘 컨트롤은 내부 경로 없이 기존 1회 조회로 제외됐다. 본문 탭은 새 내부 경로 대상이 아니다.

한계: Chromium 내부 진단 문자열·56바이트 마커 형식 의존성은 유지된다. 여러 문서 탭·다른 Notion 버전의 전수 검증은 하지 않았다. 전체 문자열의 native 라인 bounds는 말줄임 폭을 넘을 수 있으며 원본 라인 좌표와 기존 노드/렌더링 clip을 그대로 유지한다. 전체 보고서의 문단별 시각 품질 검증 완료를 뜻하지 않는다.
