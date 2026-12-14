import AppKit

struct AboutAppInfo: Equatable {
    static let missingValue = "—"

    let version: String
    let copyright: String

    init(bundle: Bundle = .main) {
        self.init(
            version: Self.bundleValue("CFBundleShortVersionString", from: bundle),
            copyright: Self.bundleValue("NSHumanReadableCopyright", from: bundle)
        )
    }

    init(version: String?, copyright: String?) {
        self.version = Self.displayValue(version)
        self.copyright = Self.displayValue(copyright)
    }

    private static func bundleValue(_ key: String, from bundle: Bundle) -> String? {
        bundle.object(forInfoDictionaryKey: key) as? String
    }

    private static func displayValue(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return missingValue }
        return value
    }
}

@MainActor
final class AboutWindowController: NSWindowController {
    static let githubURL = URL(string: "https://github.com/bloodybear/rearview")!
    private static let compactSize = NSSize(width: 360, height: 240)

    var onShowWhatsNew: (() -> Void)? {
        didSet {
            let hidden = onShowWhatsNew == nil
            guard whatsNewButton.isHidden != hidden else { return }
            whatsNewButton.isHidden = hidden
            var size = Self.compactSize
            if !hidden { size.height += 42 }
            window?.setContentSize(size)
        }
    }

    private let appInfo: AboutAppInfo
    private var language: AppDisplayLanguage
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let versionLabel = NSTextField(labelWithString: "")
    private lazy var whatsNewButton = NSButton(title: "", target: self, action: #selector(showWhatsNew))
    private let copyrightLabel = NSTextField(labelWithString: "")
    private let githubLink = NSTextField(labelWithString: "")

    init(
        appInfo: AboutAppInfo = AboutAppInfo(),
        language: AppDisplayLanguage = .load()
    ) {
        self.appInfo = appInfo
        self.language = language

        let rootView = NSView(frame: CGRect(origin: .zero, size: Self.compactSize))
        let viewController = NSViewController()
        viewController.view = rootView

        let window = NSWindow(contentViewController: viewController)
        window.title = "Rearview"
        window.styleMask = [.titled, .closable]
        window.setContentSize(Self.compactSize)
        window.isReleasedWhenClosed = false

        super.init(window: window)

        configureView(in: rootView)
        refreshContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshLocalization(language: AppDisplayLanguage = .load()) {
        self.language = language
        refreshContent()
    }

    @objc private func showWhatsNew() {
        onShowWhatsNew?()
    }

    private func configureView(in rootView: NSView) {
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityIdentifier("about-app-icon")

        nameLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        nameLabel.alignment = .center
        nameLabel.setAccessibilityIdentifier("about-app-name")

        versionLabel.font = .systemFont(ofSize: 13)
        versionLabel.alignment = .center
        versionLabel.setAccessibilityIdentifier("about-version")

        whatsNewButton.isHidden = true
        whatsNewButton.setAccessibilityIdentifier("about-whats-new")

        copyrightLabel.font = .systemFont(ofSize: 11)
        copyrightLabel.textColor = .secondaryLabelColor
        copyrightLabel.alignment = .center
        copyrightLabel.setAccessibilityIdentifier("about-copyright")

        githubLink.alignment = .center
        githubLink.isEditable = false
        githubLink.isSelectable = true
        githubLink.allowsEditingTextAttributes = true
        githubLink.usesSingleLineMode = true
        githubLink.lineBreakMode = .byTruncatingMiddle
        githubLink.setAccessibilityIdentifier("about-github-link")

        [iconView, nameLabel, versionLabel, whatsNewButton, copyrightLabel, githubLink].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview($0)
        }

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96),
            iconView.centerXAnchor.constraint(equalTo: rootView.centerXAnchor),
            iconView.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 21),
            nameLabel.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
            nameLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
            nameLabel.heightAnchor.constraint(equalToConstant: 28),
            nameLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 4),
            versionLabel.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
            versionLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
            versionLabel.heightAnchor.constraint(equalToConstant: 18),
            versionLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            whatsNewButton.centerXAnchor.constraint(equalTo: rootView.centerXAnchor),
            whatsNewButton.centerYAnchor.constraint(equalTo: versionLabel.centerYAnchor, constant: 32),
            copyrightLabel.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
            copyrightLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
            copyrightLabel.heightAnchor.constraint(equalToConstant: 18),
            copyrightLabel.bottomAnchor.constraint(equalTo: githubLink.topAnchor, constant: -10),
            githubLink.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
            githubLink.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
            githubLink.heightAnchor.constraint(equalToConstant: 18),
            githubLink.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -21)
        ])
    }

    private func refreshContent() {
        let linkParagraphStyle = NSMutableParagraphStyle()
        linkParagraphStyle.alignment = .center

        nameLabel.stringValue = "Rearview"
        versionLabel.stringValue = L10n.format("버전 %@", appInfo.version, language: language)
        whatsNewButton.title = L10n.text("새로운 기능 보기", language: language)
        copyrightLabel.stringValue = appInfo.copyright
        githubLink.attributedStringValue = NSAttributedString(
            string: Self.githubURL.absoluteString,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .paragraphStyle: linkParagraphStyle,
                .link: Self.githubURL
            ]
        )
        githubLink.toolTip = Self.githubURL.absoluteString
    }
}
