import AppKit
import Testing
@testable import Rearview

struct YomiOCRTests {
    @Test func engineSettingsKeepLegacyVisionAndResetBoth() {
        let name = "EngineSettings.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(900, forKey: "realtimeOCRIntervalMilliseconds")
        defaults.set(0.3, forKey: "ocr.filter.minimumConfidence")
        #expect(OCRProviderSettings.load(provider: .vision, from: defaults).minimumIntervalMilliseconds == 900)
        #expect(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds == 250)
        #expect(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumConfidence == 0.1)
        OCRProviderSettings(minimumIntervalMilliseconds: 200, minimumConfidence: 0.7).save(provider: .yomi, to: defaults)
        #expect(OCRProviderSettings.load(provider: .vision, from: defaults).minimumConfidence == 0.3)
        #expect(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds == 200)
        let yomiPolicy = CapturePolicy.load(from: defaults, provider: .yomi)
        #expect(yomiPolicy.realtimeOCRIntervalMilliseconds == 200)
        CapturePolicy(targetFPS: 20, realtimeOCRIntervalMilliseconds: 1500).save(to: defaults, provider: .yomi, includesOCRInterval: false)
        #expect(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds == 200)
        #expect(CapturePolicy.load(from: defaults, provider: .vision).targetFPS == 20)
        CapturePolicy(realtimeOCRIntervalMilliseconds: 700).save(to: defaults, provider: .yomi)
        #expect(OCRProviderSettings.load(provider: .yomi, from: defaults).minimumIntervalMilliseconds == 700)
        #expect(OCRProviderSettings.load(provider: .vision, from: defaults).minimumIntervalMilliseconds == 900)
        AppSettings.reset(to: defaults)
        for provider in OCRProvider.allCases {
            #expect(OCRProviderSettings.load(provider: provider, from: defaults).minimumIntervalMilliseconds == (provider == .yomi ? 250 : 500))
            #expect(CapturePolicy.load(from: defaults, provider: provider).realtimeOCRIntervalMilliseconds == (provider == .yomi ? 250 : 500))
            #expect(OCRProviderSettings.load(provider: provider, from: defaults).minimumConfidence == 0.1)
        }
    }
    @Test func providerDefaultsAndResetRegistration() {
        let name = "YomiOCRTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(OCRProvider.load(from: defaults) == .vision)
        defaults.set("unknown", forKey: OCRProvider.defaultsKey)
        #expect(OCRProvider.load(from: defaults) == .vision)
        OCRProvider.yomi.save(to: defaults)
        #expect(OCRProvider.load(from: defaults) == .yomi)
        OCRProvider.vision.save(to: defaults)
        #expect(OCRProvider.load(from: defaults) == .vision)
        #expect(AppSettings.defaultsKeys.contains(OCRProvider.defaultsKey))
    }
    @Test func roiUsesBottomLeftInputAndTopLeftPixelCrop() {
        #expect(OCRService.yomiPixelCrop(CGRect(x:0.1,y:0.2,width:0.3,height:0.4),imageSize:CGSize(width:1000,height:500)) == CGRect(x:100,y:200,width:300,height:200))
        #expect(OCRService.yomiPixelCrop(CGRect(x:-1,y:0,width:1.5,height:1),imageSize:CGSize(width:100,height:50)) == CGRect(x:0,y:0,width:50,height:50))
        #expect(OCRService.yomiPixelCrop(CGRect(x:2,y:2,width:1,height:1),imageSize:CGSize(width:100,height:50)).isNull)
        #expect(OCRService.yomiPixelCrop(CGRect(x:0,y:0,width:0,height:1),imageSize:CGSize(width:100,height:50)).isNull)
    }
    @Test func nativeCharacterBoxesSurviveMapping() {
        let fragments = [RecognizedTextFragment(text:"あ", normalizedRect:CGRect(x:0.1,y:0.2,width:0.1,height:0.2)),
                         RecognizedTextFragment(text:"い", normalizedRect:CGRect(x:0.2,y:0.2,width:0.3,height:0.2))]
        let geometry = OCRSelectionGeometrySource(fragments: fragments)
        #expect(geometry.fragments() == fragments)
        let mapped = geometry.mapped(to:CGRect(x:100,y:200,width:400,height:200),frameSize:CGSize(width:1000,height:500)).fragments()
        #expect(mapped.map(\.text) == ["あ","い"])
        #expect(abs(mapped[0].normalizedRect.minX-0.14) < 1e-10)
        #expect(abs(mapped[1].normalizedRect.width-0.12) < 1e-10)
    }
    @Test func appTextBoundsUseInkHeightAndKeepDetectedWidth() throws {
        let data = Data(#"{"Box":{"Min":{"X":0,"Y":0},"Max":{"X":100,"Y":40}},"Words":[{"Text":"あ","Confidence":0.9,"Box":{"Min":{"X":10,"Y":12},"Max":{"X":40,"Y":26}},"Chars":[{"Min":{"X":10,"Y":12},"Max":{"X":40,"Y":26}}]},{"Text":"い","Confidence":0.9,"Box":{"Min":{"X":50,"Y":12},"Max":{"X":90,"Y":26}},"Chars":[{"Min":{"X":50,"Y":12},"Max":{"X":90,"Y":26}}]}]}"#.utf8)
        let line = try JSONDecoder().decode(YomiOCRResult.Line.self,from:data)
        #expect(line.Box.Min.X == 0 && line.Box.Max.Y == 40)
        #expect(line.textBox.Min.X == 0 && line.textBox.Min.Y == 12)
        #expect(line.textBox.Max.X == 100 && line.textBox.Max.Y == 26)
        let single = YomiOCRResult.Line(Box: line.Box, Words: [line.Words[0]])
        #expect(single.textBox.Min.X == 0 && single.textBox.Max.X == 100)
        #expect(single.textBox.Min.Y == 12 && single.textBox.Max.Y == 26)
        let preserved = try JSONDecoder().decode(YomiOCRResult.Line.self,from:JSONEncoder().encode(line))
        #expect(preserved == line)
    }

    @Test @MainActor func nativeDiagnosticsKeepEachCallAndErrorsStayStructural() async throws {
        let image = CGContext(data:nil,width:10,height:10,bitsPerComponent:8,bytesPerRow:40,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let recorder = DiagnosticRecorder()
        recorder.begin()
        let id = recorder.startFrame(image:image,frameID:1,receivedAt:0,generation:1,revision:1,task:1,mode:"ocr")!
        let context = DiagnosticFrameContext(recorder,id:id)
        context.recordYomi(.init(lines:nil,error:nil,model_ms:0,read_ms:1))
        context.recordYomi(.init(lines:nil,error:nil,model_ms:0,read_ms:2))
        let native = recorder.snapshot().frames[0].documents.filter { $0.key.hasPrefix("ocr-yomi-native-") }
        #expect(native.count == 2)
        let times = try native.values.map { try JSONDecoder().decode(YomiOCRResult.self,from:$0.encode()).read_ms }.sorted()
        #expect(times == [1,2])
        let path = "/nonexistent/PRIVATE_FILE_PATH_SHOULD_NOT_LEAK.dylib"
        let service = OCRService(yomi:YomiOCR(libraryURL:URL(fileURLWithPath:path)))
        do {
            _ = try await DiagnosticTaskScope.$context.withValue(context) {
                try await service.recognize(image:image,mode:.realtime,context:.init(provider:.yomi,captureScale:2))
            }
            Issue.record("Missing library was accepted")
        } catch { #expect((error as NSError).domain == "YomiOCR") }
        let events = recorder.snapshot().events
        let failure = try #require(events.last { $0.name == "ocr.yomi.failed" })
        #expect(failure.fields["errorDomain"] == "YomiOCR")
        #expect(failure.fields["errorCode"] == "1")
        #expect(failure.fields["error"] == nil)
        #expect(!String(decoding:try JSONEncoder().encode(events),as:UTF8.self).contains(path))
    }

    @Test func cacheSeparatesProviderAndScale() {
        let a = OCRRequestContext(provider:.vision,captureScale:2).cacheIdentity
        let b = OCRRequestContext(provider:.yomi,captureScale:2).cacheIdentity
        let c = OCRRequestContext(provider:.yomi,captureScale:1).cacheIdentity
        #expect(a != b && b != c)
        #expect(b.contains(YomiOCR.modelVersion))
    }
    @Test func missingLibraryIsAnErrorAndCancellationDoesNotLoadIt() async throws {
        let engine = YomiOCR(libraryURL:URL(fileURLWithPath:"/nonexistent/yomi-test.dylib"))
        let image = CGContext(data:nil,width:10,height:10,bitsPerComponent:8,bytesPerRow:40,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        do { _ = try await engine.recognize(image,scale:2); Issue.record("Missing library was accepted") }
        catch { #expect((error as NSError).domain == "YomiOCR") }
        let task = Task { try await engine.recognize(image,scale:2) }
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancellation was ignored") }
        catch { #expect(error is CancellationError) }
    }
}
