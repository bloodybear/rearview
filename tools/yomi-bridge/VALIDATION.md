# Vision / Yomi 통합 검증

2026-12-03. 원본 CJK + Go 4-worker를 정식 OCR 선택 경로에 연결했다.
기본값은 Vision이며 자동 엔진 분기·자동 Vision fallback은 없다.
개발·배포 구성 앱 모두 빌드와 서명 검증을 통과했다. 공개 배포·공증은 하지 않았다.

## 동작과 회귀

- 설정: 기본/알 수 없는 값의 Vision 처리, 저장·복원·초기화 등록, UI 선택 콜백과 Vision 설정 보존, 전용 컨트롤 활성/비활성을 검증했다. [설정 화면](../../.local/yomi/integration/settings-yomi.png).
- 전환: 진행 중 이전 결과 폐기, 캡처 배율 전달, 일시정지 중 변경 후 새 캡처 없이 재개하는 경우를 테스트했다. 마지막 캡처 픽셀은 보존하고 OCR 결과·AX 이미지 캐시는 초기화한다.
- Vision: 기존 266개 end-to-end crop에서 문자열·라인 박스·confidence가 기존 결과와 일치했다. Yomi 라이브러리가 없는 별도 실행 위치에서도 통과했다. 실제 Vision 인식/공통 후처리 소스는 변경 전과 바이트 단위로 동일하다.
- Yomi: 기존 Go 4-worker의 266개 결과와 원시 line/word/character 박스·텍스트·confidence가 모두 일치했다. 앱 결과의 문자 대응, ROI 원점 이동·좌표 복원, 1×/2× 입력, 실행 중 취소와 이후 정상 호출을 확인했다. 최종 패키지에서 다시 검증했다.
- 테스트: XCTest 84개 중 83개 통과·명시적 saved-frame benchmark 1개 기본 생략, Swift Testing 41개 통과, Go race 테스트 2개 통과. 생략된 benchmark는 아래 실데이터 검증에서 별도로 실행했다.

## 실제 캡처와 AX

실제 5120×2880 ScreenCaptureKit 캡처에서 Yomi로 64개 라인을 인식하고 시스템 번역·실제 미러/오버레이 표시를 각각 확인했다. 제공자 yomi, 원본 모델 버전, workers=4, captureScale=2, completed(failures: 0), display.drawn을 진단 데이터에서 확인했다.

- [미러 이미지](../../.local/yomi/integration/live-final-mirror-composite.png), [오버레이 이미지](../../.local/yomi/integration/live-final-overlay-composite.png).
- 5K 진단 payload가 기존 128 MiB 한도를 넘으면 원문/합성 이미지가 제거된다. 최초 검증 명령의 이미지 누락 실패 ZIP을 보존했다. 제품 보관 한도를 늘리지 않고 개발용 검증 명령에서 실제 표시 뷰의 합성 이미지를 companion PNG로 직접 저장하도록 보완했다. ZIP의 payload 누락 정보도 유지했다.

`run_ax_prototype.py --collector rearview`로 다음 5개를 Vision 기본과 Yomi 선택 상태에서 각각 빌드→ensure→재생→수집→번역→고정 HTML 보고서 생성까지 실행했다.
`media-i06`, `media-i04-diagram`, `media-i04-source`, `media-i05-diagram`, `media-i05-source`.
각 실행 성공 5 / 실패 0 / 미실행 0. 초기 소스 수정 중 빌드 실패 batch도 보존했다.

- [Vision 기본 보고서](../../notion-fixtures/evaluations/batch-20261203T064541.891707Z/index.html)
- [Yomi 선택 보고서](../../notion-fixtures/evaluations/batch-20261203T064801.527054Z/index.html)

현재 Notion 재생에서는 모든 이미지 영역이 `image_geometry_unavailable`이어서 이 두 보고서에서 이미지 OCR 호출은 발생하지 않았다. 실행 성공을 이미지 인식 품질 검증 완료로 해석하지 않는다. 선택 문단 수의 실행 간 차이도 엔진별 추출 동등성의 증거가 아니다.

별도로 과거 실제 AX 수집 결과 `20261116T081712Z-b0a9a3c9b58d/0669CC0F-C181-44F2-A769-FC4813A679A5`의 선택 이미지 2개를 사용해 실제 Yomi→시스템 번역→제품 렌더링을 4회 실행했다. 매회 이미지 2개 모두 완료, 인식 라인 12+9, 오류 0. [렌더링](../../.local/yomi/integration/ax-images-yomi.png), [원시 결과](../../.local/yomi/integration/ax-images-yomi.json). 새 live Notion 이미지 추출이 정상화됐다는 뜻은 아니다.

## 비용과 반복 실행

M4 / 24 GiB / macOS 26.4, 저장된 동일 SCK 이미지, 제품 OCRService를 호출했다. PNG decode·화면 캡처·번역·UI 그리기는 이 표에서 제외하고, Yomi RGBA 변환·검출·인식·JSON·앱 결과/문자 geometry·색 샘플링은 포함했다. 워밍업 3회 후 12회에서 상위 중앙값을 사용했다. CPU는 프로세스의 모든 스레드 user+system 합산이다.

| 입력 | 제공자 | wall ms | host CPU ms |
|---|---|---:|---:|
| dense5k | vision | 414.99 | 966.30 |
| dense5k | yomi | 210.74 | 789.64 |
| line | vision | 35.11 | 24.59 |
| line | yomi | 2.07 | 2.26 |

원본 CJK/Go 4-worker 구성의 2 Hz·10분 반복은 **1200 완료 / 0 슬롯 생략**, 마지막 호출까지 599.78초, host CPU 합 1050.19초, 최대 호출 479.91ms였다. 이번 시험에서는 최대 호출도 500ms 안이었다. 다른 부하에서의 deadline을 보장하지 않는다. 이 스케줄러는 늦은 시작을 허용하므로 슬롯 생략 0을 모든 실제 캡처 프레임의 처리나 500ms deadline 보장으로 해석하지 않는다.

첫 crop의 process-cold/OS-cache-warm일 수 있는 첫 Yomi 호출 wall 7.78ms(모델 초기화 4.23ms)를 기록했다. 프로세스 peak RSS는 556.3 MiB이며, 이 프로세스는 Vision도 실행했으므로 Yomi 단독/증분 메모리가 아니다. thermalState=nominal은 에너지·발열·배터리 측정이 아니다.

앱 텍스트 영역의 가로 범위는 검출 crop을 보존하고, 높이는 word ink 높이의 합집합을 사용한다. 원래 Line.Box의 상하 여백을 글자 높이로 사용하지 않고, CTC word/문자 가로 추정치로 마스킹 폭을 줄이지 않는다. 원본 crop·word·문자 박스는 ocr-yomi-native-*.json에 보존한다. 작은 글자의 오버레이 잘림을 시각 검토에서 발견해 이 일반 좌표 계약을 바로잡았고, 수정 후 실제 화면·최종 패키지·10분 시험을 다시 확인했다. 이전 측정도 before-ink-bounds 파일과 별도 바이너리로 보존했다. 시험 뒤 OCRService 변경은 실패 이벤트의 오류 domain/code 구조화뿐이며, 성공 인식 경로가 동일함을 소스 차이 검사로 확인했다. 진단 원본은 호출별 유일한 파일명으로 분리했고, POC의 명시적 Vision 비교/제품 서비스 확인도 전역 엔진 선택과 분리해 재검증했다.

## 재현과 한계

```sh
GO=/path/to/go scripts/build_yomi.sh
swift test --filter 'OCR|SettingsAndShortcutTests|SessionCoordinatorIntegrationTests|ScreenCapture|CaptureStream'
REARVIEW_SIGNING_IDENTITY='Rearview Development' GO=/path/to/go scripts/package_app.sh dev
REARVIEW_SIGNING_IDENTITY='Rearview Development' GO=/path/to/go scripts/package_app.sh
dist/Rearview.app/Contents/MacOS/Rearview --verify-vision "$PWD" output-vision.json
dist/Rearview.app/Contents/MacOS/Rearview --verify-yomi "$PWD" output-yomi.json --sustain-seconds 600
python3 notion-fixtures/tools/run_ax_prototype.py media-i06 media-i04-diagram media-i04-source media-i05-diagram media-i05-source --collector rearview --ocr-provider yomi
```

검증 CLI는 기존 `.local/yomi/gonogo` corpus/inputs/baseline을 필요로 한다. 새 checkout의 데이터 다운로드 명령이 아니다. 실행 로그·companion PNG·ZIP·검증 결과는 `.local/yomi/integration/`에 보존했다.

한 대의 M4와 현재 OS·화면에서 검증했다. 실기기 다중 모니터 동시 운용, 다른 macOS/Apple Silicon 세대, 일반 데스크톱 전체 정답률, 독립 문자 경계 GT, 시스템 전체 전력은 미검증이다. 원본 CJK의 지원 문자 범위·아이콘 오인식·미보정 confidence 한계도 남는다. Vision과 동등한 범용 정확도를 보장하지 않는다.

[통합 설명](INTEGRATION.md) · [최종 감사 JSON](../../.local/yomi/integration/audit.json) · [10분 원시 결과](../../.local/yomi/integration/verification-release.json) · [최종 패키지 결과](../../.local/yomi/integration/verification-final-release.json)
