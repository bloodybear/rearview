import CoreGraphics
import Foundation
import NotionAXCore

/// Converts the scroll correction viewport and exclusions to rendering pixels.
enum AXScrollCorrectionRegion {
    struct Region {
        let viewport: CGRect
        let exclusions: [CGRect]

        init(viewport: CGRect, exclusions: [CGRect] = []) {
            self.viewport = viewport
            self.exclusions = exclusions
        }

        init(_ geometry: AXScrollGeometry, selection: CGRect, size: CGSize) {
            let sx = size.width / selection.width, sy = size.height / selection.height
            func pixels(_ rect: CGRect) -> CGRect {
                CGRect(x: (rect.minX - selection.minX) * sx, y: (selection.maxY - rect.maxY) * sy,
                       width: rect.width * sx, height: rect.height * sy)
            }
            self.init(viewport: pixels(geometry.viewport), exclusions: geometry.exclusions.map(pixels))
        }

    }
}
