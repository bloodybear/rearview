import AppKit
import AVKit

struct WhatsNewItem: Decodable {
    let title: String
    let body: String
    let symbol: String?
    private let assetFilename: String?

    enum MediaKind {
        case image
        case video
    }

    struct MediaAsset {
        let filename: String
        let kind: MediaKind

        func releaseURL(version: String) -> URL? {
            guard kind == .video,
                  version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#,
                                options: .regularExpression) != nil else { return nil }
            return URL(string: "https://github.com/bloodybear/rearview/releases/download/v\(version)/\(filename)")
        }
    }

    var mediaAsset: MediaAsset? {
        guard let assetFilename,
              assetFilename.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\.(mp4|png|jpe?g|webp)\z"#,
                                  options: .regularExpression) != nil else { return nil }
        return MediaAsset(filename: assetFilename, kind: assetFilename.hasSuffix(".mp4") ? .video : .image)
    }

    private enum CodingKeys: String, CodingKey {
        case title, body, symbol, mediaAsset, videoAsset
    }

    init(title: String, body: String, mediaAsset: String? = nil, symbol: String? = nil) {
        self.title = title
        self.body = body
        self.assetFilename = mediaAsset
        self.symbol = symbol
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        body = try values.decode(String.self, forKey: .body)
        symbol = try values.decodeIfPresent(String.self, forKey: .symbol)
        assetFilename = try values.decodeIfPresent(String.self, forKey: .mediaAsset)
            ?? values.decodeIfPresent(String.self, forKey: .videoAsset)
    }
}

struct WhatsNew {
    let version: String
    let items: [WhatsNewItem]

    private static let displayedVersionsKey = "whatsNew.displayedVersions"

    static func hasDisplayed(_ version: String, in defaults: UserDefaults) -> Bool {
        defaults.stringArray(forKey: displayedVersionsKey)?.contains(version) == true
    }

    static func markDisplayed(_ version: String, in defaults: UserDefaults) {
        guard !hasDisplayed(version, in: defaults) else { return }
        let versions = defaults.stringArray(forKey: displayedVersionsKey) ?? []
        defaults.set(versions + [version], forKey: displayedVersionsKey)
    }

    static func presentOnLaunch(
        version: String?, in defaults: UserDefaults, bundle: Bundle = .main,
        present: (Self) -> Bool
    ) {
        guard let version, !hasDisplayed(version, in: defaults),
              let announcement = load(version: version, language: .load(from: defaults), bundle: bundle),
              present(announcement) else { return }
        markDisplayed(version, in: defaults)
    }

    static func load(version: String?, language: AppDisplayLanguage, bundle: Bundle = .main) -> Self? {
        guard let version, !version.isEmpty,
              let url = bundle.url(forResource: "whats-new", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let content = try? JSONDecoder().decode([String: [WhatsNewItem]].self, from: data),
              let items = content[language.rawValue], !items.isEmpty
        else { return nil }
        return Self(version: version, items: items)
    }
}

@MainActor
final class WhatsNewWindow: NSWindowController, NSWindowDelegate {
    private let version: String
    private let items: [WhatsNewItem]
    private var page = 0
    private var video: Video?

    private let scroll = NSScrollView()
    private let artwork = ArtworkView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let pageLabel = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let previous = NSButton()
    private let next = NSButton()

    private final class PagingWindow: NSWindow {
        var handlePagingKey: ((Int) -> Bool)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
               let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
               handlePagingKey?(Int(key)) == true {
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private final class DocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class ArtworkView: NSView {
        var symbolName: String? {
            didSet { needsDisplay = true }
        }

        var mediaImage: NSImage? {
            didSet { needsDisplay = true }
        }

        override func draw(_ dirtyRect: NSRect) {
            let background = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
            let start = NSColor(srgbRed: 0.07, green: 0.13, blue: 0.27, alpha: 1)
            let end = NSColor(srgbRed: 0.25, green: 0.23, blue: 0.52, alpha: 1)
            NSGradient(starting: start, ending: end)?.draw(in: background, angle: 20)

            if let mediaImage, mediaImage.size.width > 0, mediaImage.size.height > 0 {
                let scale = min(bounds.width / mediaImage.size.width, bounds.height / mediaImage.size.height)
                let size = NSSize(width: mediaImage.size.width * scale, height: mediaImage.size.height * scale)
                NSGraphicsContext.saveGraphicsState()
                background.addClip()
                mediaImage.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                           width: size.width, height: size.height))
                NSGraphicsContext.restoreGraphicsState()
                return
            }

            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            for radius: CGFloat in [57, 84, 114] {
                NSColor.white.withAlphaComponent(0.14).setStroke()
                NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                          width: radius * 2, height: radius * 2)).stroke()
            }
            let tile = NSRect(x: center.x - 37, y: center.y - 37, width: 74, height: 74)
            let tilePath = NSBezierPath(roundedRect: tile, xRadius: 21, yRadius: 21)
            NSColor.white.withAlphaComponent(0.13).setFill()
            NSColor.white.withAlphaComponent(0.32).setStroke()
            tilePath.fill()
            tilePath.stroke()

            let configuration = NSImage.SymbolConfiguration(pointSize: 34, weight: .medium)
                .applying(.init(paletteColors: [.white]))
            let image = NSImage(systemSymbolName: symbolName ?? "sparkles", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            if let symbol = image?.withSymbolConfiguration(configuration) {
                let size = symbol.size
                symbol.draw(in: NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                      width: size.width, height: size.height))
            }
        }
    }

    private struct Video {
        let view: AVPlayerView
        let player: AVQueuePlayer
        let looper: AVPlayerLooper
        let observation: NSKeyValueObservation
    }

    init(_ announcement: WhatsNew) {
        version = announcement.version
        items = announcement.items
        let window = PagingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 544),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = L10n.format("Rearview %@의 새로운 기능", version)
        window.contentMinSize = NSSize(width: 436, height: 430)
        window.delegate = self
        window.handlePagingKey = { [weak self] key in
            guard let self else { return false }
            switch key {
            case NSLeftArrowFunctionKey:
                previousPage()
            case NSRightArrowFunctionKey:
                if page + 1 < items.count { nextPage() }
            case 0x0D: // Return
                nextPage()
            default:
                return false
            }
            return true
        }
        configureLayout(in: window)
        showPage()
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    private func configureLayout(in window: NSWindow) {
        let content = NSView()
        window.contentView = content

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 18
        card.borderWidth = 1
        card.borderColor = .separatorColor
        card.fillColor = .controlBackgroundColor
        card.contentViewMargins = .zero
        card.contentView = scroll
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        let document = DocumentView()
        scroll.documentView = document
        let stack = NSStackView(views: [artwork, titleLabel, bodyLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(22, after: artwork)
        document.addSubview(stack)

        titleLabel.font = .systemFont(ofSize: 27, weight: .bold)
        bodyLabel.font = .systemFont(ofSize: 15)
        bodyLabel.textColor = .secondaryLabelColor

        pageLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        pageLabel.textColor = .secondaryLabelColor
        progress.style = .bar
        progress.isIndeterminate = false
        progress.controlSize = .small
        progress.maxValue = Double(items.count)
        progress.setAccessibilityElement(false)

        for button in [previous, next] {
            button.title = ""
            button.bezelStyle = .circular
            button.imagePosition = .imageOnly
            button.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
            button.target = self
        }
        previous.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        previous.setAccessibilityLabel(L10n.text("이전"))
        previous.toolTip = L10n.text("이전")
        previous.action = #selector(previousPage)
        next.action = #selector(nextPage)

        let pagination = NSStackView(views: [progress, pageLabel])
        pagination.orientation = .vertical
        pagination.alignment = .centerX
        pagination.spacing = 4
        let footer = NSStackView(views: [previous, pagination, next])
        footer.alignment = .centerY
        footer.spacing = 14
        content.addSubview(card)
        content.addSubview(footer)

        for view in [card, document, stack, artwork, titleLabel, bodyLabel,
                     pagination, progress, pageLabel, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            card.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            card.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -16),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24),
            artwork.widthAnchor.constraint(equalTo: stack.widthAnchor),
            artwork.heightAnchor.constraint(equalTo: artwork.widthAnchor, multiplier: 9.0 / 16),
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bodyLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            progress.widthAnchor.constraint(equalToConstant: 96),
            previous.widthAnchor.constraint(equalToConstant: 32),
            previous.heightAnchor.constraint(equalToConstant: 32),
            next.widthAnchor.constraint(equalTo: previous.widthAnchor),
            next.heightAnchor.constraint(equalTo: previous.heightAnchor)
        ])
    }

    func present() -> Bool {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nil)
        return window?.isVisible == true
    }

    @objc private func previousPage() {
        guard page > 0 else { return }
        page -= 1
        showPage(announce: true)
    }

    @objc private func nextPage() {
        guard page + 1 < items.count else {
            close()
            return
        }
        page += 1
        showPage(announce: true)
    }

    private func showPage(announce: Bool = false) {
        clearMedia()
        previous.isEnabled = page > 0
        let hasNextPage = page + 1 < items.count
        let nextLabel = L10n.text(hasNextPage ? "다음" : "확인")
        next.image = NSImage(systemSymbolName: hasNextPage ? "chevron.right" : "checkmark",
                             accessibilityDescription: nil)
        next.setAccessibilityLabel(nextLabel)
        next.toolTip = nextLabel
        guard items.indices.contains(page) else { return }
        let item = items[page]
        artwork.symbolName = item.symbol
        titleLabel.stringValue = item.title
        bodyLabel.stringValue = item.body
        pageLabel.stringValue = "\(page + 1) / \(items.count)"
        progress.doubleValue = Double(page + 1)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)

        if let asset = item.mediaAsset {
            switch asset.kind {
            case .image:
                if let url = bundledMediaURL(filename: asset.filename + ".heic") {
                    artwork.mediaImage = NSImage(contentsOf: url)
                }
            case .video:
#if LST_EXCLUDE_DEBUG_FEATURES
                let url = asset.releaseURL(version: version)
#else
                let url = bundledMediaURL(filename: asset.filename)
#endif
                if let url { addVideo(url, to: artwork) }
            }
        }
        if announce, let content = window?.contentView {
            NSAccessibility.post(element: content, notification: .announcementRequested, userInfo: [
                .announcement: "\(pageLabel.stringValue). \(item.title)",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
    }

    private func bundledMediaURL(filename: String) -> URL? {
        Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "WhatsNewMedia")
    }

    private func addVideo(_ url: URL, to container: NSView) {
        let player = AVQueuePlayer()
        player.isMuted = true
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        view.isHidden = true
        view.wantsLayer = true
        view.layer?.cornerRadius = 12
        view.layer?.masksToBounds = true
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)

        let observation = view.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
            let ready = change.newValue == true
            Task { @MainActor [weak view] in
                view?.isHidden = !ready
            }
        }
        video = Video(view: view, player: player, looper: looper, observation: observation)
        player.play()
    }

    private func clearMedia() {
        artwork.mediaImage = nil
        guard let video else { return }
        video.observation.invalidate()
        video.player.pause()
        video.looper.disableLooping()
        video.player.removeAllItems()
        video.view.player = nil
        video.view.removeFromSuperview()
        self.video = nil
    }

    func windowWillClose(_ notification: Notification) {
        clearMedia()
    }
}
