#if DEBUG
import AppKit
import Carbon
import XCTest
@testable import Rearview

private actor ClipboardOCRSpy: SessionOCRProvider {
    struct Request: Sendable {
        let mode: OCRMode
        let context: OCRRequestContext
        let settings: OCRSettings?
        let direction: TranslationDirection
        let includesEnglish: Bool
    }
    private(set) var requests: [Request] = []
    var sources: [String]
    var confidence: Float
    init(_ sources: [String] = ["設定を保存します", "Please save these settings."], confidence: Float = 0.98) {
        self.sources = sources
        self.confidence = confidence
    }

    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
                   includeRejectedAlternatives: Bool, settings: OCRSettings?,
                   direction: TranslationDirection) async throws -> OCRService.RecognitionBatch {
        XCTFail("The active profile must be captured explicitly")
        throw CancellationError()
    }

    func recognize(image: CGImage, mode: OCRMode, regionOfInterest: CGRect?,
                   includeRejectedAlternatives: Bool, settings: OCRSettings?, direction: TranslationDirection,
                   includesEnglish: Bool, context: OCRRequestContext) async throws -> OCRService.RecognitionBatch {
        requests.append(Request(mode: mode, context: context, settings: settings,
                                direction: direction, includesEnglish: includesEnglish))
        let lines = sources.enumerated().map { index, source in
            RecognizedLine(sourceText: source,
                           normalizedRect: CGRect(x: 0.1, y: 0.68 - Double(index) * 0.36, width: 0.8, height: 0.18),
                           confidence: confidence, background: .lightBackground, foreground: .darkText)
        }
        return .init(lines: lines, debugItems: [], rawObservationCount: lines.count,
                     missingCandidateCount: 0, confidenceRejected: [])
    }
}

@MainActor
private final class ClipboardTranslatorSpy: SessionTranslationProvider {
    var requests: [(String, TranslationRequestOptions)] = []
    var held: String?
    var waiting: CheckedContinuation<Void, Never>?
    var fail = false
    var directionChanges = 0
    func setDirection(_ direction: TranslationDirection) { directionChanges += 1 }
    func setProtectsNonSourceText(_ enabled: Bool) {}
    func translate(_ source: String) async throws -> String { XCTFail(); return "" }
    func translate(_ source: String, options: TranslationRequestOptions) async throws -> String {
        requests.append((source, options))
        if source == held { await withCheckedContinuation { waiting = $0 } }
        if fail { throw TranslatorError.translationSessionUnavailable }
        return "번역 " + source
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
final class ClipboardTranslationTests: XCTestCase {
    private func screen() throws -> NSScreen {
        _ = NSApplication.shared
        return try XCTUnwrap(NSScreen.main)
    }

    private func preferences() throws -> UserDefaults {
        let name = "Rearview.ClipboardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }

    private func eventually(seconds: Int = 4, _ condition: () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func png(_ text: String = "設定を保存します", width: Int = 920, height: Int = 240) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(at: CGPoint(x: 48, y: 80),
            withAttributes: [.font: NSFont.systemFont(ofSize: 54), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:]))
    }

    func testPasteboardPriorityPlainRTFAndInvalidInputs() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertThrowsError(try ClipboardInput.read(from: board))
        board.setString(" \t\n", forType: .string)
        XCTAssertThrowsError(try ClipboardInput.read(from: board))
        board.clearContents()
        board.setData(Data([0, 1]), forType: .init("org.test.unknown"))
        XCTAssertThrowsError(try ClipboardInput.read(from: board))
        board.clearContents()
        let source = "  原文\n\n🇯🇵 e\u{0301}"
        let rtf = NSAttributedString(string: source)
        board.setData(try rtf.data(from: NSRange(location: 0, length: rtf.length),
                                   documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]), forType: .rtf)
        XCTAssertEqual(try ClipboardInput.read(from: board), .text(source))
        board.clearContents()
        board.setString(source, forType: .string)
        XCTAssertEqual(try ClipboardInput.read(from: board), .text(source))
        let data = try png()
        board.setData(data, forType: .png)
        let count = board.changeCount
        XCTAssertEqual(try ClipboardInput.read(from: board), .image(data))
        XCTAssertEqual(board.changeCount, count)
        let image = try await ClipboardInput.decode(data)
        XCTAssertEqual(image.width, 920)
        XCTAssertEqual(image.height, 240)
    }

    func testDefaultHotkeyMenuAndIndependentReset() throws {
        let defaults = try preferences()
        let value = ClipboardTranslationHotKey.load(from: defaults)
        XCTAssertEqual(value.keyCode, UInt32(kVK_ANSI_2))
        XCTAssertEqual(value.menuModifierFlags, [.command, .shift])
        XCTAssertTrue(value.isEnabled)
        let delegate = AppDelegate()
        let item = try XCTUnwrap(delegate.statusMenuForTesting().items.first { $0.action == #selector(AppDelegate.translateClipboard) })
        XCTAssertTrue(item.target === delegate)
        XCTAssertEqual(item.keyEquivalent, "2")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.shift, .command])
        let custom = SelectionHotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(cmdKey), keyLabel: "T")
        ClipboardTranslationHotKey.save(custom, to: defaults)
        XCTAssertEqual(ClipboardTranslationHotKey.load(from: defaults), custom)
        XCTAssertEqual(SelectionHotKey.load(from: defaults), .defaultValue)
        ClipboardTranslationHotKey.save(.init(keyCode: custom.keyCode, modifiers: custom.modifiers,
                                              keyLabel: custom.keyLabel, isEnabled: false), to: defaults)
        XCTAssertFalse(ClipboardTranslationHotKey.load(from: defaults).isEnabled)
        AppSettings.reset(to: defaults)
        XCTAssertEqual(ClipboardTranslationHotKey.load(from: defaults), value)
    }

    func testTextUsesExactParagraphsAndCopyExcludesSoftWraps() async throws {
        let text = "  日本語の設定です。\r\n\n\t" + String(repeating: "これは長い文章です。", count: 13) + " 👨‍👩‍👧‍👦\n  \n123\t"
        let document = try ClipboardTextDocument(text)
        let translated = String(repeating: "상세한 번역입니다. ", count: 26)
        let pages = try await document.render(translations: [0: translated], frameID: 7)
        let expected = text.replacingOccurrences(of: "日本語の設定です。", with: translated)
        XCTAssertGreaterThan(pages.size.height, 250)
        for (frame, expectedText) in [(pages.original, text), (pages.result, expected)] {
            let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: pages.size))
            view.setRenderingActive(true)
            view.frameSnapshot = frame
            XCTAssertEqual(view.clipboardText(), expectedText)
            XCTAssertEqual(view.selectAllTextForTesting(), expectedText)
            XCTAssertEqual(frame.axArtwork?.fragments.count, expectedText.count)
            let imageBounds = CGRect(x: 0, y: 0, width: frame.image.width, height: frame.image.height)
            XCTAssertTrue(try XCTUnwrap(frame.axArtwork?.fragments).allSatisfy { imageBounds.contains($0.rect) })
            var count = 0
            view.onSearchCountChange = { matches, _ in count = matches }
            view.setSearch(query: "長い文章", caseSensitive: false, regex: false)
            XCTAssertEqual(count, 13)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(view.copyImage(to: board))
            XCTAssertNotNil(board.data(forType: .png))
            XCTAssertNotNil(board.data(forType: .tiff))
        }
    }

    func testWindowReusesInputAndKeepsTextOptionsIndependent() async throws {
        let spy = ClipboardTranslatorSpy()
        let ocr = ClipboardOCRSpy()
        let saved = (TranslationDirection.load(), EnglishTranslationPreference.load(), TranslationTextProtection.load())
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
                                                         defaults: try preferences(), makeTranslator: { _ in spy })
        defer { controller.close() }
        let window = controller.window
        let source = "  設定を保存します。\n\nPlease save the settings.\n한국어"
        controller.present(.text(source))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(spy.requests.map(\.0), ["設定を保存します。"])
        XCTAssertEqual(window.mirrorView.clipboardText(), "  번역 " + String(source.dropFirst(2)))
        let count = spy.requests.count
        controller.present(.text(source))
        XCTAssertEqual(spy.requests.count, count)
        XCTAssertEqual(controller.state, .completed)
        XCTAssertTrue(window.performShortcut(.overlayOriginalView))
        XCTAssertEqual(window.mirrorView.clipboardText(), source)
        XCTAssertTrue(window.performShortcut(.overlayOriginalView))
        XCTAssertTrue(window.performShortcut(.translateEnglish))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(spy.requests.last(where: { $0.0.hasPrefix("Please") })?.1.sourceLanguage, .english)
        XCTAssertTrue(window.performShortcut(.protectNonSourceText))
        try await eventually { controller.state == .completed }
        XCTAssertTrue(try XCTUnwrap(spy.requests.last(where: { $0.0.hasPrefix("設定") })).1.protectsNonSourceText)
        XCTAssertFalse(try XCTUnwrap(spy.requests.last(where: { $0.0.hasPrefix("Please") })).1.protectsNonSourceText)
        XCTAssertTrue(window.performShortcut(.translationDirection))
        try await eventually { controller.state == .completed }
        XCTAssertTrue(window.mirrorView.clipboardText().contains("번역 한국어"))
        XCTAssertEqual(spy.directionChanges, 0)
        XCTAssertEqual(TranslationDirection.load(), saved.0)
        XCTAssertEqual(EnglishTranslationPreference.load(), saved.1)
        XCTAssertEqual(TranslationTextProtection.load(), saved.2)
        XCTAssertTrue(controller.options.protectsNonSourceText)
        XCTAssertTrue(controller.options.includesEnglish)
        controller.present(.text("새로운 문장"))
        try await eventually { controller.state == .completed }
        XCTAssertTrue(window === controller.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.mirrorView.clipboardText(), "번역 새로운 문장")
        let requests = await ocr.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLateWorkNeverReplacesNewInputOrReopensClosedWindow() async throws {
        let spy = ClipboardTranslatorSpy()
        spy.held = "保留"
        let controller = ClipboardTranslationCoordinator(screen: try screen(), defaults: try preferences(),
                                                         makeTranslator: { _ in spy })
        controller.present(.text("保留"))
        try await eventually { spy.waiting != nil }
        controller.present(.text("変更"))
        try await eventually { controller.state == .completed }
        spy.release()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.window.mirrorView.clipboardText(), "번역 変更")
        spy.held = "終了"
        controller.present(.text("終了"))
        try await eventually { spy.waiting != nil }
        XCTAssertTrue(controller.window.performShortcut(.stopTranslation))
        spy.release()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(controller.state, .closed)
        XCTAssertFalse(controller.window.isVisible)
        XCTAssertNil(controller.window.mirrorView.frameSnapshot)
    }

    func testImageManualProfilesAndRecognitionReuseOnOptionChange() async throws {
        for choice in OCRProviderChoice.allCases {
            let defaults = try preferences()
            defaults.set(choice.rawValue, forKey: OCRProvider.defaultsKey)
            let profile = OCRProfile(choice)
            defaults.set(0.61, forKey: profile.confidenceKey)
            RefinementOCRPolicy(manualStrategy: .refinementImmediately).save(to: defaults)
            AppSettings.migrate(in: defaults)
            let spy = ClipboardTranslatorSpy()
            let ocr = ClipboardOCRSpy()
            let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
                                                             defaults: defaults, makeTranslator: { _ in spy })
            defer { controller.close() }
            let image = ClipboardInput.image(try png())
            controller.present(image)
            try await eventually { controller.state == .completed }
            let requests = await ocr.requests
            XCTAssertEqual(requests.count, 1)
            let first = try XCTUnwrap(requests.first)
            XCTAssertEqual(first.context.choice, choice == .hybrid ? .vision : choice)
            XCTAssertEqual(first.context.provider, choice == .yomi ? .yomi : .vision)
            XCTAssertEqual(first.context.minimumConfidence, 0.61, accuracy: 0.001)
            XCTAssertEqual(first.mode, choice == .vision ? .refinement : .realtime)
            XCTAssertEqual(first.settings, choice == .yomi ? nil : OCRSettings.load(mode: first.mode, from: defaults))
            XCTAssertEqual(spy.requests.count, 1)
            XCTAssertEqual(spy.requests.first?.1.context, "ocr")
            let window = controller.window
            XCTAssertTrue(window.performShortcut(.translateEnglish))
            try await eventually { controller.state == .completed }
            XCTAssertTrue(window.mirrorView.clipboardText().contains("번역 Please"))
            XCTAssertTrue(window.performShortcut(.protectNonSourceText))
            try await eventually { controller.state == .completed }
            let same = await ocr.requests
            XCTAssertEqual(same.count, 1)
            XCTAssertTrue(window.performShortcut(.translationDirection))
            try await eventually { controller.state == .completed }
            let changed = await ocr.requests
            XCTAssertEqual(changed.count, 2)
            XCTAssertEqual(changed.last?.direction, .koreanToJapanese)
            XCTAssertEqual(window.mirrorView.frameSnapshot?.ocrProvider, choice.provider)
            XCTAssertEqual(window.mirrorView.frameSnapshot?.usesHybridProfile, false)
            controller.present(image)
            XCTAssertEqual(controller.state, .completed)
            let newImage = ClipboardInput.image(try png("変更", width: 1200))
            controller.present(newImage)
            try await eventually { controller.state == .completed }
            XCTAssertTrue(window === controller.window)
            XCTAssertEqual(window.mirrorView.frameSnapshot?.image.width, 1200)
        }
    }

    func testRefinementAndFailureRetryPreserveOriginal() async throws {
        let spy = ClipboardTranslatorSpy()
        let ocr = ClipboardOCRSpy(["日本語の文章です。"], confidence: 0.35)
        let defaults = try preferences()
        defaults.set(OCRProviderChoice.vision.rawValue, forKey: OCRProvider.defaultsKey)
        RefinementOCRPolicy(manualStrategy: .realtimeThenRefinement, alwaysRun: false,
                            confidenceThreshold: 0.7, delayMilliseconds: 0).save(to: defaults)
        AppSettings.migrate(in: defaults)
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
                                                         defaults: defaults, makeTranslator: { _ in spy })
        defer { controller.close() }
        spy.fail = true
        controller.present(.image(try png()))
        try await eventually { controller.state == .failed }
        let requests = await ocr.requests
        XCTAssertEqual(requests.map(\.mode), [.realtime, .refinement])
        XCTAssertEqual(controller.window.mirrorView.clipboardText(), "日本語の文章です。")
        spy.fail = false
        controller.window.onRetry?()
        try await eventually { controller.state == .completed }
        XCTAssertEqual(controller.window.mirrorView.clipboardText(), "번역 日本語の文章です。")
        let retried = await ocr.requests
        XCTAssertEqual(retried.count, 2)
        controller.present(.text("12345"))
        try await eventually { controller.state == .noTarget }
        XCTAssertEqual(controller.window.mirrorView.clipboardText(), "12345")
    }

    func testEveryClipboardCommandRestoresNativeScaleAndWindowSize() async throws {
        let spy = ClipboardTranslatorSpy()
        let ocr = ClipboardOCRSpy(["保存"])
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
                                                         defaults: try preferences(), makeTranslator: { _ in spy })
        defer { controller.close() }
        let window = controller.window
        let backing = window.backingScaleFactor
        func checkPage(_ width: CGFloat, _ height: CGFloat, line: UInt = #line) {
            XCTAssertEqual(window.scale, 1, line: line)
            XCTAssertEqual(window.mirrorView.frame.size, CGSize(width: width, height: height), line: line)
            XCTAssertEqual(window.scrollView.contentSize, CGSize(width: ceil(width), height: ceil(height)), line: line)
            XCTAssertEqual(window.scrollView.contentView.bounds.origin, .zero, line: line)
        }

        let image = ClipboardInput.image(try png(width: 721, height: 201))
        controller.present(image)
        try await eventually { controller.state == .completed }
        checkPage(721 / backing, 201 / backing)

        window.setContentSize(CGSize(width: 550, height: 300))
        XCTAssertTrue(window.performShortcut(.zoomIn))
        XCTAssertGreaterThan(window.scale, 1)
        controller.present(image)
        checkPage(721 / backing, 201 / backing)
        let calls = await ocr.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(spy.requests.count, 1)

        XCTAssertTrue(window.performShortcut(.zoomOut))
        controller.present(.image(try png("変更", width: 400, height: 140)))
        try await eventually { controller.state == .completed }
        checkPage(400 / backing, 140 / backing)
        XCTAssertTrue(window.performShortcut(.search))
        XCTAssertTrue(try XCTUnwrap(window.contentView).bounds.contains(window.searchBar.frame))

        let text = ClipboardInput.text("一行")
        controller.present(text)
        try await eventually { controller.state == .completed }
        XCTAssertTrue(window.searchBar.isHidden)
        checkPage(660, 72)
        window.setContentSize(CGSize(width: 500, height: 210))
        XCTAssertTrue(window.performShortcut(.fitWindowToContent))
        XCTAssertLessThan(window.scale, 1)
        controller.present(text)
        checkPage(660, 72)
    }

    func testIndependentZoomAndWindowSizePoliciesAcrossInvocations() async throws {
        let screen = try screen()
        let image = try await ClipboardInput.decode(png(width: 400, height: 200))
        let page = MirrorFrame(image: image, translatedItems: [], frameID: 1)
        let adjusted = CGSize(width: 310, height: 154)
        for zoom in ClipboardWindowPreferences.Zoom.allCases {
            for size in ClipboardWindowPreferences.Size.allCases {
                let defaults = try preferences()
                let config = ClipboardWindowPreferences(zoom: zoom, percent: 125, size: size)
                let label = "\(zoom) / \(size)"
                let initial: CGFloat = zoom == .fixed ? 1.25 : 1
                let window = ClipboardTranslationWindow(screen: screen, defaults: defaults)
                window.activate()
                window.beginInput(presentation: config)
                window.display(original: page, result: page, textSize: CGSize(width: 400, height: 200))
                XCTAssertEqual(window.scale, initial, label)
                XCTAssertEqual(window.scrollView.contentSize, CGSize(width: 400 * initial, height: 200 * initial), label)

                window.setContentSize(adjusted)
                window.windowDidEndLiveResize(.init(name: NSWindow.didEndLiveResizeNotification, object: window))
                XCTAssertTrue(window.performShortcut(.zoomActual))
                XCTAssertTrue(window.performShortcut(.zoomIn))
                window.display(original: page, result: page, textSize: CGSize(width: 400, height: 600))
                XCTAssertEqual(window.scale, 1.1, accuracy: 0.001, label)
                XCTAssertEqual(window.scrollView.contentSize, adjusted, label)
                window.beginInput(reusingCurrent: true, presentation: config)
                if size != .content { XCTAssertEqual(window.scrollView.contentSize, adjusted, label) }
                if zoom == .session || zoom == .remember { XCTAssertEqual(window.scale, 1.1, accuracy: 0.001, label) }

                func check(_ target: ClipboardTranslationWindow, reopened: Bool) {
                    let keepSize = size == .remember || (size == .session && !reopened)
                    let keepScale = zoom == .remember || (zoom == .session && !reopened)
                    target.beginInput(presentation: config)
                    target.display(original: page, result: page, textSize: CGSize(width: 500, height: 300))
                    let expected = zoom == .fit && keepSize ? 154.0 / 300 : (keepScale ? 1.1 : initial)
                    XCTAssertEqual(target.scale, expected, accuracy: 0.001, label)
                    let content = CGSize(width: ceil(500 * expected), height: ceil(300 * expected))
                    XCTAssertEqual(target.scrollView.contentSize, keepSize ? adjusted : content, label)
                    XCTAssertEqual(target.scrollView.contentView.bounds.origin, .zero, label)
                }
                check(window, reopened: false)
                window.close()
                let reopened = ClipboardTranslationWindow(screen: screen, defaults: defaults)
                reopened.activate()
                check(reopened, reopened: true)
                reopened.close()
            }
        }
    }

    func testFitHandlesOversizedAndTinyInputsAndDoesNotRememberAutomaticResizes() async throws {
        let screen = try screen()
        let defaults = try preferences()
        let window = ClipboardTranslationWindow(screen: screen, defaults: defaults)
        defer { window.close() }
        window.activate()
        let config = ClipboardWindowPreferences(zoom: .fit, size: .remember)
        let page = MirrorFrame(image: try await ClipboardInput.decode(png()), translatedItems: [], frameID: 1)
        window.beginInput(presentation: config)
        window.display(original: page, result: page, textSize: CGSize(width: screen.visibleFrame.width * 2, height: 160))
        XCTAssertEqual(window.scale, 0.5, accuracy: 0.001)
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
        window.beginInput(presentation: config)
        window.display(original: page, result: page, textSize: CGSize(width: 80, height: 30))
        XCTAssertEqual(window.scale, 1)
        let manualSize = CGSize(width: 210, height: 90)
        window.setContentSize(manualSize)
        window.windowDidEndLiveResize(.init(name: NSWindow.didEndLiveResizeNotification, object: window))
        XCTAssertEqual(window.scale, 210.0 / 80, accuracy: 0.001)
        XCTAssertTrue(window.performShortcut(.search))
        XCTAssertGreaterThan(window.scrollView.contentSize.width, manualSize.width)
        window.beginInput(reusingCurrent: true, presentation: config)
        XCTAssertEqual(window.scrollView.contentSize, manualSize)
        window.showFailure(String(repeating: "Error ", count: 10))
        window.beginInput(presentation: config)
        window.display(original: page, result: page, textSize: CGSize(width: 500, height: 500))
        XCTAssertEqual(window.scrollView.contentSize, manualSize)
        XCTAssertEqual(window.scale, 90.0 / 500, accuracy: 0.001)
        defaults.set([Double(screen.visibleFrame.width * 2), Double(screen.visibleFrame.height * 2)],
                     forKey: ClipboardTranslationPreferences.sizeKey)
        window.beginInput(reusingCurrent: true, presentation: config)
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
    }

    func testManualResizeBeforeFirstResultWinsAndNewMemoryPolicyStartsRecording() async throws {
        let defaults = try preferences()
        let window = ClipboardTranslationWindow(screen: try screen(), defaults: defaults)
        defer { window.close() }
        window.activate()
        let page = MirrorFrame(image: try await ClipboardInput.decode(png()), translatedItems: [], frameID: 1)
        let natural = CGSize(width: 660, height: 72)
        window.beginInput()
        let userSize = CGSize(width: 485, height: 215)
        window.setContentSize(userSize)
        window.windowDidEndLiveResize(.init(name: NSWindow.didEndLiveResizeNotification, object: window))
        window.display(original: page, result: page, textSize: natural)
        XCTAssertEqual(window.scrollView.contentSize, userSize)
        window.beginInput(reusingCurrent: true)
        XCTAssertEqual(window.scrollView.contentSize, natural)
        window.beginInput(reusingCurrent: true, presentation: .init(percent: 135))
        XCTAssertEqual(window.scrollView.contentSize, CGSize(width: 891, height: 98))
        XCTAssertEqual(window.mirrorView.frame.width, 891)
        XCTAssertEqual(window.mirrorView.frame.height, 97.2, accuracy: 0.001)
        window.beginInput(reusingCurrent: true)

        var value = ClipboardTranslationPreferences()
        value.window = .init(zoom: .remember, size: .remember)
        window.apply(value)
        XCTAssertEqual(window.scrollView.contentSize, natural)
        window.setContentSize(userSize)
        window.windowDidEndLiveResize(.init(name: NSWindow.didEndLiveResizeNotification, object: window))
        XCTAssertTrue(window.performShortcut(.zoomIn))
        window.beginInput(reusingCurrent: true, presentation: value.window)
        XCTAssertEqual(window.scrollView.contentSize, userSize)
        XCTAssertEqual(window.scale, 1.1)
        AppSettings.reset(to: defaults)
        window.apply(.load(from: defaults), reset: true)
        window.beginInput(reusingCurrent: true, presentation: .init(zoom: .session, size: .session))
        XCTAssertEqual(window.scrollView.contentSize, natural)
        XCTAssertEqual(window.scale, 1)
    }

    func testSettingsMigrationAndResetDoNotKeepFollowingLiveTranslation() throws {
        let fresh = try preferences()
        AppSettings.migrate(in: fresh)
        XCTAssertEqual(ClipboardTranslationPreferences.load(from: fresh), .init())
        let defaults = try preferences()
        TranslationDirection.koreanToJapanese.save(to: defaults)
        EnglishTranslationPreference.save(true, to: defaults)
        TranslationTextProtection.save(true, to: defaults)
        MirrorUpdateStyle.atomic.save(to: defaults)
        MirrorBackgroundOpacity.save(0.37, to: defaults)
        OCRProviderChoice.hybrid.save(to: defaults)
        OCRRecognitionLanguageChoice.koreanFirst.save(to: defaults)
        defaults.set(89, forKey: OCRProfile.confirmation.fontKey)
        defaults.set(114, forKey: OCRProfile.standalone(.vision).fontKey)
        defaults.set(129, forKey: OCRProfile.standalone(.yomi).fontKey)
        defaults.set(0.72, forKey: OCRProfile.confirmation.confidenceKey)
        OCRSettings(imageScale: 2.1).save(mode: .realtime, to: defaults)
        AppSettings.migrate(in: defaults)
        let saved = ClipboardTranslationPreferences.load(from: defaults)
        XCTAssertEqual(saved.options, .init(direction: .koreanToJapanese, includesEnglish: true, protectsNonSourceText: true))
        XCTAssertEqual(saved.style, .atomic)
        XCTAssertEqual(saved.opacity, 0.37)
        XCTAssertEqual(saved.ocr.provider, .vision)
        XCTAssertEqual(saved.ocr.strategy, .realtimeImmediately)
        XCTAssertEqual(saved.ocr.language, .koreanFirst)
        XCTAssertEqual(saved.ocr.active.fontPercent, 89)
        XCTAssertEqual(saved.ocr.yomi.fontPercent, 129)
        XCTAssertEqual(saved.ocr.active.confidence, 0.72)
        XCTAssertEqual(saved.ocr.realtime.imageScale, 2.1)
        TranslationDirection.japaneseToKorean.save(to: defaults)
        OCRProviderChoice.yomi.save(to: defaults)
        MirrorUpdateStyle.progressive.save(to: defaults)
        AppSettings.migrate(in: defaults)
        XCTAssertEqual(ClipboardTranslationPreferences.load(from: defaults), saved)
        defaults.set(2.5, forKey: ClipboardTranslationPreferences.scaleKey)
        defaults.set([800, 600], forKey: ClipboardTranslationPreferences.sizeKey)
        AppSettings.reset(to: defaults)
        XCTAssertNil(defaults.object(forKey: ClipboardTranslationPreferences.scaleKey))
        XCTAssertNil(defaults.object(forKey: ClipboardTranslationPreferences.sizeKey))
        OCRProviderChoice.yomi.save(to: defaults)
        AppSettings.migrate(in: defaults)
        XCTAssertEqual(ClipboardTranslationPreferences.load(from: defaults), .init())
    }

    func testSettingsAndToolbarSyncAndOnlyReprocessAffectedInput() async throws {
        let defaults = try preferences()
        let spy = ClipboardTranslatorSpy()
        let ocr = ClipboardOCRSpy(["設定を保存します"])
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
            defaults: defaults, makeTranslator: { _ in spy })
        let settings = SettingsWindowController(clipboardDefaults: defaults)
        defer { settings.close(); controller.close() }
        let root = try XCTUnwrap(settings.window?.contentView)
        try openPage("클립보드 번역", in: root)
        let pane = settings.clipboardSettings
        pane.onChange = { [weak controller] in controller?.apply($0) }
        controller.onPreferencesChange = { [weak pane] in pane?.refresh($0) }
        func set(_ id: String, _ index: Int) throws {
            let popup = try control(NSPopUpButton.self, "clipboard." + id, in: root)
            popup.selectItem(at: index)
            try send(popup)
            root.layoutSubtreeIfNeeded()
        }
        func number(_ id: String, _ value: Double) throws {
            let field = try control(NSTextField.self, "clipboard." + id, in: root)
            field.doubleValue = value
            try send(field)
        }
        let image = ClipboardInput.image(try png())
        controller.present(image)
        try await eventually { controller.state == .completed }
        let window = controller.window
        let initial = window.scrollView.contentSize
        XCTAssertTrue(window.performShortcut(.zoomIn))
        let export = try XCTUnwrap(window.mirrorView.compositedImage()?.tiffRepresentation)
        try number("font", 55)
        XCTAssertEqual(window.mirrorView.fontCorrectionOverride, 55)
        try await eventually { window.mirrorView.compositedImage()?.tiffRepresentation != export }
        try number("percent", 150)
        try set("size", 1)
        XCTAssertEqual(window.scale, 1.1, accuracy: 0.001)
        XCTAssertEqual(window.scrollView.contentSize, initial)
        window.controlBar.onTranslationBackgroundOpacityChange?(0.47)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(try control(NSTextField.self, "clipboard.opacity", in: root).integerValue, 47)
        try number("opacity", 81)
        XCTAssertEqual(window.mirrorView.backgroundOpacity, 0.81, accuracy: 0.001)
        let auto = try control(NSButton.self, "clipboard.opacity.auto", in: root)
        auto.state = .on
        try send(auto)
        XCTAssertEqual(window.mirrorView.backgroundOpacity, MirrorBackgroundOpacity.defaultValue)
        XCTAssertEqual(spy.requests.count, 1)
        XCTAssertEqual(controller.state, .completed)
        controller.present(image)
        XCTAssertEqual(window.scale, 1.5)
        XCTAssertEqual(spy.requests.count, 1)
        XCTAssertTrue(window.performShortcut(.translateEnglish))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(try control(NSSwitch.self, "clipboard.english", in: root).state, .on)
        let protection = try control(NSSwitch.self, "clipboard.protection", in: root)
        protection.state = .on
        try send(protection)
        try await eventually { controller.state == .completed }
        XCTAssertEqual(spy.requests.count, 3)
        XCTAssertTrue(try XCTUnwrap(spy.requests.last).1.protectsNonSourceText)
        var calls = await ocr.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.mode, .refinement)

        let advanced = try control(NSButton.self, "clipboard.advanced", in: root)
        advanced.state = .on
        try send(advanced)
        root.layoutSubtreeIfNeeded()
        try number("refinement.scale", 2.3)
        try await eventually { controller.state == .completed }
        try set("provider", 1)
        try await eventually { controller.state == .completed }
        XCTAssertEqual(window.mirrorView.fontCorrectionOverride, OCRFontCorrection.defaultPercent(.yomi))
        try number("font", 128)
        try number("confidence", 0.34)
        try await eventually { controller.state == .completed }
        try set("provider", 0)
        try await eventually { controller.state == .completed }
        calls = await ocr.requests
        XCTAssertEqual(calls.map { $0.context.provider }, [.vision, .vision, .yomi, .yomi, .vision])
        XCTAssertEqual(calls[1].settings?.imageScale, 2.3)
        XCTAssertEqual(calls[3].context.minimumConfidence, 0.34, accuracy: 0.001)
        XCTAssertEqual(calls[4].context.minimumConfidence, 0.1, accuracy: 0.001)
        XCTAssertEqual(try control(NSTextField.self, "clipboard.font", in: root).integerValue, 55)
        XCTAssertEqual(window.scale, 1.5)
        XCTAssertNil(defaults.object(forKey: OCRProvider.defaultsKey))
        XCTAssertNil(defaults.object(forKey: MirrorBackgroundOpacity.defaultsKey))
        XCTAssertFalse(TranslationTextProtection.load(from: defaults))
        XCTAssertFalse(EnglishTranslationPreference.load(from: defaults))

        controller.present(.text("整理"))
        try await eventually { controller.state == .completed }
        let translations = spy.requests.count
        try set("provider", 1)
        XCTAssertEqual(controller.state, .completed)
        XCTAssertEqual(spy.requests.count, translations)
        XCTAssertEqual(window.mirrorView.backgroundOpacity, 1)
        XCTAssertEqual(window.mirrorView.fontCorrectionOverride, 100)
        XCTAssertEqual(try control(NSTextField.self, "clipboard.font", in: root).integerValue, 128)
        let saved = ClipboardTranslationPreferences.load(from: defaults)
        XCTAssertEqual(saved, controller.preferences)
        controller.close()
        let reopened = ClipboardTranslationCoordinator(screen: try screen(), defaults: defaults)
        defer { reopened.close() }
        XCTAssertEqual(reopened.preferences, saved)
        XCTAssertEqual(reopened.options, .init(direction: .japaneseToKorean, includesEnglish: true, protectsNonSourceText: true))
    }

    func testAtomicTwoPassTranslatesOnlyFinalRecognitionAndReusesUnchangedPass() async throws {
        let defaults = try preferences()
        var value = ClipboardTranslationPreferences()
        value.style = .atomic
        value.ocr.strategy = .realtimeThenRefinement
        value.ocr.alwaysRefine = true
        value.ocr.delay = 0
        value.save(to: defaults)
        let spy = ClipboardTranslatorSpy()
        let ocr = ClipboardOCRSpy(["日本語"])
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr, defaults: defaults,
            makeTranslator: { _ in spy })
        defer { controller.close() }
        controller.present(.image(try png()))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(spy.requests.count, 1)
        value.ocr.refinement.usesLanguageCorrection.toggle()
        controller.apply(value)
        try await eventually { controller.state == .completed }
        let calls = await ocr.requests
        XCTAssertEqual(calls.map(\.mode), [.realtime, .refinement, .refinement])
        XCTAssertEqual(spy.requests.count, 2)
        value.ocr.yomi.confidence = 0.9
        controller.apply(value)
        XCTAssertEqual(controller.state, .completed)
    }

    func testTinyImageKeepsNativePixelsAndRetryControlsVisible() async throws {
        let window = ClipboardTranslationWindow(screen: try screen())
        defer { window.close() }
        window.activate()
        window.beginInput()
        let image = try await ClipboardInput.decode(png(width: 119, height: 33))
        let page = MirrorFrame(image: image, translatedItems: [], frameID: 1)
        window.display(original: page, result: page)
        let frame = window.mirrorView.convertToBacking(window.mirrorView.bounds)
        XCTAssertEqual(frame.size, CGSize(width: 119, height: 33))
        XCTAssertEqual(frame, frame.integral)
        XCTAssertEqual(window.scrollView.contentSize, window.contentMinSize)
        XCTAssertFalse(window.controlBar.overflowItemsForTesting.isEmpty)

        window.showFailure(L10n.format("번역 %d건 실패", 1))
        let content = try XCTUnwrap(window.contentView)
        let row = try XCTUnwrap(content.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertTrue(content.bounds.contains(row.frame))
        XCTAssertEqual(window.scale, 1)
    }

    func testOversizedImageScrollsAtNativeScaleAndReopeningReturnsToOrigin() async throws {
        let screen = try screen()
        let controller = ClipboardTranslationCoordinator(screen: screen, ocr: ClipboardOCRSpy([]),
                                                         defaults: try preferences())
        defer { controller.close() }
        let window = controller.window
        let width = screen.visibleFrame.width + 200
        let backing = window.backingScaleFactor
        let image = ClipboardInput.image(try png(width: Int(width * backing), height: Int(170 * backing)))
        controller.present(image)
        try await eventually { controller.state == .noText }
        XCTAssertEqual(window.scale, 1)
        XCTAssertEqual(window.mirrorView.frame.size, CGSize(width: width, height: 170))
        XCTAssertEqual(window.scrollView.contentSize, CGSize(width: screen.visibleFrame.width, height: 170))
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
        let clip = window.scrollView.contentView
        clip.scroll(to: CGPoint(x: 100, y: 0))
        XCTAssertGreaterThan(clip.bounds.minX, 0)
        controller.present(image)
        XCTAssertEqual(clip.bounds.origin, .zero)
        XCTAssertEqual(window.scale, 1)
    }

    func testLongDocumentScrollAndScopedToolbarActions() async throws {
        let spy = ClipboardTranslatorSpy()
        let screen = try screen()
        let controller = ClipboardTranslationCoordinator(screen: screen, defaults: try preferences(), makeTranslator: { _ in spy })
        defer { controller.close() }
        let window = controller.window
        let expected: Set<OverlayControlBarItemID> = [
            .translationDirection, .translateEnglish, .protectNonSourceText, .originalView, .copyAll, .copyImage,
            .saveImage, .search, .selection, .zoomOut, .zoomActual, .zoomIn, .fitWindowToContent, .opacity
        ]
        let rows = Int(screen.visibleFrame.height / 24) + 10
        let source = String(repeating: "日本語のテキストです。テストを実行します。\n", count: rows) + "最終行"
        controller.present(.text(source))
        try await eventually { controller.state == .completed }
        let clip = window.scrollView.contentView
        XCTAssertEqual(window.scale, 1)
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
        XCTAssertGreaterThan(window.mirrorView.frame.height, clip.bounds.height)
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1)
        for width in [480, 900] {
            window.setContentSize(NSSize(width: width, height: 440))
            window.contentView?.layoutSubtreeIfNeeded()
            let bar = window.controlBar
            XCTAssertEqual(Set(bar.visibleItemsForTesting + bar.overflowItemsForTesting), expected)
            XCTAssertEqual(bar.overflowItemsForTesting.isEmpty, width > 600)
        }
        let count = spy.requests.count
        XCTAssertTrue(window.performShortcut(.zoomActual))
        XCTAssertEqual(window.scale, 1)
        XCTAssertTrue(window.performShortcut(.zoomIn))
        XCTAssertGreaterThan(window.scale, 1)
        XCTAssertTrue(window.performShortcut(.zoomOut))
        XCTAssertEqual(window.scale, 1, accuracy: 0.01)
        let saved = MirrorBackgroundOpacity.load()
        window.controlBar.onTranslationBackgroundOpacityChange?(0.25)
        XCTAssertEqual(window.mirrorView.backgroundOpacity, 0.25)
        XCTAssertEqual(MirrorBackgroundOpacity.load(), saved)
        XCTAssertEqual(spy.requests.count, count)
        XCTAssertTrue(window.performShortcut(.selectionMode))
        XCTAssertTrue(window.performShortcut(.selectAll))
        XCTAssertTrue(window.mirrorView.hasActiveSelection)
        XCTAssertTrue(window.performShortcut(.search))
        let field = window.searchBar.field
        field.stringValue = "最終行"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        XCTAssertFalse(window.searchBar.isHidden)
        XCTAssertFalse(window.searchBar.countLabel.stringValue.isEmpty)
        XCTAssertGreaterThan(clip.bounds.minY, 100)
        XCTAssertFalse(window.performShortcut(.copySelection))
        field.onEscape?()
        XCTAssertTrue(window.searchBar.isHidden)
        for action: ToolbarShortcutAction in [.displayMode, .extractionMode, .refreshMode, .sessionControlSingleKey,
                                             .modeSpecificDisplayControl, .dockLeft, .followSelectionSize] {
            XCTAssertFalse(window.performShortcut(action))
        }
        XCTAssertTrue(window.performShortcut(.fitWindowToContent))
        XCTAssertLessThanOrEqual(window.mirrorView.frame.height, clip.bounds.height + 1)
        let topLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
        controller.present(.text("変更します。"))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(window.frame.minX, topLeft.x, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, topLeft.y, accuracy: 1)
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1)
    }

    func testInstalledModelThroughClipboardWindowAndVision() async throws {
        guard ProcessInfo.processInfo.environment["REARVIEW_TEST_CLIPBOARD_MODEL"] == "1" else {
            throw XCTSkip("Opt in with installed Japanese, Korean and English language packs")
        }
        let defaults = try preferences()
        OCRProviderChoice.yomi.save(to: defaults)
        weak var lastWorker: TranslationBroker?
        let controller = ClipboardTranslationCoordinator(screen: try screen(), defaults: defaults,
            makeTranslator: { options in
                let broker = TranslationBroker(direction: options.direction, protectsNonSourceText: options.protectsNonSourceText)
                lastWorker = broker
                return broker
            })
        defer { controller.close() }
        let window = controller.window
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let source = "ファイルを保存します。\n\n設定を変更しました。\nPlease select a window to continue."
        board.setString(source, forType: .string)
        controller.present(try ClipboardInput.read(from: board))
        try await eventually(seconds: 25) { controller.state != .processing }
        XCTAssertEqual(controller.state, .completed)
        let result = window.mirrorView.clipboardText()
        XCTAssertTrue(result.contains("Please"))
        XCTAssertTrue(result.unicodeScalars.contains(where: LanguageProtector.isHangul))
        window.controlBar.onEnglishTranslationToggle?()
        try await eventually(seconds: 25) { controller.state != .processing }
        XCTAssertEqual(controller.state, .completed)
        XCTAssertFalse(window.mirrorView.clipboardText().contains("Please"))
        try await snapshot(window, named: "text")
        window.controlBar.onOriginalViewToggle?()
        XCTAssertEqual(window.mirrorView.clipboardText(), source)
        try await snapshot(window, named: "source")
        board.clearContents()
        board.setData(try png(), forType: .png)
        controller.present(try ClipboardInput.read(from: board))
        try await eventually(seconds: 25) { controller.state != .processing }
        XCTAssertEqual(controller.state, .completed)
        XCTAssertTrue(window.mirrorView.clipboardText().unicodeScalars.contains(where: LanguageProtector.isHangul))
        try await snapshot(window, named: "image")
        window.controlBar.onOriginalViewToggle?()
        XCTAssertTrue(window.mirrorView.clipboardText().contains("設定"))
        let global = TranslationDirection.load()
        window.controlBar.onTranslationDirectionChange?(.koreanToJapanese)
        controller.present(.text("지금 파일을 저장합니다."))
        try await eventually(seconds: 25) { controller.state != .processing }
        XCTAssertEqual(controller.state, .completed)
        XCTAssertTrue(window.mirrorView.clipboardText().contains("保存"))
        XCTAssertEqual(TranslationDirection.load(), global)
        XCTAssertNotNil(lastWorker)
        controller.close()
        try await eventually { lastWorker == nil }
    }

    private func snapshot(_ window: NSWindow, named name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["REARVIEW_CLIPBOARD_SNAPSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(220))
        window.displayIfNeeded()
        let root = try XCTUnwrap(window.contentView?.superview)
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    func testAppEntryWithoutCapturePermissionReusesWindowAndRoutesCommands() async throws {
        _ = try screen()
        let board = NSPasteboard.withUniqueName()
        let app = AppDelegate(permissionClient: .init(preflight: { false }, probe: {
            XCTFail("Clipboard translation attempted to capture the screen")
        }, openSystemSettings: { XCTFail("Unexpected permission prompt"); return false }),
            clipboard: { board }, defaults: try preferences(), accessibilityTrusted: { false })
        defer {
            board.releaseGlobally()
            app.clipboardTranslation?.close()
        }
        board.setString("1234", forType: .string)
        app.translateClipboard()
        let first = try XCTUnwrap(app.clipboardTranslation)
        try await eventually { first.state == .noTarget }
        let window = first.window
        XCTAssertTrue(window.isVisible)
        let options = first.options
        XCTAssertEqual(window.mirrorView.clipboardText(), "1234")
        window.miniaturize(nil)
        board.clearContents()
        board.setString("5678", forType: .string)
        app.translateClipboard()
        try await eventually { first.state == .noTarget }
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(first === app.clipboardTranslation)
        XCTAssertEqual(window.mirrorView.clipboardText(), "5678")
        board.clearContents()
        app.translateClipboard()
        XCTAssertEqual(window.mirrorView.clipboardText(), "5678")
        board.setString("9000", forType: .string)
        let command = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "3",
            charactersIgnoringModifiers: "3", isARepeat: false, keyCode: UInt16(kVK_ANSI_3)))
        window.makeKey()
        XCTAssertTrue(app.handleToolbarShortcut(command))
        try await eventually { first.state == .noTarget }
        XCTAssertEqual(first.options.direction, options.direction.toggled)
        XCTAssertEqual(window.mirrorView.clipboardText(), "5678")
        XCTAssertTrue(window.performShortcut(.search))
        func closeKey(_ modifiers: NSEvent.ModifierFlags, in target: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: "w",
                charactersIgnoringModifiers: "w", isARepeat: false, keyCode: UInt16(kVK_ANSI_W)))
        }
        let other = NSPanel()
        XCTAssertFalse(app.handleFixedShortcut(try closeKey(.command, in: other)))
        XCTAssertFalse(app.handleFixedShortcut(try closeKey([.command, .shift], in: window)))
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(app.handleFixedShortcut(try closeKey(.command, in: window)))
        XCTAssertEqual(first.state, .closed)
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(app.clipboardTranslation)
        app.translateClipboard()
        let second = try XCTUnwrap(app.clipboardTranslation)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.options, first.options)
        try await eventually { second.state == .noTarget }
        XCTAssertEqual(second.window.mirrorView.clipboardText(), "9000")
    }

    func testGlobalCommandUsesCarbonDeliveryWithoutScreenPermissions() async throws {
        _ = try screen()
        let board = NSPasteboard.withUniqueName()
        let defaults = try preferences()
        var reads = 0
        let app = AppDelegate(clipboard: { reads += 1; return board }, defaults: defaults,
                              accessibilityTrusted: { false })
        defer {
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            board.releaseGlobally()
        }
        board.setString("123", forType: .string)
        app.installShortcutDelivery()
        XCTAssertEqual(reads, 0)
        var key = EventHotKeyID(signature: OSType(0x4C535452), id: 5)
        var event: EventRef?
        XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), OSType(kEventHotKeyPressed),
                                   GetCurrentEventTime(), 0, &event), noErr)
        let value = try XCTUnwrap(event)
        defer { ReleaseEvent(value) }
        XCTAssertEqual(SetEventParameter(value, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         MemoryLayout<EventHotKeyID>.size, &key), noErr)
        XCTAssertEqual(SendEventToEventTarget(value, GetApplicationEventTarget()), noErr)
        try await eventually { app.clipboardTranslation?.state == .noTarget }
        XCTAssertEqual(reads, 1)
        board.clearContents()
        board.setString("456", forType: .string)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(app.clipboardTranslation?.window.mirrorView.clipboardText(), "123")
        let menu = app.statusMenuForTesting()
        let index = menu.indexOfItem(withTarget: app, andAction: #selector(AppDelegate.translateClipboard))
        XCTAssertGreaterThanOrEqual(index, 0)
        menu.performActionForItem(at: index)
        try await eventually { app.clipboardTranslation?.window.mirrorView.clipboardText() == "456" }
        XCTAssertEqual(reads, 2)
    }

    func testProgressivePublishesBeforeSlowLastRequestAndAtomicWaits() async throws {
        for style in MirrorUpdateStyle.allCases {
            for isImage in [false, true] {
                let defaults = try preferences()
                var preferences = ClipboardTranslationPreferences()
                preferences.style = style
                preferences.save(to: defaults)
                (style == .atomic ? MirrorUpdateStyle.progressive : .atomic).save(to: defaults)
                let spy = ClipboardTranslatorSpy()
                spy.held = "保留"
                defer { spy.release() }
                let ocr = ClipboardOCRSpy(["開始", "保留"])
                let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ocr,
                    defaults: defaults, makeTranslator: { _ in spy })
                defer { controller.close() }
                let input: ClipboardInput = isImage ? .image(try png()) : .text("開始\n保留")
                controller.present(input)
                try await eventually { spy.waiting != nil && spy.requests.count == 2 }
                XCTAssertTrue(controller.window.performShortcut(.zoomOut))
                controller.present(input)
                XCTAssertEqual(controller.window.scale, 1)
                XCTAssertTrue(controller.window.performShortcut(.zoomIn))
                let view = controller.window.mirrorView
                if style == .progressive {
                    try await eventually { view.clipboardText().contains("번역 開始") }
                } else {
                    try await Task.sleep(for: .milliseconds(300))
                    XCTAssertEqual(view.clipboardText(), "開始\n保留")
                }
                XCTAssertEqual(controller.state, .processing)
                spy.release()
                try await eventually { controller.state == .completed }
                XCTAssertEqual(spy.requests.count, 2)
                XCTAssertEqual(controller.window.scale, 1.1, accuracy: 0.001)
                XCTAssertEqual(view.clipboardText(), "번역 開始\n번역 保留")
            }
        }
    }

    func testImageNoTextAndFullImageExportUseTheVisiblePage() async throws {
        let spy = ClipboardTranslatorSpy()
        let defaults = try preferences()
        MirrorBackgroundOpacity.save(0.43, to: defaults)
        AppSettings.migrate(in: defaults)
        let controller = ClipboardTranslationCoordinator(screen: try screen(), ocr: ClipboardOCRSpy([]),
            defaults: defaults, makeTranslator: { _ in spy })
        defer { controller.close() }
        controller.present(.image(try png()))
        try await eventually { controller.state == .noText }
        XCTAssertTrue(spy.requests.isEmpty)
        let window = controller.window
        XCTAssertEqual(window.mirrorView.frameSnapshot?.image.width, 920)
        controller.present(.text(String(repeating: "ファイルの設定です。\n", count: 38)))
        try await eventually { controller.state == .completed }
        XCTAssertEqual(window.mirrorView.backgroundOpacity, 0.43, accuracy: 0.001)
        let settings = UserDefaults.standard
        let keys = [ImageSaveSettings.directoryDefaultsKey, ImageSaveSettings.filenameTemplateDefaultsKey]
        let saved = keys.map { settings.object(forKey: $0) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            for (key, value) in zip(keys, saved) { settings.set(value, forKey: key) }
            try? FileManager.default.removeItem(at: directory)
        }
        ImageSaveSettings.save(directoryURL: directory)
        ImageSaveSettings.save(filenameTemplate: "translated")
        XCTAssertTrue(window.performShortcut(.saveImage))
        let translated = try Data(contentsOf: directory.appendingPathComponent("translated.png"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: translated))
        XCTAssertEqual(bitmap.pixelsHigh, window.mirrorView.frameSnapshot?.image.height)
        XCTAssertTrue(window.performShortcut(.overlayOriginalView))
        XCTAssertTrue(window.performShortcut(.saveImage))
        let source = try Data(contentsOf: directory.appendingPathComponent("translated-2.png"))
        XCTAssertNotEqual(source, translated)
    }

    func testInstalledYomiReadsImageInClipboardWindow() async throws {
        let library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/librearview_yomi.dylib")
        guard FileManager.default.fileExists(atPath: library.path) else { throw XCTSkip("Requires the local Yomi library") }
        let defaults = try preferences()
        var preferences = ClipboardTranslationPreferences()
        preferences.ocr.provider = .yomi
        preferences.save(to: defaults)
        let spy = ClipboardTranslatorSpy()
        let controller = ClipboardTranslationCoordinator(screen: try screen(),
            ocr: OCRService(yomi: YomiOCR(libraryURL: library)), defaults: defaults, makeTranslator: { _ in spy })
        defer { controller.close() }
        controller.present(.image(try png()))
        try await eventually(seconds: 10) { controller.state != .processing }
        XCTAssertEqual(controller.state, .completed)
        XCTAssertEqual(controller.window.mirrorView.frameSnapshot?.ocrProvider, .yomi)
        XCTAssertFalse(spy.requests.isEmpty)
    }

    func testDocumentRejectsOversizedInputAndSearchHandlesDenseMatches() async throws {
        XCTAssertThrowsError(try ClipboardTextDocument("日本語" + String(repeating: "\n", count: 1500))) {
            XCTAssertEqual($0 as? ClipboardInputError, .tooLarge)
        }
        let source = String(repeating: "日本語", count: 1_500)
        let document = try ClipboardTextDocument(source)
        let pages = try await document.render(translations: [:], frameID: 1)
        let view = NativeTranslationMirrorView(frame: CGRect(origin: .zero, size: pages.size))
        view.setRenderingActive(true)
        view.frameSnapshot = pages.original
        var matches = 0
        view.onSearchCountChange = { count, error in matches = count; XCTAssertNil(error) }
        view.setSearch(query: ".", caseSensitive: false, regex: true)
        XCTAssertEqual(matches, source.count)
        view.setSearch(query: "日本", caseSensitive: false, regex: false)
        XCTAssertEqual(matches, 1500)
    }
}
#endif
