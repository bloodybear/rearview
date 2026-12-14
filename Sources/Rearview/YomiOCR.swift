import AppKit
import Darwin

/// Snapshot taken when work is scheduled; never consult preferences midway through a request.
struct OCRRequestContext: Sendable, Equatable {
    let choice: OCRProviderChoice
    var provider: OCRProvider
    var minimumConfidence: Float
    var recognitionLanguageChoice: OCRRecognitionLanguageChoice
    var captureScale: Double
    init(provider: OCRProvider, captureScale: Double, minimumConfidence: Float,
         recognitionLanguageChoice: OCRRecognitionLanguageChoice) {
        choice = OCRProfile.standalone(provider).choice
        self.provider = provider
        self.captureScale = captureScale
        self.minimumConfidence = minimumConfidence
        self.recognitionLanguageChoice = recognitionLanguageChoice
    }
    init(provider: OCRProvider? = nil, captureScale: Double = 1) {
        self.init(profile: provider.map(OCRProfile.standalone) ?? .active(), captureScale: captureScale)
    }
    init(profile: OCRProfile, captureScale: Double = 1, defaults: UserDefaults = .standard) {
        choice = profile.choice
        provider = profile.provider
        self.captureScale = captureScale
        recognitionLanguageChoice = profile.language(in: defaults)
        minimumConfidence = profile.confidence(in: defaults)
    }
    var cacheIdentity: String { "\(choice.rawValue):\(provider.rawValue):\(provider == .yomi ? YomiOCR.modelVersion : "vision"):confidence=\(minimumConfidence):scale=\(captureScale):languages=\(recognitionLanguageChoice.rawValue)" }
}

struct YomiOCRResult: Codable, Sendable {
    struct Point: Codable, Sendable, Equatable { let X: Int; let Y: Int }
    struct Box: Codable, Sendable, Equatable {
        let Min: Point; let Max: Point
        func normalized(width: Double, height: Double) -> CGRect {
            CGRect(x: Double(Min.X)/width, y: 1-Double(Max.Y)/height,
                   width: Double(Max.X-Min.X)/width, height: Double(Max.Y-Min.Y)/height)
        }
    }
    struct Word: Codable, Sendable, Equatable { let Text: String; let Box: Box; let Chars: [Box]; let Confidence: Float }
    struct Line: Codable, Sendable, Equatable {
        let Box: Box
        let Words: [Word]
        /// Upstream Line.Box is the padded detector crop. Word.Box has the
        /// detector's fitted ink height, but its horizontal edges come from CTC
        /// alignment. Keep the full detected width for masking; use ink height
        /// for font sizing rather than treating vertical crop padding as text.
        var textBox: YomiOCRResult.Box {
            guard let first = Words.first else { return Box }
            let initial = YomiOCRResult.Box(Min: Point(X: Box.Min.X, Y: first.Box.Min.Y),
                Max: Point(X: Box.Max.X, Y: first.Box.Max.Y))
            return Words.dropFirst().reduce(initial) { bounds, word in
                YomiOCRResult.Box(
                    Min: Point(X: Box.Min.X, Y: min(bounds.Min.Y, word.Box.Min.Y)),
                    Max: Point(X: Box.Max.X, Y: max(bounds.Max.Y, word.Box.Max.Y)))
            }
        }
    }
    let lines: [Line]?
    let error: String?
    let model_ms: Double
    let read_ms: Double
}

/// Serializes page calls; Go parallelizes lines with exactly four workers.
/// A Go runtime must remain loaded for the life of the process.
final class YomiOCR: @unchecked Sendable {
    static let modelVersion = "cjk-580eb0274bbcbca7ce1b8997f6fcb6cef1994d95"
    static let shared = YomiOCR()
    private let queue = DispatchQueue(label: "Rearview.yomi", qos: .userInitiated)
    private var bridge: Bridge?
    private let libraryURL: URL?
    init(libraryURL: URL? = nil) { self.libraryURL = libraryURL }
    private final class Bridge: @unchecked Sendable {
        typealias New = @convention(c) () -> UInt64
        typealias Token = @convention(c) (UInt64) -> Void
        typealias Read = @convention(c) (UInt64, UnsafeMutableRawPointer?, Int32, Int32, Int32, Double) -> UnsafeMutablePointer<CChar>?
        typealias Free = @convention(c) (UnsafeMutableRawPointer?) -> Void
        let handle: UnsafeMutableRawPointer
        let new: New; let cancel: Token; let release: Token; let read: Read; let free: Free
        init(libraryURL: URL?) throws {
            let path: String
            if let libraryURL { path = libraryURL.path }
            else if Bundle.main.bundleURL.pathExtension == "app" {
                path = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/librearview_yomi.dylib").path
            } else {
                // swift build/test binaries: a sibling artifact built by scripts/build_yomi.sh.
                path = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
                    .appendingPathComponent("librearview_yomi.dylib").path
            }
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                throw NSError(domain: "YomiOCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Yomi OCR 라이브러리를 불러올 수 없습니다: \(String(cString: dlerror()))"])
            }
            self.handle = handle
            func symbol<T>(_ name: String, _: T.Type) throws -> T {
                guard let p = dlsym(handle, name) else { throw NSError(domain: "YomiOCR", code: 2, userInfo: [NSLocalizedDescriptionKey: "Yomi OCR bridge symbol missing: \(name)"]) }
                return unsafeBitCast(p, to: T.self)
            }
            new = try symbol("RearviewYomiNewRequest", New.self)
            cancel = try symbol("RearviewYomiCancel", Token.self)
            release = try symbol("RearviewYomiRelease", Token.self)
            read = try symbol("RearviewYomiReadRequest", Read.self)
            free = try symbol("RearviewYomiFree", Free.self)
        }
    }
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var request: (Bridge, UInt64)?
        func cancel() { lock.withLock { cancelled = true; if let (b,id) = request { b.cancel(id) } } }
        func check() throws { try lock.withLock { if cancelled { throw CancellationError() } } }
        func start(_ b: Bridge) throws -> UInt64 {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                let id = b.new(); request = (b,id); return id
            }
        }
        func finish() { lock.withLock { if let (b,id) = request { b.release(id) }; request = nil } }
    }
    func recognize(_ image: CGImage, scale: Double) async throws -> YomiOCRResult {
        let cancellation = Cancellation()
        do { return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: YomiOCRResult = try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        try cancellation.check()
                        let b: Bridge
                        if let bridge { b = bridge } else { b = try Bridge(libraryURL: libraryURL); bridge = b }
                        let id = try cancellation.start(b)
                        defer { cancellation.finish() }
                        let width=image.width, height=image.height
                        guard width > 0, height > 0, width < Int(Int32.max)/4,
                              height < Int(Int32.max), width <= Int.max/4/height,
                              scale.isFinite, scale >= 1 else { throw CocoaError(.coderInvalidValue) }
                        var bytes = [UInt8](repeating:0,count:width*height*4)
                        let result = try bytes.withUnsafeMutableBytes { buffer -> YomiOCRResult in
                            guard let context=CGContext(data:buffer.baseAddress,width:width,height:height,bitsPerComponent:8,
                                bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
                            else { throw CocoaError(.coderInvalidValue) }
                            context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
                            guard let p=b.read(id,buffer.baseAddress,Int32(width),Int32(height),Int32(width*4),scale) else { throw CocoaError(.coderReadCorrupt) }
                            defer { b.free(p) }
                            let result=try JSONDecoder().decode(YomiOCRResult.self,from:Data(bytes:p,count:strlen(p)))
                            if let error=result.error { throw NSError(domain:"YomiOCR",code:3,userInfo:[NSLocalizedDescriptionKey:error]) }
                            return result
                        }
                        continuation.resume(returning:result)
                    } catch { continuation.resume(throwing:error) }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: { cancellation.cancel() }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}
