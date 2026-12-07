# AX 보정용 Yomi 인식 재사용 검증

2026-12-07. 동일 이미지, AX 스크롤 계획, AX 변경 영역의 세 가지 재사용을 구현했다. 새로운 소수 글줄 인식·공통 보정 후보는 포함하지 않는다.

## 동작과 경계

- AX의 기존 비교에서 만든 기준 프레임·변경 영역·검증된 스크롤 계획을 전달한다. 보정용 재판정은 하지 않는다. AX 변경 영역 갱신을 끄면 부분 계획이 없고, AX 스크롤 재사용을 끄면 스크롤 계획이 없다. 일반 OCR 모드 설정으로 이 경로를 켜지 않는다.
- 동일 이미지 재사용은 원본 해상도의 RGBA 픽셀을 정확히 비교한다. 축소 감지의 변화 없음만으로 재사용하지 않는다. 설정과 무관하며 일반·수동 갱신에서 사용 가능하다.
- 최신 인식 한 벌만 캐시한다. 세션·revision·캡처 흐름·선택 영역·크기·배율·모델 범위를 검사한다. 대상 변경은 기존 content invalidation을 통해 캐시를 비운다. 세션 종료·재선택·설정 변경도 초기화한다. 취소·실패·늦은 작업은 새 결과를 커밋하지 않는다.
- 캐시에는 원문과 원본 Yomi 줄·단어·문자 박스를 저장한다. 새 AX 관측값과의 대응·보정은 다시 수행한다. 기존 문단·수식·번역 정책을 변경하지 않는다.
- 부분 계획·비용·경계 검사는 기존 OCR 도구를 재사용한다. 원본 인식 데이터를 번역용 언어·신뢰도 필터로 줄이지 않는다. 이동량·잘라낸 위치를 모든 하위 박스에도 반영한다.
- 재사용할 글줄의 원본 픽셀도 검사한다. 다르면 그 영역을 재인식한다. 기준 불일치, 비용 초과, 잘린 인식, 기존 글자가 있었는데 빈 결과가 나온 경우에는 전체 인식으로 복귀한다. 정수 논리 좌표로 표현할 수 없는 이동·분수 배율의 부분 처리는 전체 인식한다.
- 안정 갱신에서는 기존 수정대로 Yomi·좌표 보정 자체를 실행하지 않는다. 안정 수집이 AX 비교 기준을 바꾸었으나 Yomi 기준은 이전이라면, 다음 부분 재사용은 기준 불일치로 전체 복귀한다. 정확히 같은 이미지는 별도 비교로 재사용 가능하다.

## 자동 검사

`swift test --filter 'AXYomi|SessionCoordinatorIntegrationTests|OCRScroll|SettingsAndShortcutTests|RefreshTraceTests'`에 저장 캡처 재생 환경변수를 추가하여 실행했다.

- XCTest 136건: 133건 통과, 명시적 별도 입력이 필요한 기존 재생 3건 skip, 실패 0.
- SettingsAndShortcutTests 13건 통과. 총 Swift 146건 통과 / 3건 skip.
- 보고서 모델 Node 29건, 조회·복사 Node 15건 통과.
- 새 인식 재사용 테스트는 동일/다른 픽셀·범위, 커밋, 부분 인식, 원본 문자 박스, 1×/2× 양방향 스크롤, HiDPI 부분 인식, 잘린/빈 결과 전체 복귀, 기준 불일치, 실패·취소·늦은 커밋을 다룬다.
- 안정 간격 기본값이 200ms로 바뀌어 기존 동작 중 재이동 테스트의 200ms 대기와 경계가 겹쳤다. 해당 테스트에 의도한 300ms 안정 간격을 명시하고 단독·전체 재실행에서 통과했다. 제품 대기 로직을 테스트에 맞춰 바꾸지 않았다.

로그: `/tmp/yomi-reuse-verified.log`, `/tmp/yomi-reuse-coordinate-compare.log`, `/tmp/yomi-reuse-report-tests.log`, `/tmp/yomi-reuse-inspector-tests.log`.

## 실제 저장 캡처 재생

원본: RefreshTraces/0C731A81-D80D-4D97-B13A-D82BE707A908. 원본 보고서·이미지는 변경하지 않았다. 실제 패키지의 Yomi 라이브러리로 실행하며 창·실시간 AX·사용자 입력을 사용하지 않는다.

```sh
REARVIEW_YOMI_REUSE_TRACE=/absolute/path/to/trace \
REARVIEW_YOMI_REUSE_OUTPUT=/absolute/path/to/output \
swift test --filter AXYomiReuseReplayTests
```

산출물: `.local/yomi-reuse-replay-final/summary.json`, 프레임별 `*-optimized.json`, `*-full.json`.

| 사례 | 경로 | 신규 호출 | 재사용 글줄 | 준비 시간 | 전체 인식 대조 |
|---|---|---:|---:|---:|---:|
| 16 → 19, 위로 2px | scroll | 1, 하단 686×6px | 34 | 5.05ms | 43.54ms |
| 19 → 23, 같은 이미지 | identical | 0 | 34 | 4.55ms | 44.93ms |
| 23의 작은 본문 삭제 | partial | 1, 239×75px | 32 | 2.89ms | 47.55ms |

시간은 한 번의 로컬 실행 관측값으로, 보편적인 절감률·통계적 벤치마크가 아니다. 이미지 변환·재사용 검증을 포함하고 AX 수집·번역 시간은 포함하지 않는다.

새 전체 OCR과 캐시된 OCR의 문자는 완전히 같지 않았다. 한 보존 글줄에서 검출 그룹/인식 차이가 있었고, 원시 결과와 `textEqual=false`를 그대로 남겼다. 해당 결과가 과거의 다른 글자를 잘못 재사용한 것이 아닌지 현재·기준 글줄 픽셀의 일치를 검사했다. 삭제 영역에서 새로 읽은 결과는 이 차이에 포함되지 않았다. capture-19의 실제 AX 스냅샷에 두 결과를 각각 대응한 최종 글줄 Y 좌표 차이는 0이었고, 대응 수는 재사용 19 / 새 전체 인식 18이었다. 이 검증이 모든 문서의 OCR·보정 품질을 보증하지는 않는다.

## 실제 앱과 고정 보고서

```sh
python3 notion-fixtures/tools/run_ax_prototype.py rich-r04 layout-table-middle \
  --collector rearview --refresh-trace --ax-coordinate-correction yomi \
  --ax-measure-live-draw --reuse-replay-app
```

최초 시도는 빌드 중 소스가 바뀌어 패키징 단계에서 중단됐다. 실패 로그는 `batch-20261207T133804.993929Z`에 보존했다. 소스 변경 후 재실행한 `batch-20261207T134311.667708Z/summary.json`은 2/2 성공했다. 빌드·서명 → ensure/재생 → 실제 AX·Yomi·번역·네이티브 표시 → 기존 고정 HTML을 완료했다.

- [rich-r04, 선택 48개](../../notion-fixtures/evaluations/20261207T134431Z-541110291eb5/F2CD0E54-23A9-4148-ABEC-6808B72F2086/index.html)
- [layout-table-middle, 선택 50개](../../notion-fixtures/evaluations/20261207T134445Z-ff9d2255d6b8/8C7394A2-997E-4CB5-9A74-EC70A1F67041/index.html)

그 후 기준 프레임 진단 필드까지 반영한 최종 `scripts/package_app.sh dev`도 성공했다. `codesign --verify --strict`와 `Rearview --self-test` 통과. 로그 `/tmp/yomi-reuse-package-final.log`, `/tmp/yomi-reuse-self-test.log`. 실시간의 모든 입력 순서·앱을 검증한 것은 아니며, 재사용 경로의 직접 비교는 위 저장 캡처 재생으로 수행했다.
