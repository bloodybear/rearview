import AppKit
import CoreText

/// Logical paragraphs never contain the soft wraps introduced to fit the window.
struct ClipboardTextDocument: Sendable {
    struct Paragraph: Sendable {
        let indentation: String
        let source: String
        let trailing: String
        let separator: String

        func display(_ translation: String?) -> String {
            indentation + (translation ?? source) + trailing
        }
    }

    let paragraphs: [Paragraph]

    init(_ text: String) throws {
        // Bound the number of objects created even when a paste contains
        // millions of line separators. Never present a silently truncated page.
        let parts = text.split(maxSplits: Self.maximumRows, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard parts.count <= Self.maximumRows else { throw ClipboardInputError.tooLarge }
        paragraphs = parts.map { part in
            let start = part.firstIndex(where: { !$0.isWhitespace }) ?? part.endIndex
            let end = part.lastIndex(where: { !$0.isWhitespace }).map { part.index(after: $0) } ?? start
            return Paragraph(indentation: String(part[..<start]), source: String(part[start..<end]),
                             trailing: String(part[end...]),
                             separator: part.endIndex == text.endIndex ? "" : String(text[part.endIndex]))
        }
    }

    struct Pages: Sendable {
        let original: MirrorFrame
        let result: MirrorFrame
        let size: CGSize
    }

    private struct Line {
        let glyphs: CTLine
        let text: Substring
        let start: Int
    }

    private struct Block {
        let original: [Line]
        let result: [Line]
        let separator: String
        var rowCount: Int { max(1, original.count, result.count) }
    }

    // Work in points and rasterize at Retina resolution when possible. Expand
    // each paragraph for the longer of its two versions instead of shrinking text.
    private static let width: CGFloat = 660
    private static let inset: CGFloat = 24
    private static let lineHeight: CGFloat = 24
    private static let maximumRows = Int((32_768 - 2 * inset) / lineHeight)

    private static func lines(_ text: String, font: CTFont) throws -> [Line] {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        var result: [Line] = []
        var start = 0
        while start < attributed.length {
            try Task.checkCancellation()
            guard result.count < maximumRows else { throw ClipboardInputError.tooLarge }
            let length = CTTypesetterSuggestLineBreak(typesetter, start, width - 2 * inset)
            guard length > 0, let range = Range(NSRange(location: start, length: length), in: text) else {
                throw ClipboardInputError.unreadable
            }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length))
            result.append(Line(glyphs: line, text: text[range], start: start))
            start += length
        }
        return result
    }

    @concurrent func render(translations: [Int: String], frameID: UInt64) async throws -> Pages {
        let font = CTFontCreateUIFontForLanguage(.system, 16, nil)!
        var rows = 0
        let blocks = try paragraphs.enumerated().map { index, paragraph in
            try Task.checkCancellation()
            let original = try Self.lines(paragraph.display(nil), font: font)
            let result = try translations[index].map { try Self.lines(paragraph.display($0), font: font) }
            let block = Block(original: original, result: result ?? original, separator: paragraph.separator)
            rows += block.rowCount
            guard rows <= Self.maximumRows else { throw ClipboardInputError.tooLarge }
            return block
        }
        let size = CGSize(width: Self.width, height: 2 * Self.inset + Self.lineHeight * CGFloat(rows))
        let scale: CGFloat = size.height <= 10_000 ? 2 : 1
        func canvas(_ size: CGSize) throws -> CGContext {
            guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ClipboardInputError.tooLarge }
            context.scaleBy(x: scale, y: scale)
            context.textMatrix = .identity
            return context
        }
        let bounds = CGRect(origin: .zero, size: size)
        let source = try canvas(size)
        source.setFillColor(gray: 1, alpha: 1)
        source.fill(bounds)
        let originalArt = try Self.draw(blocks, in: source, translated: false, size: size, scale: scale)
        guard let image = source.makeImage() else { throw ClipboardInputError.unreadable }
        var original = MirrorFrame(image: image, translatedItems: originalArt.items, frameID: frameID, usesHybridProfile: false)
        original.axArtwork = originalArt
        guard !translations.isEmpty else { return Pages(original: original, result: original, size: size) }
        let glyphs = try canvas(size)
        let art = try Self.draw(blocks, in: glyphs, translated: true, size: size, scale: scale)
        var result = MirrorFrame(image: image, translatedItems: art.items, frameID: frameID, usesHybridProfile: false)
        result.axArtwork = art
        return Pages(original: original, result: result, size: size)
    }

    /// A single logical item keeps literal line separators (including blank lines
    /// and CRLF) in search and copy. Each grapheme has an exact native pixel box.
    private static func draw(_ blocks: [Block], in context: CGContext, translated: Bool,
                             size: CGSize, scale: CGFloat) throws -> AXRenderArtwork {
        let id = UUID()
        var fragments: [NativeMirrorRenderedFragment] = []
        var text = ""
        var offset = 0
        var top = size.height - inset
        var extent = CGRect.null
        context.setFillColor(gray: 0.08, alpha: 1)
        func append(_ value: String, x: CGFloat, width: CGFloat) {
            let rect = CGRect(x: x * scale, y: (top - lineHeight) * scale,
                              width: max(1, width * scale), height: lineHeight * scale)
            extent = extent.union(rect)
            fragments.append(.init(itemID: id, text: value, rect: rect, characterOffset: offset))
            text += value
            offset += value.utf16.count
        }
        for block in blocks {
            try Task.checkCancellation()
            let start = top
            var lastX = inset
            let lines = translated ? block.result : block.original
            for (index, line) in lines.enumerated() {
                top = start - CGFloat(index) * lineHeight
                context.textPosition = CGPoint(x: inset, y: top - 18)
                CTLineDraw(line.glyphs, context)
                var position = line.start
                for character in line.text {
                    let value = String(character)
                    let x = inset + CTLineGetOffsetForStringIndex(line.glyphs, position, nil)
                    position += value.utf16.count
                    lastX = inset + CTLineGetOffsetForStringIndex(line.glyphs, position, nil)
                    append(value, x: min(x, lastX), width: abs(lastX - x))
                }
            }
            if !block.separator.isEmpty { append(block.separator, x: lastX, width: 2) }
            top = start - CGFloat(block.rowCount) * lineHeight
        }
        let rect = CGRect(x: extent.minX / scale / size.width, y: extent.minY / scale / size.height,
                          width: extent.width / scale / size.width, height: extent.height / scale / size.height)
        let item = MirrorItem(id: id, translatedText: text, presentation: translated ? .translated : .selectionOnly,
                              normalizedRect: rect, background: .lightBackground, foreground: .darkText)
        // The whole page has a solid background. Stretch a single white pixel
        // instead of keeping another full-page bitmap for the opacity slider.
        var mask: CGImage?
        var foreground: CGImage?
        if translated {
            guard let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw ClipboardInputError.unreadable }
            pixel.setFillColor(gray: 1, alpha: 1)
            pixel.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            mask = pixel.makeImage()
            foreground = context.makeImage()
            guard mask != nil, foreground != nil else { throw ClipboardInputError.unreadable }
        }
        return AXRenderArtwork(background: mask, text: foreground, debug: nil, items: [item],
                               fragments: fragments, clipRects: [extent], diagnostics: [], elapsed: 0)
    }
}
