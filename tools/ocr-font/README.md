# OCR 글자 크기 보정

## 제품 동작

현재 `OCRFontCorrection.defaultPercent`의 기본값은 Vision **100%**, Yomi **136%**다. 아래 2026-12-06 결과는 당시 비교한 Vision 95%를 기준으로 한다. 번역 글자 크기는 50–150%, 1% 단위로 변경한다. 100%는 기존 렌더링이다.

원본 OCR 박스는 변경하지 않는다. 기준 폰트에 사용할 높이만 비율을 곱하고, 기존 0.98 계수·가로 압축·맞춤 축소·말줄임을 적용한다. 확대 시 렌더링 영역은 원본 중심을 유지하며 확장하지만 이웃 줄과 화면 경계까지의 여백으로 제한한다. 마스킹은 원본 영역도 계속 포함한다. 공간이 부족하면 설정한 비율보다 작은 최종 폰트가 나올 수 있다.

실제 요청의 제공자를 프레임에 보존해 부분·스크롤 갱신과 엔진 전환 중에도 결과의 엔진에 맞는 비율을 쓴다. 일반 OCR의 진단 저장·재생에도 제공자를 보존한다. AX 이미지 OCR 레이어도 자신의 제공자를 보존한다. AX native 문단·라인의 크기 산정은 바꾸지 않았다. 설정 변경은 기존 프레임의 렌더링만 예약하며 캡처·OCR·번역을 재실행하지 않는다. 레이아웃 및 합성 캐시에는 비율을 반영한다.

단독 엔진의 저장 키는 `ocr.vision.fontCorrectionPercent`, `ocr.yomi.fontCorrectionPercent`다. 하이브리드는 `OCRProfile`에서 `hybrid.` 접두사가 붙은 별도 키를 사용한다. 저장값이 없거나 형식이 잘못되면 기본값을 적용하고 범위 밖 숫자는 50–150으로 제한한다. 과거 이미지 OCR 보고서에 제공자 필드가 없으면 Vision으로 복원한다.

## 고정 높이와 비례 보정 재검증 — 2026-12-13

원래 크기의 175줄에서는 Yomi 글자 높이에 5pt를 더하면 AX 최종 폰트 대비 평균 절대 상대 오차가 136%의 7.02%에서 5.34%로 줄었다. 그러나 캡처를 75–200%로 재표본화해 다시 인식한 448줄에서는 136%의 오차가 6.49%, +5pt가 9.45%였다. 글자 크기 설정과 기본값은 유지했다. AX 위치 보정은 별도로 글줄 중심을 비교한다. [배율별 측정과 한계](../refresh-trace/YOMI_CENTER_VALIDATION.md#ocr-번역-글자-크기)를 참고한다.

## 측정과 기본값 근거 — 2026-12-06

실제 앱 수집 경로로 `rich-r04`, `layout-wrap-1024-pinned`, `rich-r06`, `reading-d01`을 재생·캡처·AX 수집·번역하고 기존 고정 HTML 보고서를 생성했다. 창은 1024×700pt이고 선택 영역의 실제 캡처는 2배 픽셀이다. 문서 밀도나 창을 인위적으로 확대하지 않았다.

원문(공백 차이만 허용)과 위치가 유일하게 대응하고 잘리지 않은 줄만 사용했다. 수식·분할/병합 불일치·코드 블록은 비율 산정에서 제외했다. AX 높이와 폰트는 제품의 `AXFontHeight.select` 및 `render-layout.json`의 실제 렌더링 진단으로 확인했다. OCR에는 제품 `OCRService`, realtime 기본 프로필 및 요청 컨텍스트를 사용했다. 비교 렌더링의 한국어 번역은 제품 `TranslationBroker`의 일→한·비대상 언어 보호 끔 경로로 한 번 얻고 양쪽 엔진과 보정 전후에 재사용했다. 비대상 원문은 번역 대상으로 늘리지 않았다.

- 보정 표본: `layout-wrap-1024-pinned`, `reading-d01`. Vision 28줄, Yomi 26줄.
- 별도 확인 표본: `rich-r06`. Vision 8줄, Yomi 6줄.
- 서식 진단/회귀 확인: `rich-r04`. Vision 6줄, Yomi 3줄. Yomi 대응 줄이 부족해 기본값 산정에서는 제외하고 일반 문서 `reading-d01` 하나만 추가했다.
- 전체 대응: Vision 42줄 + Yomi 35줄 = 77줄. 매칭 실패 줄은 조용히 성공으로 간주하지 않으며 보고서의 대응 수와 전체 인식 수를 구분한다.

화면별 `AX 기준 높이 / OCR 높이` 중앙값을 구하고 화면 사이의 중앙값을 1%로 반올림하면 Vision 88%, Yomi 136%였다. 하지만 Vision 88%는 이미 AX에 가까운 서식 진단 화면의 최종 폰트를 지나치게 줄였다. 같은 인식·번역·장애물 박스를 캐시에 보존한 뒤 100%, 90%, 95%만 추가 렌더링했다. 추가 캡처·OCR·번역은 하지 않았다. 두 보정 화면에서 오차를 줄이면서 서식 진단 화면의 중앙 절대 오차 증가를 5%p 이내로 유지하는 **95%**를 선택했다. `rich-r06`은 후보 선택에 사용하지 않았다.

아래는 실제 최종 폰트와 AX 폰트 사이의 **중앙 절대 상대 오차**다. 원본 박스 높이의 오차가 아니다.

| 화면 | Vision 100% → 95% | Yomi 100% → 136% |
|---|---:|---:|
| rich-r04 (서식 진단) | 10.00% → 14.50% | 25.00% → 2.00% |
| layout-wrap-1024-pinned (보정) | 13.16% → 10.00% | 26.32% → 0.21% |
| reading-d01 (보정) | 34.21% → 27.50% | 26.32% → 4.80% |
| rich-r06 (별도 확인) | 3.75% → 7.38% | 27.50% → 3.40% |

Yomi는 전체 35줄의 중앙 절대 오차가 26.32% → 2.00%로 줄었다. Vision은 전체 42줄의 중앙 절대 오차가 10.26% → 10.00%, 평균 절대 오차가 14.54% → 13.95%로 개선 폭이 작다. **Vision의 문서별 편차는 고정 배율 하나로 없앨 수 없다.** 특히 원래 작은 글씨·제목은 더 작아질 수 있고 긴 문단에서는 여전히 큰 경우가 있다. 기본값을 보수적으로 적용하고 설정에서 사용자가 조절하게 한다. 모든 문서에서 AX와 동일해졌다고 해석하지 않는다.

대응 77줄의 실제 렌더링에서 새 말줄임 0건, 기존에는 없었던 이웃 OCR 원본 박스 침범 0건을 확인했다. 좌우 압축 때문에 체감 크기는 포인트 크기와 다를 수 있다. 실제 AX 전체 렌더링은 문단 번역이므로 비교용 줄별 번역과 문구·줄바꿈이 달라질 수 있다.

## 재현

```sh
swift build
scripts/build_yomi.sh .build/debug
```

기존 실행기로 필요한 시나리오만 명시한다. 서명 ID는 로컬 키체인의 개발 인증서를 사용한다.

```sh
REARVIEW_SIGNING_IDENTITY='Rearview Development' python3 notion-fixtures/tools/run_ax_prototype.py --collector rearview --ax-coordinate-correction none rich-r04 layout-wrap-1024-pinned rich-r06
REARVIEW_SIGNING_IDENTITY='Rearview Development' python3 notion-fixtures/tools/run_ax_prototype.py --collector rearview --ax-coordinate-correction none reading-d01
```

입력 JSON은 아래 형태의 배열이다. `folder`는 각 실행의 `rawAx.json`, `native-paragraphs.json`, `metadata.json`, `render-source.png`, `render-layout.json`이 있는 폴더다. 두 보정 화면에 엔진별 최소 5개의 대응 줄이 필요하다. 원본이 없는 `screen.png` 전용 과거 보고서도 조사할 수 있으나 실제 앱 캡처·진단이 있는 보고서를 기본으로 한다.

```json
[
  {"scenario":"layout-wrap-1024-pinned","role":"calibration","folder":"/absolute/report/folder"},
  {"scenario":"reading-d01","role":"calibration","folder":"/absolute/report/folder"},
  {"scenario":"rich-r06","role":"holdout","folder":"/absolute/report/folder"},
  {"scenario":"rich-r04","role":"diagnostic","folder":"/absolute/report/folder"}
]
```

```sh
.build/debug/Rearview --calibrate-ocr-fonts .local/ocr-font/inputs.json .local/ocr-font/results
.build/debug/Rearview --calibrate-ocr-fonts .local/ocr-font/inputs.json .local/ocr-font/results --rerender --vision-percent 95
python3 tools/ocr-font/report.py .local/ocr-font/results .local/ocr-font/inputs.json
```

첫 명령은 제품 기능이 아닌 debug 측정 도구이며 높이 기반 후보를 먼저 산정한다. `--rerender`는 저장한 OCR 박스·번역문·원본 픽셀을 재사용한다. `--vision-percent`는 사용자 설정을 바꾸지 않고 렌더링 후보만 선택한다. 측정 원본과 캡처는 로컬에만 보존한다.

## 검증 기록

- 최종 release 빌드 통과.
- 설정 저장·기본값·범위·초기화, 실제 설정 컨트롤과 정지 화면의 즉시 재렌더링, 원본/엔진 정보 보존, 레이아웃 캐시, AX native 분리, 화면 경계·이웃 줄 충돌, 이미지 OCR 보고서 호환, 두 엔진의 부분·스크롤 갱신과 진단 재생을 포함한 대상 테스트 30개가 통과했다.
- 세 문서 실행: `notion-fixtures/evaluations/batch-20261206T080313.937124Z/index.html` (3/3 성공).
- 일반 문서 추가: `notion-fixtures/evaluations/batch-20261206T080554.264029Z/index.html` (1/1 성공).
- 비교 결과: `.local/ocr-font/cache/index.html`, 원시 수치 `pairs.json`, `summary.json`, `geometry-check.json`. 실제 인식 결과·실패 및 번역 결과를 로컬에 보존한다.
- 보고서 번역 CLI가 삭제된 소스의 잔여 `.o`를 가져오던 문제도 수정했다. glob 대신 현재 제품의 `Objects.LinkFileList`를 사용하며 현재 객체 114개로 독립 CLI 링크가 통과했다.

캡처·비교 PNG·원시 측정 JSON·생성 HTML은 커밋 대상이 아니다. 제품 코드, 재현 도구 및 이 요약만 유지한다.
