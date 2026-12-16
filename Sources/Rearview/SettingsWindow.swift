import AppKit
import NotionAXCore
import Carbon
import ServiceManagement

private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsRootView: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: SettingsLayoutMetrics.minimumContentHeight)
    }
}

private final class SettingsSidebarButton: NSButton {
    var isCategorySelected = false {
        didSet { needsDisplay = true; needsLayout = true }
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 7
        layer?.backgroundColor = isCategorySelected
            ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor
        contentTintColor = isCategorySelected ? .controlAccentColor : .labelColor
    }
}

// Settings rows use a stable two-column contract. The label column is the
// only flexible part; controls must fit inside the fixed trailing column.
enum SettingsLayoutMetrics {
    static let sidebarWidth: CGFloat = 200
    static let sidebarDividerWidth: CGFloat = 1
    static let minimumWindowSize = CGSize(width: 900, height: 600)
    static let initialWindowSize = CGSize(width: 980, height: 720)
    static let minimumContentHeight: CGFloat = 568
    static let contentHorizontalInset: CGFloat = 24
    static let cardHorizontalInset: CGFloat = 16
    static let rowControlGap: CGFloat = 20
    static let trailingControlColumnWidth: CGFloat = 260
    static let rowVerticalInset: CGFloat = 12
    static let compoundRowVerticalInset: CGFloat = 16
    static let compoundControlSpacing: CGFloat = 8

    static var minimumLabelColumnWidth: CGFloat {
        minimumWindowSize.width
            - sidebarWidth
            - sidebarDividerWidth
            - (contentHorizontalInset * 2)
            - (cardHorizontalInset * 2)
            - rowControlGap
            - trailingControlColumnWidth
    }
}

@MainActor
private final class SettingsWindow: NSWindow {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private struct SettingsPage {
        let identifier: String
        let title: String
        let documentView: SettingsDocumentView
    }
    var onSettingsReset: (() -> Void)?
    var onDebugFeaturesChange: ((Bool) -> Void)?
    var onMirrorBackgroundOpacityChange: ((CGFloat) -> Void)?
    var onDisplayModeChange: ((TranslationDisplayMode) -> Void)?
    var onDisplayLanguageChange: ((AppDisplayLanguage) -> Void)?
    var onExtractionModeChange: ((TextExtractionMode) -> Void)?
    let extractionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    @objc func changeExtractionMode() {
        onExtractionModeChange?(extractionPopup.indexOfSelectedItem == 0 ? .ax : .ocr)
    }
    var onTranslationDirectionChange: ((TranslationDirection) -> Void)?
    var onEnglishTranslationChange: ((Bool) -> Void)?
    var onNonSourceTextProtectionChange: ((Bool) -> Void)?
    var onOverlayOpacityChange: ((CGFloat) -> Void)?
    var onInactiveRegionBorderOpacityChange: ((CGFloat) -> Void)?
    var onOverlayControlBarOpacityChange: ((CGFloat) -> Void)?
    var onActiveOverlayControlBarOpacityChange: ((CGFloat) -> Void)?
    var onOverlayMouseEventIgnoringChange: ((Bool) -> Void)?
    var onRegionBorderOpacityChange: ((CGFloat) -> Void)?
    var onMirrorAlwaysOnTopChange: ((Bool) -> Void)?
    var onMirrorFollowSelectionSizeChange: ((Bool) -> Void)?
    var onTargetApplicationTrackingChange: ((Bool) -> Void)?
    var onLaunchAtLoginChange: ((Bool) -> Bool)?
    var launchAtLoginStatusProvider: (() -> SMAppService.Status)?
    var onMirrorUpdateStyleChange: ((MirrorUpdateStyle) -> Void)?
    var onSelectionHotKeyChange: ((SelectionHotKey) -> Bool)?
    var onImmediateTranslationHotKeyChange: ((ImmediateTranslationHotKey) -> Bool)?
    var onClipboardTranslationHotKeyChange: ((SelectionHotKey) -> Bool)?
    var onMirrorActivationHotKeyChange: ((MirrorActivationHotKey) -> Bool)?
    var onHotKeyRecordingChange: ((Bool) -> Void)?
    var onSelectionHotKeyRemove: (() -> Bool)?
    var onImmediateTranslationHotKeyRemove: (() -> Bool)?
    var onClipboardTranslationHotKeyRemove: (() -> Bool)?
    var onMirrorActivationHotKeyRemove: (() -> Bool)?
    var onToolbarHotKeyChange: ((ToolbarShortcutAction, ToolbarHotKey) -> Bool)?
    var onToolbarHotKeyRemove: ((ToolbarShortcutAction) -> Bool)?
    var onSelectionShortcutChange: ((SelectionShortcutAction, ToolbarHotKey) -> Bool)?
    var onSelectionShortcutRemove: ((SelectionShortcutAction) -> Bool)?
    var onAXCoordinateCorrectionChange: (() -> Void)?
    var onCapturePolicyChange: ((CapturePolicy) -> Void)?
    let ocrProviderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    var onOCRProviderChange: ((OCRProviderChoice) -> Void)?
    var onOCRSettingsChange: ((OCRMode, OCRSettings) -> Void)?
    var onRefinementOCRPolicyChange: ((RefinementOCRPolicy) -> Void)?
#if LST_EXCLUDE_DEBUG_FEATURES
    var updateSettingsProvider: (() -> UpdateSettingsSnapshot)?
    var onAutomaticChecksChange: ((Bool) -> Void)?
    var onAutomaticDownloadsChange: ((Bool) -> Void)?
#endif

    private let debugFeatures = NSSwitch()
    let mirrorBackgroundOpacityField = NSTextField()
    let mirrorBackgroundOpacityStepper = NSStepper()
    let displayModeControl = NSSegmentedControl()
    let displayLanguagePopup = NSPopUpButton()
    let translationDirectionControl = NSSegmentedControl()
    let translateEnglish = NSSwitch()
    let protectNonSourceText = NSSwitch()
    let overlayOpacityField = NSTextField()
    let overlayOpacityStepper = NSStepper()
    let inactiveRegionBorderOpacityField = NSTextField()
    let inactiveRegionBorderOpacityStepper = NSStepper()
    let overlayControlBarOpacityField = NSTextField()
    let overlayControlBarOpacityStepper = NSStepper()
    let activeOverlayControlBarOpacityField = NSTextField()
    let activeOverlayControlBarOpacityStepper = NSStepper()
    let overlayIgnoresMouseEvents = NSSwitch()
    let regionInteractionMode = NSPopUpButton()
    private var regionModifierButtons: [NSButton] = []
    func makeRegionInteractionControl() -> NSView {
        regionInteractionMode.removeAllItems()
        regionInteractionMode.addItems(withTitles: [L10n.text("항상 활성화"), L10n.text("기능키를 누를 때만")])
        regionInteractionMode.target = self
        regionInteractionMode.action = #selector(regionInteractionChanged)
        regionModifierButtons = ["⇧ Shift", "⌃ Control", "⌥ Option", "⌘ Command"].enumerated().map { index, title in
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(regionInteractionChanged))
            button.tag = index
            return button
        }
        updateRegionInteractionControls()
        let firstRow = NSStackView(views: Array(regionModifierButtons.prefix(2)))
        let secondRow = NSStackView(views: Array(regionModifierButtons.suffix(2)))
        firstRow.spacing = 12
        secondRow.spacing = 12
        let keys = NSStackView(views: [firstRow, secondRow])
        keys.orientation = .vertical
        keys.alignment = .leading
        keys.spacing = 6
        return keys
    }
    private func updateRegionInteractionControls() {
        regionInteractionMode.selectItem(at: RegionInteractionPreference.requiresModifiers ? 1 : 0)
        let flags: [NSEvent.ModifierFlags] = [.shift, .control, .option, .command]
        for (index, button) in regionModifierButtons.enumerated() {
            button.state = RegionInteractionPreference.modifiers.contains(flags[index]) ? .on : .off
            button.isEnabled = RegionInteractionPreference.requiresModifiers || OverlayIgnoresMouseEvents.load()
        }
    }
    @objc private func regionInteractionChanged() {
        let flags: [NSEvent.ModifierFlags] = [.shift, .control, .option, .command]
        var selected: NSEvent.ModifierFlags = []
        for button in regionModifierButtons where button.state == .on { selected.formUnion(flags[button.tag]) }
        UserDefaults.standard.set(Int((selected.isEmpty ? NSEvent.ModifierFlags.option : selected).rawValue), forKey: RegionInteractionPreference.modifiersKey)
        UserDefaults.standard.set(regionInteractionMode.indexOfSelectedItem == 1, forKey: RegionInteractionPreference.modeKey)
        updateRegionInteractionControls()
        NotificationCenter.default.post(name: RegionInteractionPreference.changed, object: nil)
    }
    let regionBorderOpacityField = NSTextField()
    let regionBorderOpacityStepper = NSStepper()
    let mirrorAlwaysOnTop = NSSwitch()
    let mirrorFollowSize = NSSwitch()
    let targetApplicationTracking = NSSwitch()
    let launchAtLogin = NSSwitch()
    let mirrorUpdateStylePopup = NSPopUpButton()
    let selectionHotKeyButton = NSButton()
    let immediateTranslationHotKeyButton = NSButton()
    let clipboardTranslationHotKeyButton = NSButton()
    let mirrorActivationHotKeyButton = NSButton()
    let selectionHotKeyRemoveButton = NSButton()
    let immediateTranslationHotKeyRemoveButton = NSButton()
    let clipboardTranslationHotKeyRemoveButton = NSButton()
    let mirrorActivationHotKeyRemoveButton = NSButton()
    private var hotKeyMonitor: Any?
    private var toolbarHotKeyButtons: [ToolbarShortcutAction: NSButton] = [:]
    private var toolbarHotKeyRemoveButtons: [ToolbarShortcutAction: NSButton] = [:]
    private var selectionShortcutButtons: [SelectionShortcutAction: NSButton] = [:]
    private var selectionShortcutRemoveButtons: [SelectionShortcutAction: NSButton] = [:]
    private let performance = RefreshSettingsPane()
    let clipboardSettings: ClipboardSettingsPane
    let previewFont = NSTextField()
    let previewFontStepper = NSStepper()
    let previewConfidence = NSTextField()
    let previewConfidenceStepper = NSStepper()
    var previewSection: NSView?
    private let imageSaveDirectoryField = NSTextField(labelWithString: "")
    private let imageSaveDirectoryButton = NSButton()
    let imageSaveFilenameField = NSTextField()
    private let traceDirectoryField = NSTextField(labelWithString: "")
    private let traceDirectoryButton = NSButton()
    private let traceFilenameField = NSTextField()
    var visionOnlyRows: [NSView] = []
    var strategyRows: [NSView] = []
    var engineInfo: NSTextField?
    var advancedOCRBody: NSView?
    var conditionalSeparators: [(separator: NSView, row: NSView, preceding: [NSView])] = []
    let fontCorrectionField = NSTextField()
    let fontCorrectionStepper = NSStepper()
    var onFontCorrectionChange: (() -> Void)?
    let axCoordinateCorrectionSwitch = NSSwitch()
    let ocrFilterConfidenceField = NSTextField()
    let ocrFilterConfidenceStepper = NSStepper()
    let ocrHeightFields = [OCRMode.realtime: NSTextField(), .refinement: NSTextField()]
    let ocrScaleFields = [OCRMode.realtime: NSTextField(), .refinement: NSTextField()]
    let ocrCorrectionSwitches = [OCRMode.realtime: NSSwitch(), .refinement: NSSwitch()]
    let ocrAutoLanguageSwitches = [OCRMode.realtime: NSSwitch(), .refinement: NSSwitch()]
    let automaticStrategyPopup = NSPopUpButton()
    let manualStrategyPopup = NSPopUpButton()
    let refinementAlwaysRunSwitch = NSSwitch()
    let refinementConfidenceField = NSTextField()
    let recognitionLanguagesPopup = NSPopUpButton()
    let resetButton = NSButton()
#if LST_EXCLUDE_DEBUG_FEATURES
    let automaticChecks = NSSwitch()
    let automaticDownloads = NSSwitch()
#endif
    private weak var settingsScrollView: NSScrollView?
    private var activeDocumentWidthConstraint: NSLayoutConstraint?
    private var settingsPages: [SettingsPage] = []
    private var sidebarButtons: [SettingsSidebarButton] = []
    private var preferenceRowLayoutRecords: [
        (title: String, row: NSStackView, controlColumn: NSView, control: NSView)
    ] = []

    init(clipboardDefaults: UserDefaults = .standard) {
        clipboardSettings = ClipboardSettingsPane(defaults: clipboardDefaults)
        let window = SettingsWindow(
            contentRect: CGRect(
                origin: .zero,
                size: SettingsLayoutMetrics.initialWindowSize
            ),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.title = L10n.text("Rearview 설정")
        window.isReleasedWhenClosed = false
        window.level = RegionWindowLevel.settings
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.minSize = SettingsLayoutMetrics.minimumWindowSize
        super.init(window: window)
        window.onCancel = { [weak self] in self?.close() }
        window.delegate = self
        buildContent()
    }

    required init?(coder: NSCoder) { nil }

    func layoutContractViolationsForSelfTest() -> [String] {
        guard !preferenceRowLayoutRecords.isEmpty else {
            return ["settings preference rows were not built"]
        }
        for index in settingsPages.indices {
            showSettingsCategory(at: index)
            window?.contentView?.layoutSubtreeIfNeeded()
            settingsPages[index].documentView.layoutSubtreeIfNeeded()
        }
        showSettingsCategory(at: 0)

        let tolerance: CGFloat = 0.5
        var violations: [String] = []
        if settingsPages.count != sidebarButtons.count || settingsPages.isEmpty {
            violations.append("settings sidebar/page count mismatch")
        }
        if imageSaveFilenameField.cell?.usesSingleLineMode != true
            || imageSaveFilenameField.cell?.wraps != false
            || imageSaveFilenameField.cell?.isScrollable != true {
            violations.append("image filename field must use single-line horizontal scrolling")
        }
        for record in preferenceRowLayoutRecords {
            record.row.layoutSubtreeIfNeeded()
            let controlColumnFrame = record.row.convert(
                record.controlColumn.bounds, from: record.controlColumn
            )
            let controlFrame = record.row.convert(record.control.bounds, from: record.control)

            if abs(controlColumnFrame.maxX - record.row.bounds.maxX) > tolerance {
                violations.append(
                    "\(record.title): control column is not trailing-aligned "
                        + "(row: \(record.row.bounds), column: \(controlColumnFrame))"
                )
            }
            if controlFrame.minY < record.row.bounds.minY - tolerance
                || controlFrame.maxY > record.row.bounds.maxY + tolerance {
                violations.append(
                    "\(record.title): control overflows its preference row "
                        + "(row: \(record.row.bounds), control: \(controlFrame))"
                )
            }
            if controlFrame.minX < controlColumnFrame.minX - tolerance
                || controlFrame.maxX > controlColumnFrame.maxX + tolerance {
                violations.append(
                    "\(record.title): control overflows its trailing column "
                        + "(column: \(controlColumnFrame), control: \(controlFrame))"
                )
            }
        }
        return violations
    }

    func refresh() {
        debugFeatures.state = DebugFeatures.load() ? .on : .off
        mirrorAlwaysOnTop.state = MirrorAlwaysOnTop.load() ? .on : .off
        mirrorBackgroundOpacityField.integerValue = Int((MirrorBackgroundOpacity.load() * 100).rounded())
        mirrorBackgroundOpacityStepper.integerValue = mirrorBackgroundOpacityField.integerValue
        displayModeControl.selectedSegment = TranslationDisplayMode.load() == .mirror ? 0 : 1
        displayLanguagePopup.selectItem(
            at: AppDisplayLanguage.allCases.firstIndex(of: .load()) ?? 0
        )
        translationDirectionControl.selectedSegment = TranslationDirection.load() == .japaneseToKorean ? 0 : 1
        translateEnglish.state = EnglishTranslationPreference.load() ? .on : .off
        protectNonSourceText.state = TranslationTextProtection.load() ? .on : .off
        overlayOpacityField.integerValue = Int((OverlayOpacity.load() * 100).rounded())
        overlayOpacityStepper.integerValue = overlayOpacityField.integerValue
        inactiveRegionBorderOpacityField.integerValue = Int((RegionBorderInactiveOpacity.load() * 100).rounded())
        inactiveRegionBorderOpacityStepper.integerValue = inactiveRegionBorderOpacityField.integerValue
        overlayControlBarOpacityField.integerValue = Int((OverlayControlBarOpacity.load() * 100).rounded())
        overlayControlBarOpacityStepper.integerValue = overlayControlBarOpacityField.integerValue
        activeOverlayControlBarOpacityField.integerValue = Int((OverlayControlBarActiveOpacity.load() * 100).rounded())
        activeOverlayControlBarOpacityStepper.integerValue = activeOverlayControlBarOpacityField.integerValue
        overlayIgnoresMouseEvents.state = OverlayIgnoresMouseEvents.load() ? .on : .off
        updateRegionInteractionControls()
        regionBorderOpacityField.integerValue = Int((RegionBorderOpacity.load() * 100).rounded())
        regionBorderOpacityStepper.integerValue = regionBorderOpacityField.integerValue
        extractionPopup.selectItem(at: TextExtractionPreference.load() == .ax ? 0 : 1)
        mirrorFollowSize.state = MirrorFollowsSelectionSize.load() ? .on : .off
        axCoordinateCorrectionSwitch.state = AXCoordinateCorrection.load() ? .on : .off
        targetApplicationTracking.state = TargetApplicationTracking.load() ? .on : .off
        let launchAtLoginEnabled = launchAtLoginStatusProvider.map {
            LaunchAtLogin.isEnabled($0())
        } ?? LaunchAtLogin.load()
        launchAtLogin.state = launchAtLoginEnabled ? .on : .off
        mirrorUpdateStylePopup.selectItem(
            at: MirrorUpdateStyle.allCases.firstIndex(of: .load()) ?? 0
        )
        selectionHotKeyButton.title = SelectionHotKey.load().title
        immediateTranslationHotKeyButton.title = ImmediateTranslationHotKey.load().title
        clipboardTranslationHotKeyButton.title = ClipboardTranslationHotKey.load().title
        mirrorActivationHotKeyButton.title = MirrorActivationHotKey.load().title
        selectionHotKeyRemoveButton.isEnabled = SelectionHotKey.load().isEnabled
        immediateTranslationHotKeyRemoveButton.isEnabled = ImmediateTranslationHotKey.load().isEnabled
        clipboardTranslationHotKeyRemoveButton.isEnabled = ClipboardTranslationHotKey.load().isEnabled
        mirrorActivationHotKeyRemoveButton.isEnabled = MirrorActivationHotKey.load().isEnabled
        for action in ToolbarShortcutAction.configurableActions {
            toolbarHotKeyButtons[action]?.title = ToolbarHotKey.load(action: action).settingsTitle
            toolbarHotKeyRemoveButtons[action]?.isEnabled = ToolbarHotKey.load(action: action).isEnabled
        }
        for action in SelectionShortcutAction.availableActions {
            selectionShortcutButtons[action]?.title = ToolbarHotKey.load(selectionAction: action).settingsTitle
            selectionShortcutRemoveButtons[action]?.isEnabled = ToolbarHotKey.load(selectionAction: action).isEnabled
        }
        imageSaveDirectoryField.stringValue = ImageSaveSettings.directoryURL().path
        imageSaveFilenameField.stringValue = ImageSaveSettings.filenameTemplate()
        traceDirectoryField.stringValue = RefreshTraceSettings.directoryURL().path
        traceFilenameField.stringValue = RefreshTraceSettings.filenameTemplate()
        performance.refresh()
        clipboardSettings.refresh()
        ocrFilterConfidenceField.stringValue = String(format: "%.2f", OCRProfile.active().confidence())
        ocrFilterConfidenceStepper.doubleValue = Double(OCRProfile.active().confidence())
        let refinementPolicy = RefinementOCRPolicy.load()
        automaticStrategyPopup.selectItem(withTitle: refinementPolicy.automaticStrategy.title)
        manualStrategyPopup.selectItem(withTitle: refinementPolicy.manualStrategy.title)
        refinementAlwaysRunSwitch.state = refinementPolicy.alwaysRun ? .on : .off
        refinementConfidenceField.stringValue = String(format: "%.2f", refinementPolicy.confidenceThreshold)
        for mode in [OCRMode.realtime, .refinement] {
            let settings = OCRSettings.load(mode: mode)
            ocrHeightFields[mode]?.stringValue = String(format: "%.3f", settings.minimumTextHeight)
            ocrScaleFields[mode]?.stringValue = String(format: "%.1f", settings.imageScale)
            ocrCorrectionSwitches[mode]?.state = settings.usesLanguageCorrection ? .on : .off
            ocrAutoLanguageSwitches[mode]?.state = settings.automaticallyDetectsLanguage ? .on : .off
        }
        ocrProviderPopup.selectItem(at: OCRProviderChoice.allCases.firstIndex(of: .load()) ?? 0)
        updateOCRProviderControls()
        recognitionLanguagesPopup.selectItem(withTitle: OCRProfile.active().language().title)
#if LST_EXCLUDE_DEBUG_FEATURES
        if let updateSettings = updateSettingsProvider?() {
            automaticChecks.state = updateSettings.automaticallyChecksForUpdates ? .on : .off
            automaticDownloads.state = updateSettings.automaticallyDownloadsUpdates ? .on : .off
            automaticDownloads.isEnabled = updateSettings.allowsAutomaticUpdates
        } else {
            automaticChecks.state = .on
            automaticDownloads.state = .off
            automaticDownloads.isEnabled = false
        }
#endif
    }

    private func buildContent() {
        configureControls()
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        settingsScrollView = scrollView

        var definitions: [(String, String, String, [NSView])] = [
            ("general", L10n.text("일반"), "gearshape", generalSections()),
            ("recognition", L10n.text("번역 및 인식"), "text.viewfinder", recognitionSections()),
            ("clipboard", L10n.text("클립보드 번역"), "doc.on.clipboard", clipboardSettings.sections(in: self)),
            ("display", L10n.text("화면 표시"), "rectangle.on.rectangle", displaySections()),
            ("region", L10n.text("영역 및 조작"), "selection.pin.in.out", regionSections()),
            ("performance", L10n.text("갱신 및 성능"), "speedometer", performance.sections(in: self)),
            ("shortcuts", L10n.text("단축키"), "keyboard", shortcutSections()),
        ]
        definitions.append((
            "developer", L10n.text("개발자"), "hammer",
            [makeSection(title: L10n.text("진단 기능"), rows: [
                makePreferenceRow(
                    title: L10n.text("디버그 기능"),
                    description: L10n.text("툴바에 OCR 디버그 오버레이와 갱신 추적 버튼을 표시합니다."),
                    control: debugFeatures
                ),
                makePreferenceRow(
                    title: L10n.text("갱신 추적 저장 폴더"),
                    description: L10n.text("갱신 추적을 저장할 폴더를 선택합니다."),
                    control: makeSaveDirectoryControl(field: traceDirectoryField, button: traceDirectoryButton)
                ),
                makePreferenceRow(
                    title: L10n.text("추적 폴더명 규칙"),
                    description: L10n.text("{yyyy}, {MM}, {dd}, {HH}, {mm}, {ss}, {counter} 토큰을 사용할 수 있습니다."),
                    control: traceFilenameField
                ),
            ])]
        ))
        settingsPages = definitions.map { definition in
            makeSettingsPage(
                identifier: definition.0, title: definition.1,
                sections: definition.3, scrollView: scrollView
            )
        }

        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        let sidebarTitle = NSTextField(labelWithString: L10n.text("설정"))
        sidebarTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        sidebarTitle.textColor = .secondaryLabelColor
        let sidebarStack = NSStackView()
        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 4
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false
        sidebarStack.addArrangedSubview(sidebarTitle)
        sidebarStack.setCustomSpacing(10, after: sidebarTitle)
        sidebarButtons = definitions.enumerated().map { index, definition in
            let button = SettingsSidebarButton(
                title: definition.1, target: self,
                action: #selector(settingsCategoryChanged(_:))
            )
            button.tag = index
            button.image = NSImage(
                systemSymbolName: definition.2,
                accessibilityDescription: definition.1
            )
            button.imagePosition = .imageLeading
            button.alignment = .left
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.bezelStyle = .regularSquare
            button.isBordered = false
            button.focusRingType = .none
            button.wantsLayer = true
            button.heightAnchor.constraint(equalToConstant: 36).isActive = true
            sidebarStack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
            return button
        }
        sidebar.addSubview(sidebarStack)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        let rootView = SettingsRootView(
            frame: CGRect(origin: .zero, size: SettingsLayoutMetrics.initialWindowSize)
        )
        rootView.autoresizingMask = [.width, .height]
        rootView.addSubview(sidebar)
        rootView.addSubview(divider)
        rootView.addSubview(scrollView)
        window?.contentView = rootView
        window?.setContentSize(SettingsLayoutMetrics.initialWindowSize)
        window?.contentMinSize = CGSize(
            width: SettingsLayoutMetrics.minimumWindowSize.width,
            height: SettingsLayoutMetrics.minimumContentHeight
        )
        rootView.frame = CGRect(origin: .zero, size: SettingsLayoutMetrics.initialWindowSize)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: SettingsLayoutMetrics.sidebarWidth),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            sidebarStack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 18),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: rootView.topAnchor),
            divider.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: SettingsLayoutMetrics.sidebarDividerWidth),
            scrollView.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: rootView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsLayoutMetrics.minimumContentHeight),
        ])
        showSettingsCategory(at: 0)
        refresh()
    }

    private func makeSettingsPage(
        identifier: String, title: String, sections: [NSView], scrollView: NSScrollView
    ) -> SettingsPage {
        let pageTitle = NSTextField(labelWithString: title)
        pageTitle.font = .systemFont(ofSize: 22, weight: .bold)
        let contentStack = NSStackView(views: [pageTitle] + sections)
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 24
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.setCustomSpacing(18, after: pageTitle)

        let documentView = SettingsDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: SettingsLayoutMetrics.contentHorizontalInset),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -SettingsLayoutMetrics.contentHorizontalInset),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 26),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -28),
        ] + sections.map { $0.widthAnchor.constraint(equalTo: contentStack.widthAnchor) })
        return SettingsPage(identifier: identifier, title: title, documentView: documentView)
    }

    @objc private func settingsCategoryChanged(_ sender: NSButton) {
        showSettingsCategory(at: sender.tag)
    }

    private func showSettingsCategory(at index: Int) {
        guard settingsPages.indices.contains(index), let scrollView = settingsScrollView else { return }
        window?.makeFirstResponder(nil)
        activeDocumentWidthConstraint?.isActive = false
        scrollView.documentView = settingsPages[index].documentView
        let widthConstraint = settingsPages[index].documentView.widthAnchor.constraint(
            equalTo: scrollView.contentView.widthAnchor
        )
        widthConstraint.isActive = true
        activeDocumentWidthConstraint = widthConstraint
        sidebarButtons.enumerated().forEach { buttonIndex, button in
            button.isCategorySelected = buttonIndex == index
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func configureControls() {
        selectionHotKeyButton.bezelStyle = .rounded
        selectionHotKeyButton.target = self
        selectionHotKeyButton.action = #selector(recordSelectionHotKey)
        selectionHotKeyButton.toolTip = L10n.text("누른 뒤 새 키 조합을 입력합니다. Esc를 누르면 취소합니다.")
        immediateTranslationHotKeyButton.bezelStyle = .rounded
        clipboardTranslationHotKeyButton.bezelStyle = .rounded
        immediateTranslationHotKeyButton.target = self
        clipboardTranslationHotKeyButton.target = self
        immediateTranslationHotKeyButton.action = #selector(recordImmediateTranslationHotKey)
        clipboardTranslationHotKeyButton.action = #selector(recordClipboardTranslationHotKey)
        immediateTranslationHotKeyButton.toolTip = selectionHotKeyButton.toolTip
        clipboardTranslationHotKeyButton.toolTip = selectionHotKeyButton.toolTip
        mirrorActivationHotKeyButton.bezelStyle = .rounded
        mirrorActivationHotKeyButton.target = self
        mirrorActivationHotKeyButton.action = #selector(recordMirrorActivationHotKey)
        configureHotKeyRemoveButton(selectionHotKeyRemoveButton)
        configureHotKeyRemoveButton(immediateTranslationHotKeyRemoveButton)
        configureHotKeyRemoveButton(clipboardTranslationHotKeyRemoveButton)
        configureHotKeyRemoveButton(mirrorActivationHotKeyRemoveButton)
        selectionHotKeyRemoveButton.target = self; selectionHotKeyRemoveButton.action = #selector(removeSelectionHotKey)
        immediateTranslationHotKeyRemoveButton.target = self; immediateTranslationHotKeyRemoveButton.action = #selector(removeImmediateTranslationHotKey)
        clipboardTranslationHotKeyRemoveButton.target = self; clipboardTranslationHotKeyRemoveButton.action = #selector(removeClipboardTranslationHotKey)
        mirrorActivationHotKeyRemoveButton.target = self; mirrorActivationHotKeyRemoveButton.action = #selector(removeMirrorActivationHotKey)
        resetButton.title = L10n.text("기본값으로 초기화…")
        resetButton.bezelStyle = .rounded
        resetButton.target = self
        resetButton.action = #selector(resetSettings)
#if LST_EXCLUDE_DEBUG_FEATURES
        automaticChecks.target = self
        automaticChecks.action = #selector(automaticChecksChanged)
        automaticDownloads.target = self
        automaticDownloads.action = #selector(automaticDownloadsChanged)
#endif

        configureSaveControls(
            directory: imageSaveDirectoryField, button: imageSaveDirectoryButton,
            action: #selector(selectImageSaveDirectory), filename: imageSaveFilenameField
        )
        configureSaveControls(
            directory: traceDirectoryField, button: traceDirectoryButton,
            action: #selector(selectTraceDirectory), filename: traceFilenameField
        )

        displayModeControl.segmentCount = 2
        displayModeControl.setLabel(L10n.text("미러"), forSegment: 0)
        displayModeControl.setLabel(L10n.text("오버레이"), forSegment: 1)
        displayModeControl.trackingMode = .selectOne
        displayModeControl.target = self
        displayModeControl.action = #selector(displayModeChanged)
        displayModeControl.widthAnchor.constraint(equalToConstant: 180).isActive = true

        translationDirectionControl.segmentCount = 2
        AppDisplayLanguage.allCases.forEach {
            displayLanguagePopup.addItem(withTitle: $0.nativeTitle)
        }
        displayLanguagePopup.target = self
        displayLanguagePopup.action = #selector(displayLanguageChanged)

        translationDirectionControl.setLabel(L10n.text("일→한"), forSegment: 0)
        translationDirectionControl.setLabel(L10n.text("한→일"), forSegment: 1)
        translationDirectionControl.trackingMode = .selectOne
        translationDirectionControl.target = self
        translationDirectionControl.action = #selector(translationDirectionChanged)
        translationDirectionControl.widthAnchor.constraint(equalToConstant: 180).isActive = true
        translateEnglish.target = self
        translateEnglish.action = #selector(englishTranslationChanged)
        protectNonSourceText.target = self
        protectNonSourceText.action = #selector(nonSourceTextProtectionChanged)

        MirrorUpdateStyle.allCases.forEach { mirrorUpdateStylePopup.addItem(withTitle: $0.title) }
        mirrorUpdateStylePopup.target = self
        mirrorUpdateStylePopup.action = #selector(mirrorUpdateStyleChanged)

        mirrorFollowSize.target = self
        mirrorFollowSize.action = #selector(mirrorFollowSizeChanged)
        axCoordinateCorrectionSwitch.target = self
        axCoordinateCorrectionSwitch.action = #selector(axCoordinateCorrectionChanged)
        targetApplicationTracking.target = self
        targetApplicationTracking.action = #selector(targetApplicationTrackingChanged)
        launchAtLogin.target = self
        launchAtLogin.action = #selector(launchAtLoginChanged)
        debugFeatures.target = self
        debugFeatures.action = #selector(debugFeaturesChanged)
        mirrorAlwaysOnTop.target = self
        mirrorAlwaysOnTop.action = #selector(mirrorAlwaysOnTopChanged)
        overlayIgnoresMouseEvents.target = self
        overlayIgnoresMouseEvents.action = #selector(overlayIgnoresMouseEventsChanged)
        configureNumberControl(field: mirrorBackgroundOpacityField, stepper: mirrorBackgroundOpacityStepper,
                               range: 0...100, increment: 5, action: #selector(mirrorBackgroundOpacityChanged(_:)))
        configureNumberControl(
            field: overlayOpacityField, stepper: overlayOpacityStepper,
            range: 10...100, increment: 5, action: #selector(overlayOpacityChanged(_:))
        )
        configureNumberControl(
            field: inactiveRegionBorderOpacityField, stepper: inactiveRegionBorderOpacityStepper,
            range: 0...100, increment: 5, action: #selector(inactiveRegionBorderOpacityChanged(_:))
        )
        configureNumberControl(
            field: overlayControlBarOpacityField,
            stepper: overlayControlBarOpacityStepper,
            range: 20...100,
            increment: 5, action: #selector(overlayControlBarOpacityChanged(_:))
        )
        configureNumberControl(
            field: activeOverlayControlBarOpacityField,
            stepper: activeOverlayControlBarOpacityStepper,
            range: 0...100, increment: 5,
            action: #selector(activeOverlayControlBarOpacityChanged(_:))
        )
        configureNumberControl(field: regionBorderOpacityField, stepper: regionBorderOpacityStepper,
                               range: 0...100, increment: 5, action: #selector(regionBorderOpacityChanged(_:)))

        configureDecimalControl(
            field: ocrFilterConfidenceField, stepper: ocrFilterConfidenceStepper,
            range: OCRRecognitionPolicy.minimumConfidenceRange, increment: 0.05,
            action: #selector(ocrFilterConfidenceChanged(_:))
        )
        for mode in [OCRMode.realtime, .refinement] {
            [ocrHeightFields[mode],
             ocrCorrectionSwitches[mode], ocrAutoLanguageSwitches[mode]].compactMap { $0 }.forEach {
                $0.target = self; $0.action = #selector(ocrDebugSettingChanged(_:))
            }
            ocrHeightFields[mode]?.alignment = .right
            ocrHeightFields[mode]?.delegate = self
            ocrHeightFields[mode]?.widthAnchor.constraint(equalToConstant: 64).isActive = true
            ocrScaleFields[mode]?.target = self; ocrScaleFields[mode]?.action = #selector(ocrDebugSettingChanged(_:))
            ocrScaleFields[mode]?.alignment = .right
            ocrScaleFields[mode]?.delegate = self
            ocrScaleFields[mode]?.placeholderString = L10n.text("배율 1.0–3.0")
            ocrScaleFields[mode]?.toolTip = L10n.text("OCR 입력 이미지 확대 배율 (1.0–3.0배)")
            ocrScaleFields[mode]?.widthAnchor.constraint(equalToConstant: 64).isActive = true
        }
        automaticStrategyPopup.addItems(withTitles: OCRExecutionStrategy.allCases.map(\.title))
        manualStrategyPopup.addItems(withTitles: OCRExecutionStrategy.allCases.map(\.title))
        [automaticStrategyPopup, manualStrategyPopup, refinementAlwaysRunSwitch].forEach { $0.target = self; $0.action = #selector(refinementOCRPolicyChanged(_:)) }
        refinementConfidenceField.target = self
        refinementConfidenceField.action = #selector(refinementOCRPolicyChanged(_:))
        refinementConfidenceField.delegate = self
        refinementConfidenceField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        recognitionLanguagesPopup.addItems(withTitles: OCRRecognitionLanguageChoice.allCases.map(\.title))
        recognitionLanguagesPopup.target = self
        recognitionLanguagesPopup.action = #selector(recognitionLanguagesChanged)
    }

    private func configureSaveControls(
        directory: NSTextField, button: NSButton, action: Selector, filename: NSTextField
    ) {
        directory.font = .systemFont(ofSize: 12)
        directory.lineBreakMode = .byTruncatingMiddle
        directory.isEditable = false
        directory.isSelectable = true
        button.title = L10n.text("선택…")
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
        filename.delegate = self
        filename.placeholderString = AppDefaults.imageSaveFilenameTemplate
        filename.cell?.usesSingleLineMode = true
        filename.cell?.wraps = false
        filename.cell?.isScrollable = true
        filename.translatesAutoresizingMaskIntoConstraints = false
        filename.widthAnchor.constraint(equalToConstant: SettingsLayoutMetrics.trailingControlColumnWidth).isActive = true
    }

    func makeImageSaveDirectoryControl() -> NSView {
        makeSaveDirectoryControl(field: imageSaveDirectoryField, button: imageSaveDirectoryButton)
    }

    private func makeSaveDirectoryControl(field: NSTextField, button: NSButton) -> NSView {
        let stack = NSStackView(views: [field, button])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return stack
    }

    func makeAdvancedOCRRows() -> [NSView] {
        [OCRMode.realtime, .refinement].map { mode in
            makePreferenceRow(title: "\(mode.rawValue) OCR",
                description: mode == .realtime
                    ? L10n.text("Text OCR · Accurate · Current. 실시간 입력 배율과 언어 보정 설정입니다.")
                    : L10n.text("Text OCR · Accurate · Current. 보정 입력 배율과 언어 보정 설정입니다."),
                control: ocrDebugControl(for: mode),
                verticalInset: SettingsLayoutMetrics.compoundRowVerticalInset)
        }
    }

    func makeToolbarShortcutRows(for actions: [ToolbarShortcutAction]) -> [NSView] {
        let configurableActions = ToolbarShortcutAction.configurableActions
        return actions.map { action in
            let button = NSButton()
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(recordToolbarHotKey(_:))
            button.tag = configurableActions.firstIndex(of: action) ?? 0
            let remove = NSButton()
            configureHotKeyRemoveButton(remove)
            remove.target = self
            remove.action = #selector(removeToolbarHotKey(_:))
            remove.tag = button.tag
            toolbarHotKeyButtons[action] = button
            toolbarHotKeyRemoveButtons[action] = remove
            return makePreferenceRow(
                title: action.title,
                description: action.settingsDescription,
                control: makeHotKeyControl(button, remove: remove)
            )
        }
    }

    func makeSelectionShortcutRows() -> [NSView] {
        let actions = SelectionShortcutAction.availableActions
        return actions.map { action in
            let button = NSButton()
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(recordSelectionShortcut(_:))
            button.tag = actions.firstIndex(of: action) ?? 0
            let remove = NSButton()
            configureHotKeyRemoveButton(remove)
            remove.target = self
            remove.action = #selector(removeSelectionShortcut(_:))
            remove.tag = button.tag
            selectionShortcutButtons[action] = button
            selectionShortcutRemoveButtons[action] = remove
            return makePreferenceRow(
                title: action.title,
                description: action.settingsDescription,
                control: makeSingleKeyControl(button, remove: remove)
            )
        }
    }

    private func ocrDebugControl(for mode: OCRMode) -> NSView {
        makeOCRControl(height: ocrHeightFields[mode]!, scale: ocrScaleFields[mode]!,
                       correction: ocrCorrectionSwitches[mode]!, autoLanguage: ocrAutoLanguageSwitches[mode]!)
    }

    func makeOCRControl(height: NSTextField, scale: NSTextField, correction: NSSwitch, autoLanguage: NSSwitch) -> NSStackView {
        let rows = [
            makeOCRControlRow(title: L10n.text("최소 높이"), control: height),
            makeOCRControlRow(title: L10n.text("배율"), control: scale),
            makeOCRControlRow(title: L10n.text("언어 보정"), control: correction),
            makeOCRControlRow(title: L10n.text("언어 자동 판별"), control: autoLanguage),
        ]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = SettingsLayoutMetrics.compoundControlSpacing
        stack.widthAnchor.constraint(
            equalToConstant: SettingsLayoutMetrics.trailingControlColumnWidth
        ).isActive = true
        return stack
    }

    private func makeOCRControlRow(title: String, control: NSView) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.alignment = .right

        let row = NSStackView(views: [spacer, label, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.widthAnchor.constraint(equalToConstant: SettingsLayoutMetrics.trailingControlColumnWidth).isActive = true
        return row
    }

    func makeSection(title: String, rows: [NSView]) -> NSView {
        let sectionTitle = NSTextField(labelWithString: title)
        sectionTitle.font = .systemFont(ofSize: 15, weight: .semibold)

        var arrangedViews: [NSView] = []
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let separator = makeSeparator()
                arrangedViews.append(separator)
                conditionalSeparators.append((separator, row, Array(rows.prefix(index))))
            }
            arrangedViews.append(row)
        }
        let rowsStack = NSStackView(views: arrangedViews)
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 12
        card.borderWidth = 1
        card.borderColor = .separatorColor
        card.fillColor = .controlBackgroundColor
        card.contentView?.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.leadingAnchor.constraint(equalTo: card.contentView!.leadingAnchor, constant: SettingsLayoutMetrics.cardHorizontalInset),
            rowsStack.trailingAnchor.constraint(equalTo: card.contentView!.trailingAnchor, constant: -SettingsLayoutMetrics.cardHorizontalInset),
            rowsStack.topAnchor.constraint(equalTo: card.contentView!.topAnchor, constant: 4),
            rowsStack.bottomAnchor.constraint(equalTo: card.contentView!.bottomAnchor, constant: -4)
        ] + arrangedViews.map { $0.widthAnchor.constraint(equalTo: rowsStack.widthAnchor) })

        let section = NSStackView(views: [sectionTitle, card])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 10
        section.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    func makePreferenceRow(
        title: String, description: String, control: NSView,
        verticalInset: CGFloat = SettingsLayoutMetrics.rowVerticalInset,
        detail: NSTextField? = nil
    ) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let descriptionLabel = detail ?? NSTextField(wrappingLabelWithString: description)
        descriptionLabel.font = .systemFont(ofSize: 12)
        descriptionLabel.textColor = .secondaryLabelColor

        let labels = NSStackView(views: [titleLabel, descriptionLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let controlColumn = makeTrailingControlColumn(control)
        let row = NSStackView(views: [labels, controlColumn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = SettingsLayoutMetrics.rowControlGap
        row.edgeInsets = NSEdgeInsets(
            top: verticalInset,
            left: 0,
            bottom: verticalInset,
            right: 0
        )
        row.translatesAutoresizingMaskIntoConstraints = false
        // Wrapped multi-line descriptions must keep the same padding as numeric controls.
        row.heightAnchor.constraint(greaterThanOrEqualTo: labels.heightAnchor, constant: 2 * verticalInset).isActive = true
        preferenceRowLayoutRecords.append(
            (title: title, row: row, controlColumn: controlColumn, control: control)
        )
        return row
    }

    private func makeTrailingControlColumn(_ control: NSView) -> NSView {
        let column = NSView()
        column.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        column.addSubview(control)
        NSLayoutConstraint.activate([
            column.widthAnchor.constraint(equalToConstant: SettingsLayoutMetrics.trailingControlColumnWidth),
            control.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            control.topAnchor.constraint(equalTo: column.topAnchor),
            control.bottomAnchor.constraint(equalTo: column.bottomAnchor),
            control.leadingAnchor.constraint(greaterThanOrEqualTo: column.leadingAnchor)
        ])
        return column
    }

    func makeHotKeyControl(_ hotKey: NSButton, remove: NSButton) -> NSView {
        hotKey.widthAnchor.constraint(equalToConstant: 100).isActive = true
        let stack = NSStackView(views: [hotKey, remove])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        return stack
    }

    /// Single-key control: a "단일키" caption in front of the record button so
    /// the modifier-less nature of the selection-screen shortcuts is obvious.
    private func makeSingleKeyControl(_ hotKey: NSButton, remove: NSButton) -> NSView {
        hotKey.widthAnchor.constraint(equalToConstant: 100).isActive = true
        let caption = NSTextField(labelWithString: L10n.text("단일키"))
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        caption.alignment = .right
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.setContentHuggingPriority(.required, for: .horizontal)
        let stack = NSStackView(views: [caption, hotKey, remove])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        return stack
    }

    private func configureHotKeyRemoveButton(_ button: NSButton) {
        let description = L10n.text("단축키 제거")
        button.bezelStyle = .rounded
        button.image = NSImage(
            systemSymbolName: "trash",
            accessibilityDescription: description
        )
        button.imagePosition = .imageOnly
        button.toolTip = description
        button.setAccessibilityLabel(description)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
    }

    private func makeSeparator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return separator
    }

    func configureNumberControl(
        field: NSTextField, stepper: NSStepper, range: ClosedRange<Int>,
        increment: Double, action: Selector
    ) {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.allowsFloats = false
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        field.formatter = formatter
        field.alignment = .right
        field.target = self
        field.action = action
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = increment
        stepper.target = self
        stepper.action = action
    }

    func makeNumberControl(field: NSTextField, stepper: NSStepper, unit: String) -> NSView {
        let unitLabel = NSTextField(labelWithString: unit)
        unitLabel.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [field, stepper, unitLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = SettingsLayoutMetrics.compoundControlSpacing - 2
        return stack
    }

    func configureDecimalControl(
        field: NSTextField, stepper: NSStepper, range: ClosedRange<Float>,
        increment: Double, action: Selector
    ) {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        formatter.maximumFractionDigits = 2
        formatter.allowsFloats = true
        field.formatter = formatter
        field.alignment = .right
        field.target = self
        field.action = action
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = increment
        stepper.target = self
        stepper.action = action
    }

    func makeDecimalControl(field: NSTextField, stepper: NSStepper) -> NSView {
        let stack = NSStackView(views: [field, stepper])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = SettingsLayoutMetrics.compoundControlSpacing - 2
        return stack
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === previewFont || field === previewConfidence { previewChanged(field); return }
        if field === fontCorrectionField { fontCorrectionChanged(field); return }
        if field === ocrFilterConfidenceField {
            ocrFilterConfidenceChanged(field)
        }
        if field === mirrorBackgroundOpacityField {
            mirrorBackgroundOpacityChanged(field)
        }
        if field === overlayOpacityField {
            overlayOpacityChanged(field)
        }
        if field === inactiveRegionBorderOpacityField {
            inactiveRegionBorderOpacityChanged(field)
        }
        if field === overlayControlBarOpacityField {
            overlayControlBarOpacityChanged(field)
        }
        if field === activeOverlayControlBarOpacityField {
            activeOverlayControlBarOpacityChanged(field)
        }
        if field === regionBorderOpacityField {
            regionBorderOpacityChanged(field)
        }
        if field === refinementConfidenceField {
            refinementOCRPolicyChanged(field)
        }
        if field === imageSaveFilenameField {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                field.stringValue = ImageSaveSettings.filenameTemplate()
            } else {
                ImageSaveSettings.save(filenameTemplate: value)
            }
        }
        if field === traceFilenameField {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                field.stringValue = RefreshTraceSettings.filenameTemplate()
            } else {
                RefreshTraceSettings.save(filenameTemplate: value)
            }
        }
        if ocrHeightFields.values.contains(where: { $0 === field }) || ocrScaleFields.values.contains(where: { $0 === field }) {
            ocrDebugSettingChanged(field)
        }
    }


    @objc private func debugFeaturesChanged() { let enabled = debugFeatures.state == .on; DebugFeatures.save(enabled); onDebugFeaturesChange?(enabled) }
#if LST_EXCLUDE_DEBUG_FEATURES
    @objc private func automaticChecksChanged() {
        onAutomaticChecksChange?(automaticChecks.state == .on)
        refresh()
    }

    @objc private func automaticDownloadsChanged() {
        onAutomaticDownloadsChange?(automaticDownloads.state == .on)
        refresh()
    }
#endif
    @objc private func displayModeChanged() {
        let mode: TranslationDisplayMode = displayModeControl.selectedSegment == 0 ? .mirror : .overlay
        mode.save()
        onDisplayModeChange?(mode)
    }

    @objc private func displayLanguageChanged() {
        guard AppDisplayLanguage.allCases.indices.contains(
            displayLanguagePopup.indexOfSelectedItem
        ) else { return }
        let language = AppDisplayLanguage.allCases[displayLanguagePopup.indexOfSelectedItem]
        language.save()
        onDisplayLanguageChange?(language)
    }

    @objc private func translationDirectionChanged() {
        let direction: TranslationDirection = translationDirectionControl.selectedSegment == 0
            ? .japaneseToKorean : .koreanToJapanese
        direction.save()
        onTranslationDirectionChange?(direction)
    }

    @objc private func englishTranslationChanged() { onEnglishTranslationChange?(translateEnglish.state == .on) }

    @objc private func nonSourceTextProtectionChanged() {
        onNonSourceTextProtectionChange?(protectNonSourceText.state == .on)
    }

    @objc private func mirrorAlwaysOnTopChanged() { let enabled = mirrorAlwaysOnTop.state == .on; MirrorAlwaysOnTop.save(enabled); onMirrorAlwaysOnTopChange?(enabled) }
    @objc private func selectImageSaveDirectory() {
        guard let url = selectSaveDirectory(startingAt: ImageSaveSettings.directoryURL()) else { return }
        ImageSaveSettings.save(directoryURL: url)
        imageSaveDirectoryField.stringValue = url.path
    }

    @objc private func selectTraceDirectory() {
        guard let url = selectSaveDirectory(startingAt: RefreshTraceSettings.directoryURL()) else { return }
        RefreshTraceSettings.save(directoryURL: url)
        traceDirectoryField.stringValue = url.path
    }

    private func selectSaveDirectory(startingAt directory: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        panel.prompt = L10n.text("선택")
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.standardizedFileURL
    }

    @objc private func mirrorBackgroundOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === mirrorBackgroundOpacityStepper { mirrorBackgroundOpacityField.integerValue = mirrorBackgroundOpacityStepper.integerValue }
        let opacity = MirrorBackgroundOpacity.clamp(CGFloat(mirrorBackgroundOpacityField.integerValue) / 100)
        mirrorBackgroundOpacityField.integerValue = Int((opacity * 100).rounded()); mirrorBackgroundOpacityStepper.integerValue = mirrorBackgroundOpacityField.integerValue
        MirrorBackgroundOpacity.save(opacity); onMirrorBackgroundOpacityChange?(opacity)
    }
    @objc private func overlayOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === overlayOpacityStepper {
            overlayOpacityField.integerValue = overlayOpacityStepper.integerValue
        }
        let opacity = OverlayOpacity.clamp(CGFloat(overlayOpacityField.integerValue) / 100)
        overlayOpacityField.integerValue = Int((opacity * 100).rounded())
        overlayOpacityStepper.integerValue = overlayOpacityField.integerValue
        onOverlayOpacityChange?(opacity)
    }
    @objc private func inactiveRegionBorderOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === inactiveRegionBorderOpacityStepper {
            inactiveRegionBorderOpacityField.integerValue = inactiveRegionBorderOpacityStepper.integerValue
        }
        let opacity = RegionBorderInactiveOpacity.clamp(
            CGFloat(inactiveRegionBorderOpacityField.integerValue) / 100
        )
        inactiveRegionBorderOpacityField.integerValue = Int((opacity * 100).rounded())
        inactiveRegionBorderOpacityStepper.integerValue = inactiveRegionBorderOpacityField.integerValue
        onInactiveRegionBorderOpacityChange?(opacity)
    }
    @objc private func overlayControlBarOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === overlayControlBarOpacityStepper {
            overlayControlBarOpacityField.integerValue = overlayControlBarOpacityStepper.integerValue
        }
        let opacity = OverlayControlBarOpacity.clamp(
            CGFloat(overlayControlBarOpacityField.integerValue) / 100
        )
        overlayControlBarOpacityField.integerValue = Int((opacity * 100).rounded())
        overlayControlBarOpacityStepper.integerValue = overlayControlBarOpacityField.integerValue
        onOverlayControlBarOpacityChange?(opacity)
    }
    @objc private func activeOverlayControlBarOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === activeOverlayControlBarOpacityStepper {
            activeOverlayControlBarOpacityField.integerValue = activeOverlayControlBarOpacityStepper.integerValue
        }
        let opacity = OverlayControlBarActiveOpacity.clamp(
            CGFloat(activeOverlayControlBarOpacityField.integerValue) / 100
        )
        activeOverlayControlBarOpacityField.integerValue = Int((opacity * 100).rounded())
        activeOverlayControlBarOpacityStepper.integerValue = activeOverlayControlBarOpacityField.integerValue
        onActiveOverlayControlBarOpacityChange?(opacity)
    }
    @objc private func overlayIgnoresMouseEventsChanged() {
        let enabled = overlayIgnoresMouseEvents.state == .on
        onOverlayMouseEventIgnoringChange?(enabled)
        updateRegionInteractionControls()
    }
    @objc private func regionBorderOpacityChanged(_ sender: Any?) {
        if sender as AnyObject === regionBorderOpacityStepper {
            regionBorderOpacityField.integerValue = regionBorderOpacityStepper.integerValue
        }
        let opacity = RegionBorderOpacity.clamp(CGFloat(regionBorderOpacityField.integerValue) / 100)
        regionBorderOpacityField.integerValue = Int((opacity * 100).rounded())
        regionBorderOpacityStepper.integerValue = regionBorderOpacityField.integerValue
        onRegionBorderOpacityChange?(opacity)
    }

    @objc private func mirrorFollowSizeChanged() {
        let enabled = mirrorFollowSize.state == .on
        MirrorFollowsSelectionSize.save(enabled)
        onMirrorFollowSelectionSizeChange?(enabled)
    }

    @objc private func axCoordinateCorrectionChanged() {
        AXCoordinateCorrection.save(axCoordinateCorrectionSwitch.state == .on)
        onAXCoordinateCorrectionChange?()
    }



    @objc private func targetApplicationTrackingChanged() {
        let enabled = targetApplicationTracking.state == .on
        TargetApplicationTracking.save(enabled)
        onTargetApplicationTrackingChange?(enabled)
    }

    @objc private func launchAtLoginChanged() {
        let enabled = launchAtLogin.state == .on
        guard onLaunchAtLoginChange?(enabled) != false else {
            refresh()
            return
        }
        LaunchAtLogin.save(enabled)
    }

    @objc private func mirrorUpdateStyleChanged() {
        let style = MirrorUpdateStyle.allCases[mirrorUpdateStylePopup.indexOfSelectedItem]
        style.save()
        onMirrorUpdateStyleChange?(style)
    }

    @objc private func recordSelectionHotKey() {
        recordGlobalShortcut(selectionHotKeyButton, change: onSelectionHotKeyChange, remove: onSelectionHotKeyRemove)
    }

    @objc private func recordClipboardTranslationHotKey() {
        recordGlobalShortcut(clipboardTranslationHotKeyButton, change: onClipboardTranslationHotKeyChange,
                             remove: onClipboardTranslationHotKeyRemove)
    }

    private func recordGlobalShortcut(_ button: NSButton, change: ((SelectionHotKey) -> Bool)?, remove: (() -> Bool)?) {
        stopRecordingHotKey()
        onHotKeyRecordingChange?(true)
        button.title = L10n.text("새 단축키 입력…")
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                _ = remove?(); self.stopRecordingHotKey(); self.refresh(); return nil
            }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopRecordingHotKey()
                self.refresh()
                return nil
            }
            guard let hotKey = SelectionHotKey.make(from: event) else {
                NSSound.beep()
                return nil
            }
            guard change?(hotKey) == true else {
                NSSound.beep()
                button.title = L10n.text("사용 중 — 다시 입력")
                return nil
            }
            self.stopRecordingHotKey()
            self.refresh()
            return nil
        }
    }

    @objc private func recordImmediateTranslationHotKey() {
        stopRecordingHotKey()
        onHotKeyRecordingChange?(true)
        immediateTranslationHotKeyButton.title = L10n.text("새 단축키 입력…")
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                _ = self.onImmediateTranslationHotKeyRemove?(); self.stopRecordingHotKey(); self.refresh(); return nil
            }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopRecordingHotKey()
                self.immediateTranslationHotKeyButton.title = ImmediateTranslationHotKey.load().title
                return nil
            }
            guard let hotKey = ImmediateTranslationHotKey.make(from: event) else {
                NSSound.beep()
                return nil
            }
            guard self.onImmediateTranslationHotKeyChange?(hotKey) == true else {
                NSSound.beep()
                self.immediateTranslationHotKeyButton.title = L10n.text("사용 중 — 다시 입력")
                return nil
            }
            self.stopRecordingHotKey()
            self.refresh()
            return nil
        }
    }

    @objc private func recordMirrorActivationHotKey() {
        stopRecordingHotKey(); onHotKeyRecordingChange?(true); mirrorActivationHotKeyButton.title = L10n.text("새 단축키 입력…")
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                _ = self.onMirrorActivationHotKeyRemove?(); self.stopRecordingHotKey(); self.refresh(); return nil
            }
            if event.keyCode == UInt16(kVK_Escape) { self.stopRecordingHotKey(); self.mirrorActivationHotKeyButton.title = MirrorActivationHotKey.load().title; return nil }
            guard let hotKey = MirrorActivationHotKey.make(from: event), self.onMirrorActivationHotKeyChange?(hotKey) == true else { NSSound.beep(); return nil }
            self.stopRecordingHotKey(); self.refresh(); return nil
        }
    }

    @objc private func recordToolbarHotKey(_ sender: NSButton) {
        let actions = ToolbarShortcutAction.configurableActions
        guard actions.indices.contains(sender.tag) else { return }
        let action = actions[sender.tag]
        stopRecordingHotKey()
        onHotKeyRecordingChange?(true)
        sender.title = L10n.text("새 단축키 입력…")
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                _ = self.onToolbarHotKeyRemove?(action)
                self.stopRecordingHotKey()
                self.refresh()
                return nil
            }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopRecordingHotKey()
                sender.title = ToolbarHotKey.load(action: action).settingsTitle
                return nil
            }
            let hotKey = action == .sessionControlSingleKey || action == .overlayOriginalView
                ? ToolbarHotKey.makeSingleKey(from: event)
                : ToolbarHotKey.make(from: event)
            guard let hotKey, action != .overlayOriginalView || hotKey.modifiers != 0 else {
                NSSound.beep()
                return nil
            }
            guard self.onToolbarHotKeyChange?(action, hotKey) == true else {
                NSSound.beep()
                sender.title = L10n.text("사용 중 — 다시 입력")
                return nil
            }
            self.stopRecordingHotKey()
            self.refresh()
            return nil
        }
    }

    @objc private func removeToolbarHotKey(_ sender: NSButton) {
        let actions = ToolbarShortcutAction.configurableActions
        guard actions.indices.contains(sender.tag) else { return }
        let action = actions[sender.tag]
        if onToolbarHotKeyRemove?(action) == true { refresh() }
    }

    @objc private func recordSelectionShortcut(_ sender: NSButton) {
        let actions = SelectionShortcutAction.availableActions
        guard actions.indices.contains(sender.tag) else { return }
        let action = actions[sender.tag]
        stopRecordingHotKey()
        onHotKeyRecordingChange?(true)
        sender.title = L10n.text("새 단축키 입력…")
        hotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                _ = self.onSelectionShortcutRemove?(action)
                self.stopRecordingHotKey()
                self.refresh()
                return nil
            }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopRecordingHotKey()
                sender.title = ToolbarHotKey.load(selectionAction: action).settingsTitle
                return nil
            }
            // Selection-screen shortcuts are single keys only: reject any
            // key pressed together with a modifier.
            let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
            guard event.modifierFlags.intersection(relevant).isEmpty,
                  let hotKey = ToolbarHotKey.makeSingleKey(from: event) else {
                NSSound.beep()
                return nil
            }
            guard self.onSelectionShortcutChange?(action, hotKey) == true else {
                NSSound.beep()
                sender.title = L10n.text("사용 중 — 다시 입력")
                return nil
            }
            self.stopRecordingHotKey()
            self.refresh()
            return nil
        }
    }

    @objc private func removeSelectionShortcut(_ sender: NSButton) {
        let actions = SelectionShortcutAction.availableActions
        guard actions.indices.contains(sender.tag) else { return }
        let action = actions[sender.tag]
        if onSelectionShortcutRemove?(action) == true { refresh() }
    }

    @objc private func removeSelectionHotKey() { if onSelectionHotKeyRemove?() == true { refresh() } }
    @objc private func removeClipboardTranslationHotKey() { if onClipboardTranslationHotKeyRemove?() == true { refresh() } }
    @objc private func removeImmediateTranslationHotKey() { if onImmediateTranslationHotKeyRemove?() == true { refresh() } }
    @objc private func removeMirrorActivationHotKey() { if onMirrorActivationHotKeyRemove?() == true { refresh() } }

    private func stopRecordingHotKey() {
        if let hotKeyMonitor {
            NSEvent.removeMonitor(hotKeyMonitor)
            self.hotKeyMonitor = nil
            onHotKeyRecordingChange?(false)
        }
    }

    @objc private func resetSettings() {
        let alert = NSAlert()
        alert.messageText = L10n.text("설정을 초기화할까요?")
        alert.informativeText = L10n.text("단축키, 표시 방식, 캡처, OCR 및 업데이트 설정이 모두 기본값으로 돌아갑니다.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.text("초기화"))
        alert.addButton(withTitle: L10n.text("취소"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        stopRecordingHotKey()
        AppSettings.reset()
        onSettingsReset?()
        refresh()
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        stopRecordingHotKey()
    }
}


extension NSButton {
    /// AppKit's disclosure bezel draws only a triangle. Keep the title and arrow in one hit target.
    static func settingsDisclosure(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.isBordered = false
        button.setButtonType(.toggle)
        button.font = .systemFont(ofSize: 13, weight: .medium)
        button.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        button.alternateImage = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.alternateTitle = title
        button.setAccessibilityLabel(title)
        return button
    }
}
