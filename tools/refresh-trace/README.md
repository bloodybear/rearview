# 캡처·갱신 추적

개발 앱 메뉴의 갱신 추적 시작 → 조작 → 갱신 추적 종료 → 마지막 갱신 추적 보고서 열기로 확인한다.
화면·원문·번역을 로컬에 저장한다. 캡처·원시 데이터·생성 보고서는 커밋하지 않는다.

프레임 목록의 위쪽 색상은 전체·부분·스크롤 재사용 방식, 아래쪽 기호는 완료·취소·대기·생략·미완료 상태다.
요약 카드·범례로 필터링하고 상세 조건에서 같은 항목은 OR, 다른 항목은 AND로 조합한다.
전체 기록·시간 분포를 드래그해 구간을 탐색하고, 프레임 선택 시 시간 카드와 단계별 막대를 확인한다.

```sh
swift test --filter RefreshTraceTests
node tools/refresh-trace/test_report.mjs
.build/debug/Rearview --render-refresh-trace /absolute/path/to/trace
```

기존 보고서 재생성은 원본 저널·manifest·이미지를 보존한다. 과거에 없던 정보는 추정하지 않는다.
[초기 실제 검증 기록](VALIDATION.md)
