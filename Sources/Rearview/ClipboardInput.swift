import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ClipboardInputError: LocalizedError {
    case empty, unsupported, tooLarge, unreadable

    var errorDescription: String? {
        switch self {
        case .empty: L10n.text("클립보드가 비어 있습니다.")
        case .unsupported: L10n.text("이미지나 텍스트를 복사한 후 다시 시도하세요.")
        case .tooLarge: L10n.text("내용이 너무 큽니다. 일부만 복사한 후 다시 시도하세요.")
        case .unreadable: L10n.text("클립보드 내용을 읽을 수 없습니다.")
        }
    }
}

/// Read once in response to a user command. Everything after this boundary,
/// including retries and changes of language, works from the retained value.
enum ClipboardInput: Sendable, Equatable {
    case image(Data)
    case text(String)

    @MainActor
    static func read(from pasteboard: NSPasteboard) throws -> Self {
        guard let types = pasteboard.types, !types.isEmpty else { throw ClipboardInputError.empty }
        let imageTypes = types.filter { UTType($0.rawValue)?.conforms(to: .image) == true }
        for type in [.png, .tiff] + imageTypes.filter({ $0 != .png && $0 != .tiff }) where types.contains(type) {
            guard let data = pasteboard.data(forType: type),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0 else { continue }
            return .image(data)
        }
        if let text = pasteboard.string(forType: .string) {
            return try textInput(text)
        }
        if let rtf = pasteboard.data(forType: .rtf),
           let text = NSAttributedString(rtf: rtf, documentAttributes: nil)?.string {
            return try textInput(text)
        }
        throw imageTypes.isEmpty ? ClipboardInputError.unsupported : ClipboardInputError.unreadable
    }

    private static func textInput(_ text: String) throws -> Self {
        guard text.contains(where: { !$0.isWhitespace }) else { throw ClipboardInputError.empty }
        return .text(text)
    }

    @concurrent static func decode(_ data: Data) async throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            throw ClipboardInputError.unreadable
        }
        // Account for the source, mask, glyphs and composite before allocating buffers.
        guard width <= 32_768, height <= 32_768, width * height <= 36_000_000 else {
            throw ClipboardInputError.tooLarge
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ClipboardInputError.unreadable
        }
        return image
    }
}
