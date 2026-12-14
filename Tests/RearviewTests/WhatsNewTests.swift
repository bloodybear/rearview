import Foundation
import Testing
@testable import Rearview

struct WhatsNewTests {
    private func withAnnouncement(_ test: (Bundle, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bundle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("whats-new.json")
        let json = #"{"ko":[{"title":"제목","body":"설명"}],"ja":[]}"#
        try Data(json.utf8).write(to: file)
        let bundle = try #require(Bundle(url: directory))
        try test(bundle, file)
    }

    @Test func announcementRequiresAnInstalledVersionAndLocalizedContent() throws {
        let version = "26.11.0"
        try withAnnouncement { bundle, file in
            let announcement = try #require(WhatsNew.load(version: version, language: .korean, bundle: bundle))
            #expect(announcement.version == version)
            #expect(announcement.items.map(\.title) == ["제목"])
            #expect(WhatsNew.load(version: nil, language: .korean, bundle: bundle) == nil)
            #expect(WhatsNew.load(version: "", language: .korean, bundle: bundle) == nil)
            #expect(WhatsNew.load(version: version, language: .english, bundle: bundle) == nil)
            #expect(WhatsNew.load(version: version, language: .japanese, bundle: bundle) == nil)
            try Data("invalid".utf8).write(to: file)
            #expect(WhatsNew.load(version: version, language: .korean, bundle: bundle) == nil)
            try FileManager.default.removeItem(at: file)
            #expect(WhatsNew.load(version: version, language: .korean, bundle: bundle) == nil)
        }
    }

    @Test func onlySuccessfulAutomaticPresentationConsumesTheOncePerVersionNotice() throws {
        let suite = "WhatsNewTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppDisplayLanguage.korean.save(to: defaults)
        let version = "26.11.0"
        try withAnnouncement { bundle, _ in
            WhatsNew.presentOnLaunch(version: version, in: defaults, bundle: bundle) { _ in false }
            #expect(!WhatsNew.hasDisplayed(version, in: defaults))
            var automaticCount = 0
            for _ in 0..<2 {
                WhatsNew.presentOnLaunch(version: version, in: defaults, bundle: bundle) { _ in
                    automaticCount += 1
                    return true
                }
                #expect(WhatsNew.hasDisplayed(version, in: defaults))
                #expect(WhatsNew.load(version: version, language: .korean, bundle: bundle) != nil)
            }
            #expect(automaticCount == 1)
        }
    }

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
