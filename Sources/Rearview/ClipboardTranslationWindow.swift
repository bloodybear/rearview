import AppKit

private final class ClipboardScrollDocument: NSView {
    override var isFlipped: Bool { true }
}

/// Uses the mirror's titlebar, native rendering and text tools without creating
/// any overlay panels, capture controls, tracking state, or docking preferences.
@MainActor
final class ClipboardTranslationWindow: NSPanel, NSWindowDelegate {
    // The titlebar can collapse to just the window buttons and overflow menu.
    private static let minimumViewport = CGSize(width: 160, height: 60)
    private static let searchViewport = CGSize(width: 460, height: 150)
    let controlBar: OverlayControlBarController
    let mirrorView = NativeTranslationMirrorView()
    let scrollView = NSScrollView()
    let searchBar = MirrorSearchBar()
    private let document = ClipboardScrollDocument()
    private let status = MirrorStatusCapsule()
    private let retry = NSButton()
    private let reveal = MirrorSaveRevealButton()
    private lazy var statusRow = NSStackView(views: [status, retry, reveal])
    private let zoomBadge = MirrorZoomBadge()
    private lazy var accessory = MirrorControlBarAccessoryController(controlBar: controlBar, window: self)
    private var dismissNotice: Task<Void, Never>?
    private var dismissZoom: Task<Void, Never>?
    private var original: MirrorFrame?
    private var result: MirrorFrame?
    private var naturalSize = CGSize.zero
    private var fitsWindow = false
    private var hasPlacedWindow = false
    private var selecting = false
    private let defaults: UserDefaults
    private var presentation = ClipboardWindowPreferences()
    private var displayedOptions: ClipboardTranslationOptions?
    private var sessionScale: CGFloat?
    private var sessionSize: CGSize?
    private var requestedSize: CGSize?
    private var autoSizesToContent = true
    private var isText = false
    private var customOpacity: CGFloat?
    private var fontPercent = 100
    private(set) var showsOriginal = false
    private(set) var scale: CGFloat = 1
    var onClose: (() -> Void)?
    var onRetry: (() -> Void)?

    init(screen: NSScreen, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let initial = defaultMirrorContentFrame(selectionSize: CGSize(width: 660, height: 280),
                                                visibleFrame: screen.visibleFrame)
        controlBar = OverlayControlBarController(
            selection: initial, screen: screen, displayMode: .mirror,
            overlayOpacity: AppDefaults.inactiveOverlayOpacity, translationBackgroundOpacity: MirrorBackgroundOpacity.defaultValue,
            controlBarOpacity: AppDefaults.inactiveControlBarOpacity,
            inactiveRegionBorderOpacity: AppDefaults.inactiveRegionBorderOpacity,
            activeControlBarOpacity: AppDefaults.activeControlBarOpacity,
            regionBorderOpacity: AppDefaults.regionBorderOpacity,
            ignoresMouseEvents: false, hosting: .clipboardToolbar
        )
        super.init(contentRect: initial, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        title = L10n.text("클립보드 번역")
        titleVisibility = .hidden
        toolbarStyle = .unifiedCompact
        isFloatingPanel = true
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        level = RegionWindowLevel.cornerInteraction
        preservesContentDuringLiveResize = true
        contentMinSize = Self.minimumViewport
        let toolbar = NSToolbar(identifier: "ClipboardTranslationToolbar")
        toolbar.displayMode = .iconOnly
        self.toolbar = toolbar
        addTitlebarAccessoryViewController(accessory)
        accessory.setEmbedded(true)
        configureContent()
        configureActions()
        delegate = self
        accessory.updateWidth()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    private func configureContent() {
        let root = NSView()
        contentView = root
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        document.addSubview(mirrorView)
        scrollView.documentView = document
        mirrorView.backgroundOpacity = MirrorBackgroundOpacity.defaultValue
        mirrorView.setRenderingActive(true)
        retry.title = L10n.text("다시 시도")
        retry.target = self
        retry.action = #selector(retryTranslation)
        retry.isHidden = true
        let row = statusRow
        row.spacing = 4
        row.alignment = .centerY
        for view in [scrollView, row, searchBar, zoomBadge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            searchBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            searchBar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            searchBar.widthAnchor.constraint(equalToConstant: 440),
            zoomBadge.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            zoomBadge.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12)
        ])
    }

    private func configureActions() {
        controlBar.onOriginalViewToggle = { [weak self] in self?.toggleOriginal() }
        controlBar.onCopyAll = { [weak self] in self?.mirrorView.copyAllText() }
        controlBar.onCopyImage = { [weak self] in
            guard let self, self.mirrorView.copyImage() else { return }
            self.showNotice(L10n.text("이미지 복사됨"))
        }
        controlBar.onSaveImage = { [weak self] in self?.saveImage() }
        controlBar.onSearch = { [weak self] in self?.showSearch() }
        controlBar.onSelectionModeToggle = { [weak self] in
            guard let self else { return }
            self.setSelecting(!self.selecting)
        }
        controlBar.onZoomOut = { [weak self] in self?.zoom(by: 1 / 1.1) }
        controlBar.onZoomIn = { [weak self] in self?.zoom(by: 1.1) }
        controlBar.onZoomActual = { [weak self] in self?.zoom(by: nil) }
        controlBar.onFitWindowToContent = { [weak self] in self?.fit() }
        mirrorView.onSelectionSessionBegin = { [weak self] in self?.setSelecting(true) }
        mirrorView.onSelectionSessionEnd = { [weak self] in self?.setSelecting(false) }
        mirrorView.onCopy = { [weak self] in self?.showNotice(L10n.text("복사됨")) }
        mirrorView.onSearchCountChange = { [weak self] count, error in
            self?.searchBar.countLabel.stringValue = error ?? (count == 0 ? "" : L10n.format("%d개", count))
            self?.searchBar.countLabel.textColor = error == nil ? .secondaryLabelColor : .systemRed
        }
        searchBar.field.isContinuous = true
        for control: NSControl in [searchBar.field, searchBar.caseSensitiveButton, searchBar.regexButton] {
            control.target = self
            control.action = #selector(updateSearch)
        }
        searchBar.closeButton.target = self
        searchBar.closeButton.action = #selector(closeSearch)
        searchBar.field.onEscape = { [weak self] in self?.closeSearch() }
    }

    func owns(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === self || controlBar.ownsTranslationSessionWindow(window)
            || accessory.ownsTranslationSessionWindow(window)
    }

    func performShortcut(_ action: ToolbarShortcutAction, isRepeat: Bool = false) -> Bool {
        if isRepeat, action != .zoomIn, action != .zoomOut { return true }
        switch action {
        case .stopTranslation: close()
        case .translationDirection:
            let direction = displayedOptions?.direction ?? AppDefaults.translationDirection
            controlBar.onTranslationDirectionChange?(direction.toggled)
        case .translateEnglish: controlBar.onEnglishTranslationToggle?()
        case .protectNonSourceText: controlBar.onNonSourceTextProtectionToggle?()
        case .overlayOriginalView:
            guard !(firstResponder is NSTextView) else { return false }
            toggleOriginal()
        case .selectAll, .copySelection, .copyAndClearSelection:
            guard (firstResponder as? NSTextView)?.isEditable != true else { return false }
            if action == .selectAll { mirrorView.selectAll(nil) }
            if action == .copySelection { mirrorView.copy(nil) }
            if action == .copyAndClearSelection { mirrorView.copyAndClearSelection() }
        case .copyAll: controlBar.onCopyAll?()
        case .copyImage: controlBar.onCopyImage?()
        case .saveImage: saveImage()
        case .search: showSearch()
        case .selectionMode: setSelecting(!selecting)
        case .zoomOut: controlBar.onZoomOut?()
        case .zoomIn: controlBar.onZoomIn?()
        case .zoomActual: controlBar.onZoomActual?()
        case .fitWindowToContent: fit()
        default: return false
        }
        return true
    }

    func apply(_ value: ClipboardTranslationPreferences, reset: Bool = false) {
        if reset {
            sessionScale = nil
            sessionSize = nil
        }
        // Start remembering manual changes immediately, without resizing the
        // current page. Only the next command applies the initial layout.
        presentation = value.window
        if displayedOptions != value.options {
            displayedOptions = value.options
            controlBar.setTranslationDirection(value.options.direction)
            controlBar.setIncludesEnglish(value.options.includesEnglish)
            controlBar.setProtectsNonSourceText(value.options.protectsNonSourceText)
        }
        customOpacity = value.opacity
        fontPercent = value.ocr.active.fontPercent
        applyAppearance()
    }

    private func applyAppearance() {
        let opacity = customOpacity ?? (isText ? 1 : MirrorBackgroundOpacity.defaultValue)
        mirrorView.backgroundOpacity = opacity
        mirrorView.fontCorrectionOverride = isText ? 100 : fontPercent
        controlBar.setTranslationBackgroundOpacity(opacity)
    }

    func activate() {
        Self.inputNotice?.orderOut(nil)
        Self.inputNotice = nil
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    /// Sample the two independent policies only on an explicit command. A
    /// result, a retry or an edit to the translation options is not a command.
    func beginInput(reusingCurrent: Bool = false, presentation: ClipboardWindowPreferences = .init()) {
        dismissZoom?.cancel()
        zoomBadge.hide()
        closeSearch()
        self.presentation = presentation
        fitsWindow = presentation.zoom == .fit
        switch presentation.zoom {
        case .fixed: scale = CGFloat(presentation.percent) / 100
        case .fit: scale = 1
        case .session: scale = sessionScale ?? 1
        case .remember:
            let saved = defaults.double(forKey: ClipboardTranslationPreferences.scaleKey)
            scale = (0.05...16).contains(saved) ? saved : 1
        }
        switch presentation.size {
        case .content: requestedSize = nil
        case .session: requestedSize = sessionSize
        case .remember:
            requestedSize = nil
            if let size = defaults.array(forKey: ClipboardTranslationPreferences.sizeKey) as? [Double],
               size.count == 2, size.allSatisfy({ $0.isFinite && $0 > 0 }) {
                requestedSize = CGSize(width: size[0], height: size[1])
            }
        }
        autoSizesToContent = requestedSize == nil
        if reusingCurrent {
            if original != nil { sizeForInput() }
            return
        }
        original = nil
        result = nil
        naturalSize = .zero
        showsOriginal = false
        controlBar.setOriginalView(false)
        setSelecting(false)
        searchBar.field.stringValue = ""
        mirrorView.frameSnapshot = nil
        controlBar.setCopyAllEnabled(false)
        controlBar.setCopyImageEnabled(false)
        showProgress(.preparing)
    }

    func display(original: MirrorFrame, result: MirrorFrame, textSize: CGSize? = nil) {
        let firstPage = self.original == nil
        self.original = original
        self.result = result
        let pixels = CGSize(width: original.image.width, height: original.image.height)
        let previousSize = naturalSize
        naturalSize = textSize ?? mirrorNativeContentSize(imagePixelSize: pixels, backingScale: backingScaleFactor)
        if firstPage {
            isText = textSize != nil
            applyAppearance()
            sizeForInput()
        } else if previousSize != naturalSize {
            // A longer translation can add rows without resetting the user's zoom or scroll.
            let viewport = scrollView.contentSize
            let height = scaledContent(at: fitsWindow ? 1 : scale).height
            if isText, autoSizesToContent, !inLiveResize, height > viewport.height {
                resize(to: CGSize(width: viewport.width, height: height))
            }
            updateDocument()
        }
        displayCurrentPage()
    }

    private func displayCurrentPage() {
        guard let page = showsOriginal ? original : result else { return }
        setSelecting(false)
        mirrorView.frameSnapshot = page
        controlBar.setCopyAllEnabled(!page.translatedItems.isEmpty)
        controlBar.setCopyImageEnabled(true)
        if !searchBar.isHidden { updateSearch() }
    }

    private func toggleOriginal() {
        guard original != nil else { return }
        showsOriginal.toggle()
        controlBar.setOriginalView(showsOriginal)
        displayCurrentPage()
    }

    private func scaledContent(at scale: CGFloat) -> CGSize {
        // A percentage such as 135% can put an integral edge one floating-point
        // step above its target. Keep the window and scroll document in sync.
        func scaled(_ length: CGFloat) -> CGFloat {
            let value = length * scale
            let rounded = value.rounded()
            return abs(value - rounded) <= value.ulp ? rounded : value
        }
        return CGSize(width: scaled(naturalSize.width), height: scaled(naturalSize.height))
    }

    private func sizeForInput() {
        let content = scaledContent(at: fitsWindow ? 1 : scale)
        if !inLiveResize {
            resize(to: requestedSize ?? content, centered: !hasPlacedWindow)
        }
        hasPlacedWindow = true
        updateDocument(reset: true)
    }

    private func resize(to size: CGSize, centered: Bool = false) {
        guard let screen else { return }
        let size = CGSize(width: max(size.width, contentMinSize.width), height: max(size.height, contentMinSize.height))
        var target = frameRect(forContentRect: CGRect(origin: .zero, size: size))
        let visible = screen.visibleFrame
        target.size.width = min(ceil(target.width), visible.width)
        target.size.height = min(ceil(target.height), visible.height)
        target.origin = centered
            ? CGPoint(x: (visible.midX - target.width / 2).rounded(), y: (visible.midY - target.height / 2).rounded())
            : CGPoint(x: frame.minX, y: frame.maxY - target.height)
        target.origin.x = max(visible.minX, min(target.minX, visible.maxX - target.width))
        target.origin.y = max(visible.minY, min(target.minY, visible.maxY - target.height))
        setFrame(target, display: true)
        contentView?.layoutSubtreeIfNeeded()
    }

    private func updateDocument(reset: Bool = false) {
        let viewport = scrollView.contentSize
        guard naturalSize.width > 0, viewport.width > 0, viewport.height > 0 else { return }
        if fitsWindow {
            scale = min(viewport.width / naturalSize.width, viewport.height / naturalSize.height)
            // The minimum titlebar width should not enlarge a tiny input.
            if autoSizesToContent && !inLiveResize { scale = min(1, scale) }
        }
        let size = scaledContent(at: scale)
        let bounds = CGSize(width: max(viewport.width, size.width), height: max(viewport.height, size.height))
        document.setFrameSize(bounds)
        // Center on a physical pixel even for odd-sized images on Retina displays.
        let backing = backingScaleFactor
        mirrorView.frame = CGRect(x: floor((bounds.width - size.width) * backing / 2) / backing,
                                  y: floor((bounds.height - size.height) * backing / 2) / backing,
                                  width: size.width, height: size.height)
        if reset { scrollView.contentView.scroll(to: .zero) }
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func zoom(by factor: CGFloat?) {
        guard original != nil else { return }
        let clip = scrollView.contentView
        let center = CGPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        let old = mirrorView.frame
        fitsWindow = false
        autoSizesToContent = false
        scale = factor.map { min(16, max(0.05, scale * $0)) } ?? 1
        recordZoom()
        updateDocument()
        let new = mirrorView.frame
        if old.width > 0, old.height > 0 {
            let target = CGPoint(x: new.minX + (center.x - old.minX) * new.width / old.width - clip.bounds.width / 2,
                                 y: new.minY + (center.y - old.minY) * new.height / old.height - clip.bounds.height / 2)
            clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: target, size: clip.bounds.size)).origin)
        }
        zoomBadge.show(percentage: Int((scale * 100).rounded()))
        dismissZoom?.cancel()
        dismissZoom = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.zoomBadge.hide() }
        }
    }

    private func fit() {
        guard naturalSize.width > 0 else { return }
        fitsWindow = true
        autoSizesToContent = false
        let size = mirrorContentFitSize(contentSize: naturalSize, viewportSize: scrollView.contentSize)
        resize(to: size)
        updateDocument(reset: true)
        recordZoom()
    }

    private func recordZoom() {
        sessionScale = min(16, max(0.05, scale))
        if presentation.zoom == .remember {
            defaults.set(sessionScale, forKey: ClipboardTranslationPreferences.scaleKey)
        }
    }

    private func setSelecting(_ value: Bool) {
        selecting = value
        mirrorView.setSelectionModeActive(value)
        controlBar.setSelectionMode(value)
    }

    private func showSearch() {
        contentMinSize = Self.searchViewport
        let viewport = scrollView.contentSize
        if viewport.width < contentMinSize.width || viewport.height < contentMinSize.height {
            resize(to: viewport)
        }
        searchBar.isHidden = false
        makeFirstResponder(searchBar.field)
        searchBar.field.currentEditor()?.selectAll(nil)
        updateSearch()
    }

    @objc private func updateSearch() {
        mirrorView.setSearch(query: searchBar.field.stringValue, caseSensitive: searchBar.caseSensitiveButton.state == .on,
                             regex: searchBar.regexButton.state == .on)
        mirrorView.scrollToFirstSearchMatch()
    }

    @objc private func closeSearch() {
        searchBar.isHidden = true
        contentMinSize = Self.minimumViewport
        mirrorView.clearSearch()
        makeFirstResponder(mirrorView)
    }

    @objc private func retryTranslation() { onRetry?() }

    func windowDidResize(_ notification: Notification) {
        accessory.updateWidth()
        updateDocument()
    }

    // Only explicit resizes establish a remembered viewport. Search, notices,
    // screen constraints and a growing text document can also resize the panel.
    func windowDidEndLiveResize(_ notification: Notification) {
        mirrorView.finishLiveResize()
        recordWindowSize()
    }

    override func zoom(_ sender: Any?) {
        super.zoom(sender)
        recordWindowSize()
    }

    private func recordWindowSize() {
        hasPlacedWindow = true
        autoSizesToContent = false
        let size = contentRect(forFrameRect: frame).size
        // Decoding an image or laying out text can finish after this gesture.
        requestedSize = size
        sessionSize = size
        if presentation.size == .remember {
            defaults.set([Double(size.width), Double(size.height)], forKey: ClipboardTranslationPreferences.sizeKey)
        }
        updateDocument()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard !isText, let image = original?.image else { return }
        naturalSize = mirrorNativeContentSize(imagePixelSize: CGSize(width: image.width, height: image.height),
                                              backingScale: backingScaleFactor)
        updateDocument()
    }

    func windowWillClose(_ notification: Notification) {
        dismissNotice?.cancel()
        dismissZoom?.cancel()
        controlBar.setSessionActive(false)
        controlBar.closeForSessionStop()
        mirrorView.resetForSession()
        original = nil
        result = nil
        onClose?()
    }

    func refreshLocalization() {
        title = L10n.text("클립보드 번역")
        controlBar.refreshLocalization()
        searchBar.refreshLocalization()
        retry.title = L10n.text("다시 시도")
    }

    private func saveImage() {
        guard let image = mirrorView.compositedImage() else { return }
        do {
            let url = try ImageSaveService.save(image: image, directory: ImageSaveSettings.directoryURL(),
                                               filenameTemplate: ImageSaveSettings.filenameTemplate())
            showNotice(L10n.format("저장됨 · %@", url.lastPathComponent), saved: url)
        } catch {
            showNotice(L10n.format("이미지 저장 실패: %@", error.localizedDescription), warning: true)
        }
    }

    private var progress: MirrorProcessingStatus?
    private var retryMessage: String?

    func showProgress(_ value: MirrorProcessingStatus?) {
        dismissNotice?.cancel()
        progress = value
        retryMessage = nil
        retry.isHidden = true
        reveal.isHidden = true
        if let value { status.show(value) } else { status.hide(animated: false) }
    }

    func showFailure(_ message: String) {
        showProgress(nil)
        retryMessage = message
        status.show(title: message, symbol: "exclamationmark.circle.fill", warning: true)
        retry.isHidden = false
        makeRoomForStatusIfClipped()
    }

    private func makeRoomForStatusIfClipped() {
        guard let contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        guard !contentView.bounds.contains(statusRow.frame) else { return }
        let size = statusRow.fittingSize
        resize(to: CGSize(width: max(contentView.bounds.width, size.width + 24),
                          height: max(contentView.bounds.height, size.height + 24)))
    }

    func showNotice(_ text: String, warning: Bool = false, saved: URL? = nil) {
        dismissNotice?.cancel()
        retry.isHidden = true
        reveal.isHidden = saved == nil
        reveal.onReveal = { if let saved { NSWorkspace.shared.activateFileViewerSelecting([saved]) } }
        status.show(title: text, symbol: warning ? "exclamationmark.circle.fill" : "checkmark.circle.fill", warning: warning)
        makeRoomForStatusIfClipped()
        dismissNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(warning || saved != nil ? 4 : 1.2))
            guard let self, !Task.isCancelled else { return }
            if let retryMessage = self.retryMessage { self.showFailure(retryMessage) }
            else { self.showProgress(self.progress) }
        }
    }

    private static var inputNotice: NSPanel?
    static func showInputError(_ message: String) {
        inputNotice?.orderOut(nil)
        let capsule = MirrorStatusCapsule()
        capsule.show(title: message, symbol: "exclamationmark.circle.fill", warning: true)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: capsule.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = capsule
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.center()
        panel.orderFrontRegardless()
        inputNotice = panel
        Task { [weak panel] in
            try? await Task.sleep(for: .seconds(3))
            guard let panel, panel === inputNotice else { return }
            panel.orderOut(nil)
            inputNotice = nil
        }
    }
}
