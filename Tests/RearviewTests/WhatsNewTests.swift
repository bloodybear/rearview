import Foundation
import Testing
@testable import Rearview

struct WhatsNewTests {
    @Test func displayedVersionsSurviveReopeningOlderVersions() throws {
        let suite = "WhatsNewTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!WhatsNew.hasDisplayed("26.11.0", in: defaults))
        WhatsNew.markDisplayed("26.11.0", in: defaults)
        #expect(!WhatsNew.hasDisplayed("26.11.1", in: defaults))
        WhatsNew.markDisplayed("26.11.1", in: defaults)
        WhatsNew.markDisplayed("26.11.1", in: defaults)
        #expect(WhatsNew.hasDisplayed("26.11.0", in: defaults))
        #expect(WhatsNew.hasDisplayed("26.11.1", in: defaults))
    }

    @Test func mediaUsesTheInstalledVersionAndAReleaseAssetFilename() {
        let base = "https://github.com/bloodybear/rearview/releases/download/v26.11.0/"
        for filename in ["preview.mp4", "preview.png", "preview.jpg", "preview.jpeg", "preview.webp"] {
            let item = WhatsNewItem(title: "Title", body: "Body", mediaAsset: filename)
            #expect(item.mediaAsset?.kind == (filename.hasSuffix(".mp4") ? .video : .image))
            #expect(item.mediaAsset?.releaseURL(version: "26.11.0")?.absoluteString == (filename.hasSuffix(".mp4") ? base + filename : nil))
            #expect(item.mediaAsset?.releaseURL(version: "../other") == nil)
        }
        for filename in ["../other.mp4", "https://example.com/image.png", "preview.svg"] {
            let item = WhatsNewItem(title: "Title", body: "Body", mediaAsset: filename)
            #expect(item.mediaAsset == nil)
        }
    }

    @Test func decodesMediaAssetAndLegacyVideoAsset() throws {
        for (field, filename) in [("mediaAsset", "preview.png"), ("videoAsset", "preview.mp4")] {
            let json = """
                {"title":"Title","body":"Body","\(field)":"\(filename)"}
                """
            let item = try JSONDecoder().decode(WhatsNewItem.self, from: Data(json.utf8))
            #expect(item.mediaAsset?.filename == filename)
        }
    }
}
