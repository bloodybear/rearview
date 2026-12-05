#if !LST_EXCLUDE_DEBUG_FEATURES
import AppKit

/// Normal document window, 1200 x 800 points at 2x; about 1,000 visible
/// Japanese characters. Images and measurements belong under .local only.
enum OCRScrollFixture {
    static let size = CGSize(width: 2400, height: 1600)
    static let body = CGRect(x: 360, y: 128, width: 2040, height: 1472)
    static let sentences = ["設定を保存して次のページに進みます。", "変更内容を確認して作業を続けてください。",
        "この資料では主要な機能と使い方を説明します。", "表示された結果は担当者が確認します。",
        "項目ごとの状態と更新日時を記録しています。", "関連する情報は次の節にまとめています。",
        "必要な場合は条件を変更して再実行します。", "詳細については添付の資料を参照してください。"]

    static func image(offset: Int, fixed: Bool = true, repeated: Bool = false, changed: Bool = false,
                      horizontal: Int = 0) -> CGImage {
        let w = Int(size.width), h = Int(size.height)
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(NSColor.white.cgColor); context.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        func text(_ value: String, _ x: CGFloat, _ y: CGFloat, font: CGFloat = 28) {
            (value as NSString).draw(at: CGPoint(x: x, y: size.height-y-font-6), withAttributes: [
                .font: NSFont.systemFont(ofSize: font), .foregroundColor: NSColor.black])
        }
        let viewport = fixed ? body : CGRect(origin: .zero, size: size)
        context.saveGState()
        context.clip(to: CGRect(x: viewport.minX, y: size.height-viewport.maxY, width: viewport.width, height: viewport.height))
        for row in 0..<100 {
            let y = viewport.minY + 24 + CGFloat(row * 60 - offset)
            for column in 0..<2 {
                let index = (row * 7 + column * 3) % sentences.count
                let value = repeated ? sentences[0] : "\(row + 1). " + sentences[index]
                text(changed && row == 9 && column == 0 ? "変更された項目について確認します。" : value,
                    viewport.minX + 40 + CGFloat(column * 980 + horizontal), y)
            }
        }
        context.restoreGState()
        if fixed {
            context.setFillColor(NSColor(white: 0.94, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 360, height: size.height))
            context.fill(CGRect(x: 0, y: size.height-128, width: size.width, height: 128))
            text("資料の一覧", 32, 24, font: 36)
            for i in 0..<12 { text("項目 \(i + 1)", 32, CGFloat(160 + i*80)) }
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }
}
#endif
