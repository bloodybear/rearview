import XCTest
@testable import Rearview
@testable import NotionAXCore

@MainActor private final class EnglishRecordingTranslator: SessionTranslationProvider {
    var calls: [(String, TranslationRequestOptions)] = []
    func setDirection(_ direction: TranslationDirection) {}
    func setProtectsNonSourceText(_ enabled: Bool) {}
    func translate(_ source: String) async throws -> String { source }
    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String {
        calls.append((source, options)); return "translated:" + source
    }
}

@MainActor final class EnglishTranslationTests: XCTestCase {
    private func ready(_ broker: TranslationBroker) async throws {
        for _ in 0..<1000 {
            if broker.isReadyForTranslation { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("worker did not become ready")
        throw CancellationError()
    }

    func testEnglishWorkerIsLazyAndEnglishDoesNotUsePrimaryModelOrProtection() async throws {
        let broker = TranslationBroker(direction: .japaneseToKorean, protectsNonSourceText: true)
        XCTAssertNil(broker.englishBroker)
        broker.setIncludesEnglish(true)
        let english = try XCTUnwrap(broker.englishBroker)
        XCTAssertEqual(english.sourceLocale.languageCode?.identifier, "en")
        XCTAssertEqual(english.direction.targetLocale.languageCode?.identifier, "ko")
        var primaryCalls: [String] = [], englishCalls: [String] = []
        let primaryTask = Task { await broker.run(prepare: {}, model: { sources in
            primaryCalls += sources; return sources.map { "JA:" + $0 }
        }) }
        let englishTask = Task { await english.run(prepare: {}, model: { sources in
            englishCalls += sources; return sources.map { "EN:" + $0 }
        }) }
        defer { primaryTask.cancel(); englishTask.cancel(); broker.setIncludesEnglish(false) }
        try await ready(broker); try await ready(english)
        let raw = "  Please visit https://example.com @person, version 123.  "
        let options = TranslationRequestOptions(protectsNonSourceText: true, context: "ocr", sourceLanguage: .english)
        let result = try await broker.translate(raw, options: options)
        XCTAssertEqual(result, "EN:" + raw)
        XCTAssertEqual(englishCalls, [raw]); XCTAssertTrue(primaryCalls.isEmpty)
        _ = try await broker.translate(raw, options: options)
        XCTAssertEqual(englishCalls.count, 1)
        _ = try await broker.translate("保存", options: .init(protectsNonSourceText: false, context: "ocr"))
        XCTAssertEqual(primaryCalls, ["保存"])
        XCTAssertTrue(broker.protectsNonSourceText)
    }

    func testEnglishPreparationFailureDoesNotBlockPrimaryAndDisableRemovesWorker() async throws {
        let broker = TranslationBroker(direction: .koreanToJapanese, protectsNonSourceText: false)
        broker.setIncludesEnglish(true)
        let english = try XCTUnwrap(broker.englishBroker)
        XCTAssertEqual(english.sourceLocale.languageCode?.identifier, "en")
        XCTAssertEqual(english.direction.targetLocale.languageCode?.identifier, "ja")
        await english.run(prepare: { throw NSError(domain: "missing-english-model", code: 1) }, model: { $0 })
        let primaryTask = Task { await broker.run(prepare: {}, model: { $0.map { "JP:" + $0 } }) }
        defer { primaryTask.cancel() }
        try await ready(broker)
        do {
            _ = try await broker.translate("Please select a window", options: .init(protectsNonSourceText: false, context: "test", sourceLanguage: .english))
            XCTFail("Unavailable English must fail")
        } catch TranslatorError.englishLanguageModelUnavailable {
            XCTAssertEqual(SessionFailure.make(TranslatorError.englishLanguageModelUnavailable, stage:.translation).message,
                TranslatorError.englishLanguageModelUnavailable.localizedDescription)
        } catch { XCTFail("Unexpected error: \(error)") }
        let result = try await broker.translate("한국어", options: .init(protectsNonSourceText: false, context: "test"))
        XCTAssertEqual(result, "JP:한국어")
        let directionKey = TranslationDirection.defaultsKey
        let savedDirection = UserDefaults.standard.object(forKey:directionKey)
        defer { if let savedDirection { UserDefaults.standard.set(savedDirection,forKey:directionKey) }
            else { UserDefaults.standard.removeObject(forKey:directionKey) } }
        broker.setDirection(.japaneseToKorean)
        XCTAssertNil(english.preparationError)
        XCTAssertEqual(english.direction.targetLocale.languageCode?.identifier,"ko")
        broker.setIncludesEnglish(false)
        XCTAssertNil(broker.englishBroker)
        XCTAssertFalse(english.isReadyForTranslation)
    }

    func testDisableCancelsEnglishRequestWaitingForPreparation() async throws {
        let broker = TranslationBroker(direction: .japaneseToKorean)
        broker.setIncludesEnglish(true)
        let waiting = Task { try await broker.translate("Please select a window", options: .init(protectsNonSourceText:false,context:"test",sourceLanguage:.english)) }
        await Task.yield()
        broker.setIncludesEnglish(false)
        do { _ = try await waiting.value; XCTFail("Disabled request must not finish") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testAXEnglishProseRoutingAndCodeProtection() async throws {
        let broker = EnglishRecordingTranslator()
        let translator = AXParagraphTranslator(broker:broker, direction:.japaneseToKorean, includesEnglish:true)
        let text = "Please visit https://example.com @person, version 123."
        let result = try await translator.translate(.init(plainSource:text), node:1)
        XCTAssertEqual(result.sourceLanguage,"en"); XCTAssertEqual(result.targetLanguage,"ko")
        XCTAssertEqual(broker.calls.first?.0,text)
        XCTAssertEqual(broker.calls.first?.1.sourceLanguage,.english)
        XCTAssertEqual(broker.calls.first?.1.protectsNonSourceText,false)
        let disabled = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean)
            .translate(.init(plainSource:text),node:2)
        XCTAssertEqual(disabled.status,"skipped_non_source_language")
        var code = AXTranslationRequest(plainSource:text); code.protectNonSourceText = true
        let codeResult = try await translator.translate(code,node:3)
        XCTAssertNotEqual(codeResult.sourceLanguage,"en")
        XCTAssertEqual(broker.calls.count,1)
        let mixed = try await translator.translate(.init(plainSource:text + " 日"),node:4)
        XCTAssertEqual(mixed.sourceLanguage,"ja")
        XCTAssertEqual(broker.calls.last?.1.sourceLanguage,.primary)
        let reverse = try await AXParagraphTranslator(broker:broker,direction:.koreanToJapanese,includesEnglish:true)
            .translate(.init(plainSource:text),node:5)
        XCTAssertEqual(reverse.sourceLanguage,"en"); XCTAssertEqual(reverse.targetLanguage,"ja")
    }

    func testMathFallbackInheritsEnglishAndPreservesFormulaBoundary() async throws {
        let broker = EnglishRecordingTranslator()
        let json = #"{"source":"Please select a FORMULA window to continue.","protectNonSourceText":false,"parts":[{"kind":"text","text":"Please select a "},{"kind":"math"},{"kind":"text","text":" window to continue."}]}"#
        let request = try JSONDecoder().decode(AXTranslationRequest.self,from:Data(json.utf8))
        let result = try await AXParagraphTranslator(broker:broker,direction:.japaneseToKorean,includesEnglish:true).translate(request,node:1)
        XCTAssertEqual(result.sourceLanguage,"en")
        XCTAssertTrue(broker.calls.allSatisfy { $0.1.sourceLanguage == .english && !$0.0.contains("FORMULA") })
        XCTAssertNotNil(result.translation)
    }
}
