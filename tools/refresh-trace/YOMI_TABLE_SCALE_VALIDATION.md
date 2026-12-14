# 표·셀 보정 대상과 캡처 배율 수정 검증

2026-12-07.

## 변경

- 일반 본문과 같은 외부 세로 스크롤 영역에 속한 표·셀·DB 문단도 Yomi 대응·개별 좌표 보정 대상에 포함한다. 고정 UI·팝업·독립된 내부 세로 스크롤 영역에 대한 기존 경계는 유지한다.
- 이미지 너비/선택 너비로 추정한 배율 대신, 프레임이 보유한 캡처 엔진의 배율을 전달한다. 캡처 영역 양 끝을 픽셀 경계에 반올림할 때 생길 수 있는 가로·세로 각각 1px 이내 차이만 허용한다. 실제 크기 불일치와 잘못된 배율은 계속 거부한다.
- 보정 전 박스를 생성·표시하는 코드는 변경하지 않았다. 번역·수식 정책과 원본 수집 데이터도 변경하지 않았다.

## 자동 검증

`swift test --filter 'AXYomi|SessionCoordinatorIntegrationTests'`: 96건 중 명시적 로컬 입력이 필요한 기존/신규 재생 2건 skip, 나머지 94건 통과. 로그 `/tmp/yomi-table-scale-tests2.log`.

1×에서 선택 너비 653.965988pt / 이미지 너비 653px인 실제 문제 치수, 2× 반올림, 크기 확대 반올림, 실제 가로·세로 불일치·비유한 값·잘못된 배율을 검사했다. 표·셀·DB 자손 포함, 고정 영역 제외, 내부 세로 스크롤 영역 분리를 검사했다. 기존 개별 좌표·수식·코드·렌더링 회귀 검사도 통과했다.

## 사용자 캡처 재생

옵트인 `AXYomiCaptureReplayTests`로 실제 저장 이미지를 Yomi로 다시 인식하고 동일 제품 보정 코드를 실행했다. 원본 저널·이미지는 수정하지 않았다. 실제 AX 조회·번역 모델 호출·창 노출은 없다.

- 원래 보정 시도 46건 중 배율 정보가 저장된 45건 모두 OCR 준비 성공. `scale_mismatch` 0건.
- 43건은 `matched_individual`, 2건은 기존 본문 범위 조건에 따른 `body_unavailable`.
- 정지 캡처 `capture-54` 1건은 이전 기록에 캡처 배율이 없어서 재생 검증에서 제외했다. 배율을 추정해 성공으로 처리하지 않았다.
- 문제의 `capture-24`: 표 문단 17개 대상, 표 글줄 9개 직접 대응, 표 라인 21개 좌표 변경. 전체 대응 22개, 개별 geometry 판정 234개.
- 같은 번역 결과와 제품 렌더러로 보정 전후 합성 이미지를 생성·직접 확인했다. 표 오른쪽 열의 잘못된 행 배치와 원문 중첩이 개선됐다. 모든 글줄의 대응·번역 품질까지 보증한 것은 아니다.

자료: `.local/yomi-table-scale/replay-final/summary.json`, `capture-24-before.png`, `capture-24-after.png`. 로그 `/tmp/yomi-table-scale-replay-final.log`.

첫 재생 시도는 기존 정지 캡처에 배율이 없는 경우를 발견하고 중단했다. 이후 누락을 명시해 제외하는 방식으로 재실행했다. 원본 배율 누락을 제품 보정 실패로 세지 않는다.

## 실제 앱 검증

기존 일괄 실행기로 다음 두 시나리오만 실행했다. 빌드·서명 → ensure/재생 → 실제 캡처·AX·Yomi·번역·네이티브 표시 → 고정 HTML 보고서 생성까지 완료했다.

```sh
python3 notion-fixtures/tools/run_ax_prototype.py layout-table-middle rich-r04 --collector rearview --refresh-trace --ax-coordinate-correction yomi --ax-measure-live-draw --reuse-replay-app
```

배치: `notion-fixtures/evaluations/batch-20261207T083736.389005Z/summary.json` — 2/2 성공.

- `layout-table-middle`: `20261207T083936Z-5327d48395aa/CC35624D-91F1-4B02-83D8-03D9597DCCA6/index.html`. Yomi 직접 대응 21개, geometry 판정 244개, 두 수집 모두 `matched_individual`.
- `rich-r04`: `20261207T083953Z-c524f76f0e0d/E99ED52D-12C2-42C8-AA30-8649F44A99D1/index.html`. 직접 대응 10개, geometry 판정 111개, 두 수집 모두 `matched_individual`.
- 두 추적 기록 모두 저장 누락 0건. 개발 앱 strict codesign·self-test 통과.

새 캡처 실행에 수정이 적용된다. 과거 기록의 실제 실행 판정은 그대로 보존하며, 재생 결과는 별도 폴더에서 확인한다. 전체 시나리오로 확대하지 않았다.
