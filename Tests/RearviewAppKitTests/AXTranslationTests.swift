#if DEBUG
import XCTest
@testable import Rearview
@testable import NotionAXCore

@MainActor private final class AXTestTranslator: SessionTranslationProvider {
    var calls: [(String, TranslationRequestOptions)] = []
    var followUps: [Bool] = []
    var action: (String) throws -> String = { $0 }
    func setDirection(_ direction: TranslationDirection) {}
    func setProtectsNonSourceText(_ enabled: Bool) {}
    func translate(_ source: String) async throws -> String { try action(source) }
    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String {
        calls.append((source, options)); followUps.append(TranslationScheduling.isFollowUp); return try action(source)
    }
}

@MainActor final class AXTranslationTests: XCTestCase {
    private func request(_ source: String, protect: Bool = false, parts: [MathContentPart]? = nil) throws -> AXTranslationRequest {
        var value: [String:Any] = ["source":source,"protectNonSourceText":protect]
        if let parts { value["parts"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(parts)) }
        return try JSONDecoder().decode(AXTranslationRequest.self,from:JSONSerialization.data(withJSONObject:value))
    }
    func testPlainPolicyEligibilityAndSeparateLocations() async throws {
        let broker = AXTestTranslator()
        let translator = AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
        let input = try request("日本語 English 👩‍💻")
        let first = try await translator.translate(input,node:10)
        let second = try await translator.translate(input,node:20)
        XCTAssertEqual(first.node,10); XCTAssertEqual(second.node,20)
        XCTAssertEqual(first.status,"translated")
        XCTAssertFalse(broker.calls[0].1.protectsNonSourceText)
        _ = try await translator.translate(request("日本語 code",protect:true),node:30)
        XCTAssertFalse(broker.calls.last!.1.protectsNonSourceText)
        XCTAssertEqual(broker.calls.last!.0,"日本語")
        let skipped = try await translator.translate(request("English only"),node:40)
        XCTAssertEqual(skipped.status,"skipped_non_source_language")
        XCTAssertEqual(broker.calls.count,3)
    }
    func testCodeRunBoundariesPreserveOuterPunctuationAndInternalSpaces() async throws {
        let broker = AXTestTranslator()
        broker.action = { "번역:"+$0 }
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("  let x = \"「保存 して、確認。」\";\n状態 == 完了",protect:true),node:1)
        XCTAssertEqual(Set(broker.calls.map { $0.0 }),Set(["保存 して、確認","状態","完了"]))
        XCTAssertTrue(broker.calls.allSatisfy { !$0.1.protectsNonSourceText })
        XCTAssertEqual(value.translation,"  let x = \"「번역:保存 して、確認。」\";\n번역:状態 == 번역:完了")
        XCTAssertEqual(value.method,"code-source-runs-v1")
    }
    func testCodeMissingGeometryAndCancellationDoNotSilentlyTranslate() async throws {
        let broker = AXTestTranslator()
        var input = try request("x=\"保存\"",protect:true)
        input.codeSegments=[]
        let unavailable = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean).translate(input,node:1)
        XCTAssertTrue(broker.calls.isEmpty)
        XCTAssertEqual(unavailable.translation,input.source)
        XCTAssertEqual(unavailable.status,"partial")
        broker.action = { _ in throw CancellationError() }
        do {
            _ = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean).translate(request("保存",protect:true),node:1)
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
    }
    func testCodeEmptyResponseKeepsSourceAndReportsFailure() async throws {
        let broker = AXTestTranslator(); broker.action = { _ in " " }
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("\"保存\"",protect:true),node:1)
        XCTAssertEqual(value.translation,"\"保存\"")
        XCTAssertEqual(value.status,"partial")
        XCTAssertEqual(value.codeTranslations?.first(where: { $0.source == "保存" })?.error,"empty_translation")
    }
    func testMathWhitespaceUsesContextAndNeverSendsFormula() async throws {
        let broker = AXTestTranslator()
        broker.action = { _ in "합계 ⟦ MATH_0 \n⟧ 입니다" }
        let parts: [MathContentPart] = [.init(kind:.text,text:"合計"),.init(kind:.math,text:nil),.init(kind:.text,text:"です")]
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("合計 SECRET_FORMULA です",parts:parts),node:9)
        XCTAssertEqual(value.method,"math-placeholder-context")
        XCTAssertEqual(value.markerValidation,"valid")
        XCTAssertEqual(value.segments?.map(\.id),[0,2])
        XCTAssertEqual(broker.calls.count,1)
        XCTAssertEqual(broker.calls[0].0,"合計⟦MATH_0⟧です")
    }
    func testHardBreakContextRetainsEmptyLinesAndFlattensGeneratedBreaks() async throws {
        let broker = AXTestTranslator()
        broker.action = { _ in "첫째\n문장⟦ AXBOUNDARY_0⟧⟦AXBOUNDARY_1 ⟧둘째" }
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:true)
            .translate(request("最初\n\n次"),node:1)
        XCTAssertEqual(broker.calls.count,1)
        XCTAssertFalse(broker.calls[0].0.contains("\n"))
        XCTAssertEqual(value.translation,"첫째 문장\n\n둘째")
        XCTAssertEqual(value.logicalSegments?.map(\.source),["最初","","次"])
        XCTAssertTrue(value.logicalSegments?.first?.generatedBreaksFlattened == true)
        XCTAssertEqual(value.logicalSegments?.first?.rawTranslation,"첫째\n문장")
    }
    func testHardBreakFallbackRetainsPartialFailureAndFiltersNonSource() async throws {
        let broker = AXTestTranslator()
        broker.action = { source in
            if source.contains("⟦") { return "missing markers" }
            if source == "次" { throw NSError(domain:"injected",code:1) }
            return "첫째\n문장"
        }
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:true)
            .translate(request("最初\nEnglish\n次"),node:1)
        XCTAssertEqual(value.status,"failed")
        XCTAssertEqual(value.logicalSegments?.map(\.status),["translated","skipped_non_source_language","failed"])
        XCTAssertEqual(value.translation,"첫째 문장\nEnglish\n次")
        XCTAssertEqual(broker.calls.count,3)
    }
    func testDefaultProseHardBreakPolicyUsesContext() async throws {
        let broker = AXTestTranslator()
        broker.action = { _ in "첫째⟦AXBOUNDARY_0⟧둘째" }
        let result = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("最初\n次"),node:1)
        XCTAssertEqual(result.markerValidation,"valid")
        XCTAssertEqual(broker.calls.count,1)
        XCTAssertEqual(result.translation,"첫째\n둘째")
    }

    func testExplicitIndependentHardBreakPolicyDoesNotAttemptContext() async throws {
        let broker = AXTestTranslator()
        _ = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:false)
            .translate(request("最初\n次"),node:1)
        XCTAssertEqual(Set(broker.calls.map { $0.0 }),Set(["最初","次"]))
    }
    func testMathAndHardBreaksShareOneContextAndOriginalPartIDs() async throws {
        let broker = AXTestTranslator()
        let parts: [MathContentPart] = [.init(kind:.text,text:"申請\n合計"),.init(kind:.math,text:nil),.init(kind:.text,text:"です\n公開")]
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:true)
            .translate(request("申請\n合計 SECRET です\n公開",parts:parts),node:1)
        XCTAssertEqual(broker.calls.count,1)
        XCTAssertFalse(broker.calls[0].0.contains("\n"))
        XCTAssertFalse(broker.calls[0].0.contains("SECRET"))
        XCTAssertEqual(value.markerValidation,"valid")
        XCTAssertEqual(value.logicalSegments?.map(\.sourcePart),[0,0,2,2])
        XCTAssertEqual(value.segments?.map(\.id),[0,2])
        XCTAssertEqual(value.segments?.first?.translation,"申請\n合計")
    }
    func testMathOnlyJapaneseDoesNotTriggerTranslation() async throws {
        let broker = AXTestTranslator()
        let parts: [MathContentPart] = [.init(kind:.text,text:"English"),.init(kind:.math,text:nil)]
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("English 日本語の数式",parts:parts),node:1)
        XCTAssertEqual(value.status,"skipped_non_source_language"); XCTAssertTrue(broker.calls.isEmpty)
    }
    func testMathFallbackExcludesEnglishAndKeepsErrors() async throws {
        let broker = AXTestTranslator()
        broker.action = { source in
            if source.contains("⟦") { return "lost markers" }
            throw NSError(domain:"injected",code:1)
        }
        let parts: [MathContentPart] = [.init(kind:.text,text:"日本語"),.init(kind:.math,text:nil),.init(kind:.text,text:"English")]
        let value = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(request("日本語 FORMULA English",parts:parts),node:1)
        XCTAssertEqual(value.status,"failed"); XCTAssertEqual(value.method,"math-independent-fallback")
        XCTAssertEqual(value.rawContextTranslation,"lost markers")
        XCTAssertEqual(value.segments?.last?.status,"skipped_non_source_language")
        XCTAssertEqual(broker.calls.map { $0.0 },["日本語⟦MATH_0⟧English","日本語"])
        XCTAssertNotEqual(broker.calls[0].1.context,broker.calls[1].1.context)
    }
    func testReverseDirectionAndProviderFailure() async throws {
        let broker = AXTestTranslator()
        broker.action = { _ in throw NSError(domain:"unavailable",code:1) }
        let translator = AXParagraphTranslator(broker:broker,direction:.koreanToJapanese)
        let value = try await translator.translate(request("한국어 문장"),node:1)
        XCTAssertEqual(value.status,"failed"); XCTAssertNotNil(value.error)
        XCTAssertEqual(value.sourceLanguage,"ko"); XCTAssertEqual(value.targetLanguage,"ja")
        let skipped = try await translator.translate(request("日本語"),node:2)
        XCTAssertEqual(skipped.status,"skipped_non_source_language")
    }
    func testDevelopmentDirectionOverrideDoesNotPersist() {
        let saved = UserDefaults.standard.string(forKey:TranslationDirection.defaultsKey)
        let direction: TranslationDirection = TranslationDirection.load() == .japaneseToKorean ? .koreanToJapanese : .japaneseToKorean
        let broker = TranslationBroker(direction:direction,protectsNonSourceText:false)
        let coordinator = SessionCoordinator(broker:broker,createsOutputWindow:false,initialTranslationDirection:direction)
        XCTAssertEqual(coordinator.currentTranslationDirection,direction)
        XCTAssertEqual(UserDefaults.standard.string(forKey:TranslationDirection.defaultsKey),saved)
        XCTAssertFalse(broker.protectsNonSourceText)
    }
    private func ready(_ broker: TranslationBroker) async throws {
        for _ in 0..<1000 {
            if broker.isReadyForTranslation { return }
            try await Task.sleep(for:.milliseconds(1))
        }
        XCTFail("Broker did not become ready")
    }
    func testCodeSyntaxBypassesMarkersAndNeverReachesModel() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
        var inputs: [String] = []
        let worker = Task { await broker.run(prepare:{},model:{ values in
            inputs += values
            return values.map { _ in "번역" }
        }) }
        defer { worker.cancel() }
        try await ready(broker)
        let source = "  let message = \"保存してください\";\n\nprint(\"設定\")\n"
        let result = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:true)
            .translate(request(source,protect:true),node:1)
        XCTAssertEqual(result.translation,"  let message = \"번역\";\n\nprint(\"번역\")\n")
        XCTAssertEqual(Set(inputs),Set(["保存してください","設定"]))
        XCTAssertFalse(inputs.contains { $0.contains("AXBOUNDARY") })
        let options = TranslationRequestOptions(protectsNonSourceText:true,context:"same",preservesCodeSyntax:true)
        let legacy = TranslationRequestOptions(protectsNonSourceText:true,context:"same")
        XCTAssertNotEqual(options,legacy)
    }

    func testBrokerCachesAndInflightRequestsArePolicyScoped() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
        var sources: [String] = []
        let worker = Task { await broker.run(prepare:{},model:{ values in sources += values; return values.map { "訳:"+$0 } }) }
        defer { worker.cancel() }
        try await ready(broker)
        let prose = TranslationRequestOptions(protectsNonSourceText:false,context:"ax-prose")
        let code = TranslationRequestOptions(protectsNonSourceText:true,context:"ax-prose")
        let math = TranslationRequestOptions(protectsNonSourceText:false,context:"ax-math-v1-parts-a")
        let otherMath = TranslationRequestOptions(protectsNonSourceText:false,context:"ax-math-v2-parts-b")
        let first = Task { try await broker.translate("日本語 English",options:prose) }
        let duplicate = Task { try await broker.translate("日本語 English",options:prose) }
        let a = try await first.value, b = try await duplicate.value
        XCTAssertEqual(a,b); let count = sources.count
        _ = try await broker.translate("日本語 English",options:prose)
        XCTAssertEqual(sources.count,count)
        _ = try await broker.translate("日本語 English",options:code)
        XCTAssertGreaterThan(sources.count,count)
        _ = try await broker.translate("日本語 English",options:math)
        let mathCount = sources.count
        _ = try await broker.translate("日本語 English",options:otherMath)
        XCTAssertGreaterThan(sources.count,mathCount)
    }
    func testMixedProtectionRequestsShareWorkerWithoutGlobalPolicyChanges() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:true)
        let worker = Task { await broker.run(prepare:{},model:{ values in
            values.map { $0.replacingOccurrences(of:"English",with:"영어") }
        }) }
        defer { worker.cancel() }
        try await ready(broker)
        let prose = Task { try await broker.translate("日本語 English",options:.init(protectsNonSourceText:false,context:"ax")) }
        let code = Task { try await broker.translate("日本語 English",options:.init(protectsNonSourceText:true,context:"ax")) }
        let a = try await prose.value, b = try await code.value
        XCTAssertTrue(a.contains("영어")); XCTAssertTrue(b.contains("English"))
        XCTAssertTrue(broker.protectsNonSourceText)
    }
    func testPreparationFailureIsRecordedWithoutReadiness() async {
        let broker = TranslationBroker(direction:.japaneseToKorean)
        await broker.run(prepare:{ throw NSError(domain:"model-unavailable",code:7) },model:{ $0 })
        XCTAssertFalse(broker.isReadyForTranslation)
        XCTAssertTrue(broker.preparationError?.contains("model-unavailable") == true)
    }
    func testStreamingCompletesRequestsBeforeBatchEndsAndKeepsPartialSuccess() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
        var release: CheckedContinuation<Void,Never>?
        var calls = 0
        let worker = Task { await broker.runStreaming(prepare:{},model:{ sources, receive in
            calls += 1
            if calls == 1 {
                let fast = try XCTUnwrap(sources.firstIndex(of:"日本語"))
                try receive(fast,"먼저 완료")
                await withCheckedContinuation { release = $0 }
                throw NSError(domain:"partial-batch",code:1)
            }
            for (index,source) in sources.enumerated() { try receive(index,"완료:"+source) }
        }) }
        defer { worker.cancel(); release?.resume() }
        try await ready(broker)
        let fast = Task { try await broker.translate("日本語") }
        let slow = Task { try await broker.translate("長い文章") }
        let actual = try await fast.value
        XCTAssertEqual(actual,"먼저 완료")
        let cached = try await broker.translate("日本語")
        XCTAssertEqual(cached,actual)
        let continuation = try XCTUnwrap(release)
        release = nil; continuation.resume()
        do { _ = try await slow.value; XCTFail("Unfinished request must fail") } catch {}
        let recovered = try await broker.translate("長い文章")
        XCTAssertEqual(recovered,"완료:長い文章")
        XCTAssertEqual(calls,2)
    }

    func testStreamingReorderedSegmentsAssembleOnlyWhenComplete() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:true)
        let worker = Task { await broker.runStreaming(prepare:{},model:{ sources,receive in
            for index in sources.indices.reversed() { try receive(index,"번역:"+sources[index]) }
        }) }
        defer { worker.cancel() }
        try await ready(broker)
        let output = try await broker.translate("  x = \"保存\"; y = \"確認\"",options:.init(
            protectsNonSourceText:true,context:"stream-code",preservesCodeSyntax:true))
        XCTAssertEqual(output,"  x = \"번역:保存\"; y = \"번역:確認\"")
    }

    func testStreamingMissingAndInvalidResponsesFailWithoutHanging() async throws {
        for invalid in [false,true] {
            let broker = TranslationBroker(direction:.japaneseToKorean)
            let worker = Task { await broker.runStreaming(prepare:{},model:{ sources,receive in
                if invalid { try receive(sources.count,"잘못된 결과") }
            }) }
            try await ready(broker)
            do { _ = try await broker.translate("日本語"); XCTFail("Must reject invalid/missing response") } catch {}
            worker.cancel(); await worker.value
        }
    }

    func testDuplicateStreamingResponseFailsOnlyUnfinishedRequests() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
        let worker = Task { await broker.runStreaming(prepare:{},model:{ sources,receive in
            let index = try XCTUnwrap(sources.firstIndex(of:"日本語"))
            try receive(index,"완료")
            try receive(index,"중복")
        }) }
        defer { worker.cancel() }
        try await ready(broker)
        let first=Task { try await broker.translate("日本語") }
        let second=Task { try await broker.translate("説明") }
        let translated=try await first.value
        XCTAssertEqual(translated,"완료")
        do { _ = try await second.value;XCTFail("Duplicate response must fail the unfinished request") } catch {}
        let cached=try await broker.translate("日本語")
        XCTAssertEqual(cached,"완료")
    }

    func testStreamingPolicyChangeDiscardsLaterResponsesAndCachedPartialSuccess() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:true)
        var release: CheckedContinuation<Void,Never>?
        var calls=0
        let worker=Task { await broker.runStreaming(prepare:{},model:{ sources,receive in
            calls += 1
            if calls == 1 {
                let index=try XCTUnwrap(sources.firstIndex(of:"日本語"))
                try receive(index,"이전 정책")
                await withCheckedContinuation { release = $0 }
                for i in sources.indices where i != index { try receive(i,"늦은 응답") }
            } else {
                for i in sources.indices { try receive(i,"새 정책") }
            }
        }) }
        defer { worker.cancel();release?.resume() }
        try await ready(broker)
        let first=Task { try await broker.translate("日本語") }
        let second=Task { try await broker.translate("説明") }
        _ = try await first.value
        let continuation=try XCTUnwrap(release)
        broker.setProtectsNonSourceText(false)
        do { _ = try await second.value;XCTFail("Policy change must fail pending requests") } catch {}
        let replacement=Task { try await broker.translate("日本語") }
        release=nil;continuation.resume()
        let actual=try await replacement.value
        XCTAssertEqual(actual,"새 정책")
        XCTAssertEqual(calls,2)
    }

    func testOnlyMarkerFallbackRequestsReceiveFollowUpPriority() async throws {
        for math in [false,true] {
            let broker = AXTestTranslator()
            broker.action = { _ in "표식 없는 결과" }
            let input = try math ? request("日本語",parts:[.init(kind:.text,text:"日本語"),.init(kind:.math,text:nil),.init(kind:.text,text:"説明")])
                : request("日本語\n説明")
            _ = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean).translate(input,node:1)
            XCTAssertEqual(broker.followUps,[false,true,true])
        }
        let broker = AXTestTranslator()
        _ = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,newlineContext:false)
            .translate(request("日本語\n説明"),node:1)
        XCTAssertEqual(broker.followUps,[false,false])
    }

    func testFollowUpIsScheduledBeforeQueuedInitialRequests() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:false)
        var release: CheckedContinuation<Void,Never>?
        var batches: [[String]] = []
        let worker = Task { await broker.run(prepare:{},model:{ sources in
            batches.append(sources)
            if batches.count == 1 { await withCheckedContinuation { release = $0 } }
            return sources.map { "번역:"+$0 }
        }) }
        defer { worker.cancel();release?.resume() }
        try await ready(broker)
        let first = Task { try await broker.translate("日本語開始") }
        for _ in 0..<1000 where release == nil { try await Task.sleep(for:.milliseconds(1)) }
        let continuation = try XCTUnwrap(release)
        let queued = (0..<24).map { index in Task { try await broker.translate("日本語\(index)") } }
        let followUp = Task { try await TranslationScheduling.$isFollowUp.withValue(true) {
            try await broker.translate("日本語追加")
        } }
        for _ in 0..<30 { await Task.yield() }
        release = nil; continuation.resume()
        _ = try await first.value; _ = try await followUp.value
        for task in queued { _ = try await task.value }
        XCTAssertEqual(batches[1].first,"日本語追加")
        let calls=batches.count
        _ = try await broker.translate("日本語追加")
        XCTAssertEqual(batches.count,calls,"Scheduling priority must not change cache identity")
    }

    func testDirectionIsPartOfRequestIdentity() {
        let options = TranslationRequestOptions(protectsNonSourceText:false,context:"ax")
        XCTAssertNotEqual(TranslationBroker.RequestKey(source:"text",direction:.japaneseToKorean,options:options),
                          TranslationBroker.RequestKey(source:"text",direction:.koreanToJapanese,options:options))
    }
    func testCancelledSharedWaiterDoesNotCancelOtherWaiter() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean)
        var release: CheckedContinuation<Void,Never>?
        let worker = Task { await broker.run(prepare:{},model:{ values in
            await withCheckedContinuation { release = $0 }
            return values.map { "訳:"+$0 }
        }) }
        defer { worker.cancel(); release?.resume(); release = nil }
        try await ready(broker)
        let a = Task { try await broker.translate("日本語") }
        let b = Task { try await broker.translate("日本語") }
        for _ in 0..<1000 {
            if release != nil { break }
            try await Task.sleep(for:.milliseconds(1))
        }
        _ = try XCTUnwrap(release)
        a.cancel()
        do { _ = try await a.value; XCTFail("must cancel") } catch is CancellationError {}
        release?.resume(); release = nil
        let value = try await b.value
        XCTAssertEqual(value,"訳:日本語")
    }
    func testForegroundJoinsCancelledPrefetchAlreadyInModel() async throws {
        let broker = TranslationBroker(direction: .japaneseToKorean, protectsNonSourceText: false)
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        let worker = Task {
            await broker.run(prepare: {}, model: { values in
                calls += 1
                if calls == 1 { await withCheckedContinuation { release = $0 } }
                return values.map { "\(calls):" + $0 }
            })
        }
        defer { worker.cancel(); release?.resume() }
        try await ready(broker)
        let token = TranslationPrefetch()
        let prefetch = Task {
            try await TranslationPrefetch.$current.withValue(token) { try await broker.translate("日本語") }
        }
        for _ in 0..<1000 where release == nil { try await Task.sleep(for: .milliseconds(1)) }
        let continuation = try XCTUnwrap(release)
        token.cancelled = true
        prefetch.cancel()
        let foreground = Task { try await broker.translate("日本語") }
        do { _ = try await prefetch.value; XCTFail("Cancelled prefetch returned a result") }
        catch is CancellationError {}
        await Task.yield()
        release = nil
        continuation.resume()
        let actual = try await foreground.value
        XCTAssertEqual(actual, "1:日本語")
        let cached = try await broker.translate("日本語")
        XCTAssertEqual(cached, actual)
        XCTAssertEqual(calls, 1)
    }

    func testOrphanedResponseCannotCompleteNewRequest() async throws {
        let broker = TranslationBroker(direction:.japaneseToKorean,protectsNonSourceText:true)
        var release: CheckedContinuation<Void,Never>?
        var batch = 0
        let worker = Task { await broker.run(prepare:{},model:{ values in
            batch += 1
            if batch == 1 { await withCheckedContinuation { release = $0 } }
            return values.map { "batch\(batch):"+$0 }
        }) }
        defer { worker.cancel(); release?.resume(); release = nil }
        try await ready(broker)
        let first = Task { try await broker.translate("日本語") }
        for _ in 0..<1000 {
            if release != nil { break }
            try await Task.sleep(for:.milliseconds(1))
        }
        _ = try XCTUnwrap(release)
        first.cancel()
        do { _ = try await first.value; XCTFail("must cancel") } catch is CancellationError {}
        // Invalidate the in-flight policy before admitting the new waiter.
        broker.setProtectsNonSourceText(false)
        let next = Task { try await broker.translate("日本語") }
        await Task.yield()
        release?.resume(); release = nil
        let value = try await next.value
        XCTAssertEqual(value,"batch2:日本語")
    }
}
#endif
