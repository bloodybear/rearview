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
        let video = WhatsNewItem(title: "Title", body: "Body", videoAsset: "mirror-search.mp4")
        #expect(video.releaseVideoURL(version: "26.11.0")?.absoluteString ==
            "https://github.com/bloodybear/rearview/releases/download/v26.11.0/mirror-search.mp4")
        #expect(video.releaseVideoURL(version: "../other") == nil)
        let invalid = WhatsNewItem(title: "Title", body: "Body", videoAsset: "../other.mp4")
        #expect(invalid.releaseVideoURL(version: "26.11.0") == nil)
    }
}
