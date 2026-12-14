# 일→한 번역 실험

[실제 측정 결과와 제품 반영 범위](RESULTS.md)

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

## 제품 경로 검증

```bash
tools/translation/build.zsh "$d/final"
for variant in base final; do
  python3 tools/translation/observe.py "$d/$variant-gpu.json" "$d/$variant/lab" product "$d/full.json" > "$d/$variant-product.jsonl"
  "$d/$variant/lab" cadence "$d/full.json" > "$d/$variant-cadence.jsonl"
  "$d/$variant/lab" broker "$d/full.json" 3 > "$d/finish-$variant-1.jsonl"
done
python3 -B tools/translation/compare_product.py "$d/full.json" "$d/base-product.jsonl" "$d/final-product.jsonl"
python3 -B tools/translation/analysis.py "$d/control.jsonl"
python3 -B tools/translation/analysis.py --pool-broker "$d"/finish-base-?.jsonl
python3 -B tools/translation/cadence.py "$d/full.json" "$d/base-product.jsonl" "$d/final-cadence.jsonl"
python3 -B -m unittest discover -s tools/translation
```

`product`는 실제 Apple TranslationSession과 제품 TranslationBroker를 사용한다. OCR 표본은 OCR 요청으로 보낸다. 다른 원문은 AXParagraphTranslator를 통과시킨다. 코드의 일본어 구간과 나머지 구문을 제품 코드에서 조립한다. 한 번에 24개씩 동시에 요청하고 매 묶음을 즉시 재요청한다. 처음 처리할 때도 이전 묶음의 동일 구간이 캐시에 남을 수 있다. 문단별 최종 결과·상태·오류와 재요청의 차이를 확인한다. 화면에서의 첫 표시와 구분한다.

`cadence`는 일반 문구 1·4개 또는 문장 1·4·24개를 200ms마다 20회씩 바꾼다. 각 사례는 빈 앱 캐시로 시작하고 같은 원문을 두 번 넣지 않는다. 직전 화면 요청의 대기자를 취소하며 다음 요청을 만든다. `cadence.py`는 한 빌드의 측정 파일 여러 개를 합칠 수 있다. 새 원문부터 200ms 또는 다음 입력까지 먼저 도달한 경계를 적용하고 제품의 기존 응답과 동일한 번역만 센다. 취소·지각·결과 불일치를 구별한다. `drain`은 마지막 교체 뒤 다른 문장 하나를 끝낼 때까지의 시간이다. OCR과 그리기는 제외된다.

`build.zsh 디렉터리 link`는 해당 디렉터리에 보존된 제품 모듈을 다시 사용해 계측기만 갱신한다. `module`은 SwiftPM 의존성을 이미 빌드한 경우 현재 Rearview 소스의 테스트 모듈부터 다시 만든다. 서로 다른 제품 리비전을 비교하려면 양쪽에서 동일한 도구를 사용한다. 이전 제품에서 재현할 때는 이 디렉터리만 복사해 실행할 수 있다. `--pool-broker`는 같은 빌드·입력의 반복 측정 로그를 모을 때 쓴다. 화면 교체 후 새 요청을 실제 모델에 전달하기까지의 시간, 모델 응답, 호출자에게 전달하는 시간을 나눈다. 각 지표의 중앙값 합은 전체 중앙값과 다를 수 있다.

서명된 두 개발 앱에서 같은 OCR 설정을 비교하려면 다음과 같이 실행한다. 새 측정 폴더가 필요하다. 로컬 전용 테스트 창을 연다.

```bash
python3 -B tools/partial-ocr/compare_hybrid.py "$d/overlay" --baseline "$old" --candidate "$new" \
  --variants vision hybrid --pair-builds --passes 2 --scenarios sentence scroll broad --audit-final --repeats 4

python3 -B tools/partial-ocr/compare_hybrid.py "$d/cadence-200" --baseline "$new" --candidate "$new" \
  --variants vision hybrid --passes 2 --scenarios sentence --audit-final --repeats 2 --burst-period-ms 200
```

기존 개발 빌드와의 비교는 150ms 기본값을 사용한다. 두 번째 명령은 이번 개발 빌드만 사용한다. `--burst-period-ms`는 연속 입력 간격을 50~500ms로 지정하고, 매 입력에서 개정 번호가 OCR·번역에 모두 있고 제출 이후 가시 draw가 발생했는지 별도 기록한다. 500ms로 바꾼 대조 측정에는 새 출력 폴더를 쓴다. 번호를 확인할 수 없거나 다음 입력보다 늦으면 적시 완료로 세지 않는다. `revisionTimely`는 그중 200ms 미만의 건수다.

검증된 Notion 표 재생의 가로 스크롤은 `tools/partial-ocr/drive_ax_scroll.py`의 기존 명령에 `--horizontal`을 추가한다. 여러 창이 있을 때는 현재 재생 대상의 `--window-id`를 명시한다. 기존과 동일하게 각 동작 후 실제 화면 변화와 draw 기록을 확인한다.

## 로컬 후보 모델

Python 3.11 가상환경 두 개를 사용했다. 모델은 설치 파일이나 저장소에 포함하지 않는다. 가중치·토크나이저만 공개 저장소에서 받고 시험 입력과 출력은 로컬에 보관한다. 재배포 여부는 원본 모델 및 학습 데이터 조건을 따로 확인해야 한다.

```bash
py311=${PYTHON311:-python3.11}
"$py311" -m venv "$d/env"
"$py311" -m venv "$d/mlx"
"$d/env/bin/python" -m pip install -r tools/translation/requirements.txt
"$d/mlx/bin/python" -m pip install -r tools/translation/requirements-mlx.txt
"$d/env/bin/python" tools/translation/fetch.py "$d/models" aihub m2m hy
HF_HUB_OFFLINE=1 "$d/env/bin/ct2-transformers-converter" --model "$d/models/m2m" --output_dir "$d/models/ct2" --quantization float32
"$d/env/bin/python" tools/translation/engines.py aihub "$d/pilot.json" > "$d/aihub.jsonl"
"$d/env/bin/python" tools/translation/engines.py aihubq "$d/pilot.json" --threads 6 > "$d/aihubq.jsonl"
"$d/env/bin/python" tools/translation/engines.py m2m "$d/pilot.json" --device mps --compute float16 > "$d/m2m.jsonl"
"$d/mlx/bin/python" tools/translation/engines.py hy "$d/pilot.json" > "$d/hy.jsonl"
```

- [AIHub](https://huggingface.co/sappho192/aihub-ja-ko-translator)는 제공된 ONNX FP32와 양자화 그래프를 사용한다. 일본어 MeCab/UniDic과 제공된 한국어 토크나이저, 첫 토큰 뒤부터 KV 캐시, greedy 디코딩을 사용한다. 디코더가 인코더 패딩 마스크를 받지 않을 때는 같은 입력 토큰 수끼리만 묶는다. 문맥을 임의로 자르지 않는다.
- [M2M100](https://huggingface.co/facebook/m2m100_418M)은 CTranslate2 변환 후 언어쌍 토큰으로 일→한 직접 번역을 요청한다. [Hy-MT2](https://huggingface.co/mlx-community/Hy-MT2-1.8B-4bit)는 MLX 4비트와 모델 카드의 번역 지시 형식을 사용한다. 대표 비교는 greedy다. 생성 길이 한도와 비어 있는 결과는 미완료로 남긴다.
- CLI의 `--limit`은 앞부분만 쓰는 별도 탐색용이다. 전체 평가 파일에 합치지 않는다. 시작 시간에는 Python 라이브러리 임포트나 로컬 그래프 최적화가 포함될 수 있다. 속도는 실제 입력 시점부터 토크나이즈, 추론, 디코드까지이며 Swift 앱에 포팅한 결과를 의미하지 않는다. CTranslate2의 Metal 실행은 실험적이다. CPU 대조군은 `--device cpu --compute int8`로 실행한다.

## 품질 검토

```bash
python3 -B tools/translation/analysis.py --corpus "$d/pilot.json" "$d/apple.jsonl" "$d/aihub.jsonl"
python3 -B tools/translation/quality.py "$d/pilot.json" "$d/review.html" \
  Apple="$d/apple.jsonl" FP32="$d/aihub.jsonl" INT8="$d/aihubq.jsonl" M2M="$d/m2m.jsonl" Hy="$d/hy.jsonl"
```

순서가 같은 전체 모델 결과가 필요하다. 기본 비교는 한 번에 한 요청을 보낸 첫 회차다. 화면에 처음에는 모델명과 경고를 숨기며 원문마다 순서를 다시 섞는다. 정답 문자열을 가정하지 않는다. 자동 검사는 숫자·부정·잔류 원문 등 검토할 대상을 좁힌다. 같은 표현이나 경고 유무만으로 오역 여부를 단정하지 않는다. 화면 파일에는 모델명과 원문이 모두 들어 있으므로 공개용 익명 데이터가 아니다.

`review.blind.txt`는 별도 검토용으로 오류 경고를 보기 전 유형별 순환 표본을 보여준다. HTML에서 모든 모델을 채점한 문항을 저장하고 동일 명령에 `--review 저장한파일.json`을 추가하면 중대 이상 판정에 대한 경고 혼동행렬과 모델별 등급을 볼 수 있다. 점수는 0 정상, 1 경미, 2 중대, 3 치명, 4 실패다. 원문·모델·응답·배열 순서가 달라진 평가표는 거부한다.

## 두 엔진 동시 실행

```bash
python3 -B tools/translation/routing.py "$d/final/lab" "$d/pilot.json" "$d/dual"
```

입력을 한꺼번에 대기열에 넣고 두 엔진의 준비와 첫 예열 요청이 끝난 뒤 표준 입력 신호로 측정을 시작한다. 출력 위치는 비어 있는 새 경로여야 한다. 기본값은 Apple 4개 배치, AIHub 양자화 CPU 6스레드 한 건씩이다. 코드가 아닌 10자 이하의 짧은 입력을 기준으로 원래 순서의 Apple 단독, 짧은 입력을 먼저 처리하는 Apple 단독, 짧은 입력의 임시 번역 후 Apple 확정, 짧은 입력만 보조 모델에 분담하는 경우를 비교한다. 각 순서를 정방향과 역방향으로 한 번씩 수행한다.

`summary.jsonl`은 첫 응답, 200ms·1초 이내 전달 수, 각 입력의 첫 결과와 최종 결과 도착 분포, 먼저 도착한 임시 결과와 나중에 문자열이 달라지는 문항 ID를 기록한다. 응답은 각 엔진이 시작 신호를 수신한 시점 기준이다. 첫 화면이 보이기 전까지의 렌더링이나 두 프로세스가 깨어나는 시차는 포함하지 않는다. CPU는 추론을 요청한 두 프로세스와 기기 전체 번역 서비스의 시간 차이를 구분한다. 이 실험은 대기열이 긴 경우에 대한 추정이며 제품 화면의 FPS 측정과 구분한다.
