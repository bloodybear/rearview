import AppKit
import AVKit

struct WhatsNewItem: Decodable {
    let title: String
    let body: String
    let videoAsset: String?

    func releaseVideoURL(version: String) -> URL? {
        guard let videoAsset,
              videoAsset.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\.mp4\z"#,
                               options: .regularExpression) != nil,
              version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#,
                            options: .regularExpression) != nil else { return nil }
        return URL(string: "https://github.com/bloodybear/rearview/releases/download/v\(version)/\(videoAsset)")
    }
}

enum WhatsNew {
    private static let displayedVersionsKey = "whatsNew.displayedVersions"

    static func hasDisplayed(_ version: String, in defaults: UserDefaults) -> Bool {
        defaults.stringArray(forKey: displayedVersionsKey)?.contains(version) == true
    }

    static func markDisplayed(_ version: String, in defaults: UserDefaults) {
        guard !hasDisplayed(version, in: defaults) else { return }
        let versions = defaults.stringArray(forKey: displayedVersionsKey) ?? []
        defaults.set(versions + [version], forKey: displayedVersionsKey)
    }

    static func load(language: AppDisplayLanguage) -> [WhatsNewItem] {
        guard let url = Bundle.main.url(forResource: "whats-new", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let content = try? JSONDecoder().decode([String: [WhatsNewItem]].self, from: data)
        else { return [] }
        return content[language.rawValue] ?? []
    }
}

@MainActor
final class WhatsNewWindow: NSWindowController, NSWindowDelegate {
    private var videos: [Video] = []

    private final class DocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private struct Video {
        let view: AVPlayerView
        let player: AVQueuePlayer
        let looper: AVPlayerLooper
        let observation: NSKeyValueObservation
    }

    init(version: String, items: [WhatsNewItem], preview: Bool) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 550),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = L10n.format("Rearview %@의 새로운 기능", version)
        window.delegate = self
        window.center()

        let content = NSView()
        window.contentView = content
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        for item in items {
            let title = NSTextField(wrappingLabelWithString: item.title)
            title.font = .systemFont(ofSize: 17, weight: .semibold)
            let body = NSTextField(wrappingLabelWithString: item.body)
            body.font = .systemFont(ofSize: 14)
            stack.addArrangedSubview(title)
            stack.addArrangedSubview(body)
            for label in [title, body] {
                label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            if preview {
#if !LST_EXCLUDE_DEBUG_FEATURES
                if let asset = item.videoAsset,
                   let url = Bundle.main.url(forResource: asset, withExtension: nil,
                                             subdirectory: "WhatsNewVideos") {
                    addVideo(url, to: stack)
                }
#endif
            } else if let url = item.releaseVideoURL(version: version) {
                addVideo(url, to: stack)
            }
        }

        let document = DocumentView()
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)

        let close = NSButton(title: L10n.text("닫기"), target: self, action: #selector(closeWindow))
        close.keyEquivalent = "\r"
        close.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(close)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: close.topAnchor, constant: -12),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func present() -> Bool {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        return window?.isVisible == true
    }

    private func addVideo(_ url: URL, to stack: NSStackView) {
        let item = AVPlayerItem(url: url)
        let player = AVQueuePlayer()
        player.isMuted = true
        let looper = AVPlayerLooper(player: player, templateItem: item)
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        view.isHidden = true
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let height = view.heightAnchor.constraint(equalTo: view.widthAnchor, multiplier: 9.0 / 16)
        height.priority = .defaultHigh
        height.isActive = true

        let observation = view.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
            let ready = change.newValue == true
            Task { @MainActor [weak view] in
                view?.isHidden = !ready
            }
        }
        videos.append(Video(view: view, player: player, looper: looper, observation: observation))
        player.play()
    }

    @objc private func closeWindow() { close() }

    func windowWillClose(_ notification: Notification) {
        for video in videos {
            video.observation.invalidate()
            video.player.pause()
            video.looper.disableLooping()
            video.player.removeAllItems()
            video.view.player = nil
        }
        videos.removeAll()
    }
}
