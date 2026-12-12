# 일→한 번역 실험

macOS 26.4 이상, 설치된 일본어·한국어 Apple 번역 모델과 Xcode로 실행한다. 저장소 루트에서 실행한다. 빌드는 현재 Rearview 소스에서 테스트 가능한 모듈을 만들며 앱을 설치하거나 실행 중인 앱을 교체하지 않는다. 서명된 제품과 달리 계측용 CLI다.

```bash
d=.local/mt
tools/translation/build.zsh "$d/base"
python3 -B tools/translation/corpus.py "$d/base/lab" "$d"
"$d/base/lab" engine "$d/pilot.json" 1,2,4,8,16,24 2 > "$d/apple.jsonl"
"$d/base/lab" apple "$d/full.json" 5 > "$d/probe.jsonl"
python3 tools/translation/observe.py "$d/control-gpu.json" "$d/base/lab" broker "$d/full.json" 5 > "$d/control.jsonl"
```

- 원문 풀은 저장소의 일본어 픽스처와 UI 문구다. 이번 실험은 `corpus.py`에 `--ocr .local/hybrid-product/final-quality-pairs.json --scroll .local/ax-speed/contextMotion`을 추가했다. 이 로컬 자료가 없으면 해당 두 인식기 입력과 스크롤 표본은 생략된다. 선택 전 원문과 제외 여부는 observations.json에 남는다. `pilot.json`과 `full.json`은 동일한 입력·코드 정책 중복을 제거한다. 문장과 해당 문단 등 연관된 표본이 포함되므로 독립적인 무작위 추출을 가정하지 않는다.
- `plan`은 제품 LanguageProtector의 대상 필터와 문단별 번역 계획을 사용한다. 일반 문단은 보호 끔, AX 코드만 보호 켬이다. 단일 행 입력과 코드의 번역 구간을 비교한다. 수식, 다중 행 문맥 표식 및 화면 배치는 앱 통합 검증에서 다룬다. 모델에 보내는 단위와 보호된 원문을 구분한다.
- `engine`은 Rearview 캐시 없이 원문 순서대로 실제 Apple 스트리밍 응답을 수집한다. size는 요청 수이며 코드 문단 하나에 여러 구간이 있을 수 있다. ms는 단조 시계 기준 밀리초다. startup은 프로세스 내 초기화와 첫 문장 비용으로, 운영체제 모델이 이미 메모리에 있을 수 있다.
- `apple`은 1,150자 문단의 분리·순서 변경과 요청 후 약 70ms에 발생하는 화면 교체를 재현한다. task는 호출자 취소, abandon은 다음 응답에서 탈출, session은 세션 취소 후 재생성, slice는 이미 제출한 소배치만 마무리한다. 기존 호출 반환과 새 번역 완료를 구분한다. 후속 응답은 동일 원문 워밍업 결과와 비교한다.
- `broker`는 준비된 Apple 세션과 실제 TranslationBroker.runStreaming을 사용한다. 각 시나리오마다 새 브로커를 만든다. 모델 콜백의 입력·응답 및 요청 완료를 기록한다. change는 70ms 후 교체, burst는 150ms 간격 4회 교체, followUp은 표식 실패 후 우선 요청을 모의한다. cache는 전체 적중과 한 구간 편집, reuse는 긴 작업 중 이미 번역한 두 구간의 주변 코드만 바뀐 경우다. 호출 프로세스 CPU와 최대 RSS에 Apple 시스템 서비스는 포함되지 않는다. observe.py의 GPU는 다른 앱도 포함한 전체 기기 표본이다.
- 두 리비전 비교 시 이전 실행 파일과 입력 파일을 보존하고 새 디렉터리에 빌드한다. 실험 중 다른 무거운 작업을 겹치지 않는다. 원문·번역이 포함된 로그, 모델, 캡처, 보고서는 로컬에만 둔다.
