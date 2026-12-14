import AppKit
@preconcurrency import ApplicationServices
import Carbon
import SwiftUI
import ServiceManagement
@preconcurrency import ScreenCaptureKit
import os

@MainActor
struct ScreenCapturePermissionClient {
    let preflight: () -> Bool
    let probe: () async throws -> Void
    let openSystemSettings: () -> Bool

    static let live = ScreenCapturePermissionClient(
        preflight: { CGPreflightScreenCaptureAccess() },
        probe: {
            _ = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true
            )
        },
        openSystemSettings: {
            guard let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            ) else { return false }
            return NSWorkspace.shared.open(url)
        }
    )
}

enum ScreenCapturePermissionConfirmation {
    static let defaultsKey = "screenCapturePermissionConfirmationShown"

    static func hasBeenShown(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static func markShown(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: defaultsKey)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let shortcutLogger = Logger(subsystem: "io.github.bloodybear.rearview", category: "shortcuts")
    private let permissionClient: ScreenCapturePermissionClient
    private let defaults: UserDefaults
    private let broker = TranslationBroker()
    private lazy var coordinator = SessionCoordinator(broker: broker, initialTextExtractionMode: TextExtractionPreference.load(), persistsExtractionMode: true)
    private let selector = ScreenSelectionController()
#if LST_EXCLUDE_DEBUG_FEATURES
    private let appUpdater: AppUpdater
#endif
    private var statusItem: NSStatusItem!
    private(set) var clipboardTranslation: ClipboardTranslationCoordinator?
    private var clipboardMenuItem: NSMenuItem?
    private var clipboardHotKeyRef: EventHotKeyRef?
    private var clipboardHotKey: SelectionHotKey
    private let clipboard: () -> NSPasteboard
    private var selectionMenuItem: NSMenuItem?
    private var settingsMenuItem: NSMenuItem?
    private var debugMenuItems: [NSMenuItem] = []
    private var debugMenuSeparator: NSMenuItem?
    private var translationHost: NSPanel?
    private var hotKeyRef: EventHotKeyRef?
    private var immediateTranslationHotKeyRef: EventHotKeyRef?
    private var mirrorActivationHotKeyRef: EventHotKeyRef?
    private var benchmarkHotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var localShortcutMonitor: Any?
    private var summaryWindow: ProfileSummaryWindowController?
    private var settingsWindow: SettingsWindowController?
    private var aboutWindow: AboutWindowController?
    private var benchmarkProcess: Process?
    private var mirrorUpdateStyle = MirrorUpdateStyle.load()
    private var selectionHotKey = SelectionHotKey.load()
    private var immediateTranslationHotKey = ImmediateTranslationHotKey.load()
    private var mirrorActivationHotKey = MirrorActivationHotKey.load()
    private var toolbarHotKeys: [ToolbarShortcutAction: ToolbarHotKey] = Dictionary(
        uniqueKeysWithValues: ToolbarShortcutAction.configurableActions.map {
            ($0, ToolbarHotKey.load(action: $0))
        }
    )
    private var hotKeyRecording = false
    private var permissionIntroductionWindow: ScreenCapturePermissionWindowController?
    private var permissionRecoveryWindow: ScreenCapturePermissionWindowController?
    private var accessibilityPermissionWindow: ScreenCapturePermissionWindowController?
    private var awaitsScreenCaptureConfirmation = false
    private var whatsNewWindow: WhatsNewWindow?
    private var outputPrewarmTask: Task<Void, Never>?
    private let appVersion: String?
    private let accessibilityTrusted: () -> Bool
    private let applicationServicesInstaller: (() -> Void)?
    private var permissionCheckTask: Task<Void, Never>?
    private var permissionCheckGeneration: UInt = 0
    private var hasInstalledApplicationServices = false
    private var screenCapturePermissionGranted = false
    private var accessibilityMonitor: Timer?
    private var permissionsReady: Bool {
        screenCapturePermissionGranted && accessibilityTrusted()
    }
#if !LST_EXCLUDE_DEBUG_FEATURES
    private var debugCaptureWindow: NSWindow?
    private var debugCaptureStatusLabel: NSTextField?
    private var debugTranslateButton: NSButton?
    private var debugCaptureTranscriptURL: URL?
    private var debugCaptureDetails = ""
    private var debugCaptureTranscript: DebugCaptureTextTranscript?
#endif

    init(
        permissionClient: ScreenCapturePermissionClient = .live,
        clipboard: @escaping () -> NSPasteboard = { .general },
        defaults: UserDefaults = .standard,
        appVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        accessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        applicationServicesInstaller: (() -> Void)? = nil
    ) {
        self.permissionClient = permissionClient
        self.clipboard = clipboard
        self.clipboardHotKey = ClipboardTranslationHotKey.load(from: defaults)
        self.defaults = defaults
        self.appVersion = appVersion
        self.accessibilityTrusted = accessibilityTrusted
        self.applicationServicesInstaller = applicationServicesInstaller
#if LST_EXCLUDE_DEBUG_FEATURES
        self.appUpdater = AppUpdater()
#endif
        super.init()
        defaults.removeObject(forKey: "accessibilityPermissionSkippedVersions")
#if LST_EXCLUDE_DEBUG_FEATURES
        appUpdater.onStateChange = { [weak self] _ in
            self?.rebuildStatusMenu()
        }
        appUpdater.onSettingsChange = { [weak self] _ in
            self?.settingsWindow?.refresh()
        }
#endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
#if !LST_EXCLUDE_DEBUG_FEATURES
        NotificationCenter.default.addObserver(self, selector:#selector(toggleRefreshTrace), name:Notification.Name("RearviewToggleRefreshTrace"), object:nil)
        RefreshTrace.shared.onChange = { [weak self] in self?.refreshTracePresentation() }
        RefreshTrace.shared.recover()
#endif
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recheckAccessibilityPermission() }
        }
        accessibilityMonitor = timer
        RunLoop.main.add(timer, forMode: .common)
        DiagnosticBundleWriter.cleanupOrphans()
        // Clipboard translation does not access the screen or the accessibility API.
        installShortcutDelivery()
        installStatusItem()
        _ = synchronizeLaunchAtLogin()
        if permissionClient.preflight() {
            startScreenCapturePermissionProbe()
        } else {
            showPermissionIntroductionWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        recheckAccessibilityPermission()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        #if !LST_EXCLUDE_DEBUG_FEATURES
        shortcutLogger.debug("Selection lifecycle: reopen ready=\(self.screenCapturePermissionGranted)")
        #endif
        if permissionsReady {
            presentSelectionCommandSurfaceIfNeeded(isActive: true)
            return true
        }
        presentCurrentPermissionGate()
        return true
    }

    private func presentSelectionCommandSurfaceIfNeeded(isActive: Bool) {
        // The offscreen SwiftUI translation host is deliberately not a user
        // command surface. Explicit activation/reopen should not strand an
        // otherwise windowless menu-bar app on that internal panel.
        let hasUserWindow = NSApp.windows.contains {
            isSelectionCommandSurfaceWindow($0, excluding: translationHost)
        }
        #if !LST_EXCLUDE_DEBUG_FEATURES
        let anyVisibleNonHost = NSApp.windows.contains { $0 !== translationHost && $0.isVisible }
        shortcutLogger.debug("Selection command surface: active=\(isActive), ready=\(self.screenCapturePermissionGranted), anyVisibleNonHost=\(anyVisibleNonHost), hasUserWindow=\(hasUserWindow)")
        #endif
        guard shouldPresentSelectionCommandSurface(isActive: isActive,
            permissionReady: permissionsReady,
            isSelecting: selector.isSelecting, sessionActive: coordinator.isSessionActive,
            hasUserWindow: hasUserWindow,
            isBenchmark: CommandLine.arguments.contains("--benchmark")) else { return }
        showSettings()
    }

    private func installApplicationServices() {
        guard !hasInstalledApplicationServices else {
            screenCapturePermissionGranted = true
            return
        }
        hasInstalledApplicationServices = true
        screenCapturePermissionGranted = true
        if let applicationServicesInstaller { applicationServicesInstaller(); return }
        translationHost = Self.makeTranslationHost(broker)
        installStatusItem()
        registerSessionHotKeys()
        outputPrewarmTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                if self.coordinator.isSessionActive { return }
                guard !self.selector.isSelecting,
                      self.whatsNewWindow?.window?.isVisible != true,
                      self.permissionIntroductionWindow?.window?.isVisible != true,
                      self.permissionRecoveryWindow?.window?.isVisible != true,
                      NSApp.modalWindow == nil else { continue }
                self.coordinator.prewarmOutputWindows()
                return
            }
        }
#if LST_EXCLUDE_DEBUG_FEATURES
        WhatsNew.presentOnLaunch(version: appVersion, in: defaults, present: presentWhatsNew)
        appUpdater.startIfConfigured()
#endif
#if !LST_EXCLUDE_DEBUG_FEATURES
        if CommandLine.arguments.contains("--benchmark") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                await self?.runBenchmarkSession()
            }
        }
        if let debugSelectionRegion = debugSelectionRegionFromCommandLine() {
            shortcutLogger.info("Starting one-off debug capture region")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let screen = NSScreen.screens.first else { return }
                let transcript: DebugCaptureTextTranscript?
                do {
                    transcript = try DebugCaptureTextTranscript(region: [
                        Double(debugSelectionRegion.x), Double(debugSelectionRegion.y),
                        Double(debugSelectionRegion.width), Double(debugSelectionRegion.height)
                    ])
                } catch {
                    transcript = nil
                    self.shortcutLogger.error(
                        "Could not create debug text transcript: \(error.localizedDescription, privacy: .public)"
                    )
                }
                self.debugCaptureTranscript = transcript
                self.showDebugCaptureStatusWindow(
                    region: debugSelectionRegion, transcriptURL: transcript?.url
                )
                self.startSession(ScreenSelectionResult(
                    selection: debugSelectionRegion.rect(in: screen.frame),
                    screen: screen,
                    initialDockingState: MirrorDockingState.load(),
                    displayMode: TranslationDisplayMode.load()
                ), debugCaptureTranscript: transcript) { [weak self] error in
                    if error != nil { transcript?.close() }
                    self?.updateDebugCaptureStatus(error: error)
                }
            }
        }
#endif
    }

    @discardableResult
    private func presentWhatsNew(_ announcement: WhatsNew) -> Bool {
        if let whatsNewWindow, whatsNewWindow.window?.isVisible == true {
            return whatsNewWindow.present()
        }
        let controller = WhatsNewWindow(announcement)
        whatsNewWindow = controller
        return controller.present()
    }

#if !LST_EXCLUDE_DEBUG_FEATURES
    @objc private func previewWhatsNew() {
        guard let announcement = WhatsNew.load(version: appVersion, language: .load(from: defaults)) else {
            let alert = NSAlert()
            alert.messageText = L10n.text("새로운 기능 미리보기")
            alert.informativeText = L10n.text("release-draft/whats-new.json을 준비하고 개발 앱을 다시 빌드하세요.")
            alert.runModal()
            return
        }
        presentWhatsNew(announcement)
    }
#endif

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityMonitor?.invalidate()
        accessibilityMonitor = nil
        outputPrewarmTask?.cancel()
        clipboardTranslation?.onClose = nil
        clipboardTranslation?.close()
        clipboardTranslation = nil
        if let clipboardHotKeyRef { UnregisterEventHotKey(clipboardHotKeyRef) }
        coordinator.disposeOutputWindows()
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let immediateTranslationHotKeyRef { UnregisterEventHotKey(immediateTranslationHotKeyRef) }
        if let mirrorActivationHotKeyRef { UnregisterEventHotKey(mirrorActivationHotKeyRef) }
        if let benchmarkHotKeyRef { UnregisterEventHotKey(benchmarkHotKeyRef) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        if let localShortcutMonitor { NSEvent.removeMonitor(localShortcutMonitor) }
        permissionCheckGeneration &+= 1
        permissionCheckTask?.cancel()
        selector.cancel()
#if !LST_EXCLUDE_DEBUG_FEATURES
        debugCaptureTranscript?.close()
#endif
    }

    static func makeTranslationHost(_ broker: TranslationBroker) -> NSPanel {
        let panel = NSPanel(
            contentRect: CGRect(x: -10_000, y: -10_000, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: TranslationBridgeView(broker: broker))
        panel.alphaValue = 0.01
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.orderBack(nil)
        return panel
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        rebuildStatusMenu()
    }

    private func statusItemImage() -> NSImage {
        let fallback = NSImage(
            systemSymbolName: "character.bubble",
            accessibilityDescription: L10n.text("화면 번역")
        ) ?? NSImage()

        guard
            let url = Bundle.main.url(forResource: "Rearview", withExtension: "svg"),
            let image = NSImage(contentsOf: url)
        else {
            assertionFailure("Rearview.svg is missing from the application bundle")
            return fallback
        }

        image.isTemplate = true
        let height: CGFloat = 18
        image.size = NSSize(
            width: height * image.size.width / image.size.height,
            height: height
        )
        return image
    }

    private func rebuildStatusMenu() {
        statusItem.button?.image = statusItemImage()
        statusItem.menu = makeStatusMenu()
    }

#if !LST_EXCLUDE_DEBUG_FEATURES
    private var tracePresentationTimer: Task<Void,Never>?
    private func refreshTracePresentation() {
        rebuildStatusMenu()
        tracePresentationTimer?.cancel()
        guard RefreshTrace.shared.startedAt != nil else { return }
        let trace = RefreshTrace.shared
        tracePresentationTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let active = trace.isRecording || trace.isFinishing
                var title = trace.isRecording ? "갱신 추적 중 · " + trace.elapsedTitle : trace.isFinishing ? "갱신 추적 저장 중…" : "갱신 추적 저장됨 · " + (trace.lastDirectory?.path ?? "")
                if !active, trace.stopReason != "user" { title = "갱신 추적 종료 (\(trace.stopReasonTitle)) · " + (trace.lastDirectory?.path ?? "") }
                if !active, let error = trace.lastError { title = "갱신 추적 저장 실패 · " + error }
                self.coordinator.setRefreshTracePresentation(title:title, url:active ? nil:trace.lastDirectory, recording:trace.isRecording, finishing:trace.isFinishing)
                if !active {
                    self.coordinator.setDebugFeaturesEnabled(DebugFeatures.load())
                    try? await Task.sleep(for:.seconds(trace.lastError == nil ? 4 : 5))
                    if !Task.isCancelled { self.coordinator.setRefreshTracePresentation(title:"",url:nil,recording:false,finishing:false) }
                    return
                }
                try? await Task.sleep(for:.seconds(1))
            }
        }
    }
    @objc private func toggleRefreshTrace() {
        let trace = RefreshTrace.shared
        if trace.isRecording { trace.stop(); return }
        guard !trace.isFinishing, coordinator.hasActiveRefreshTraceSession else { return }
        do { try trace.start(settings:coordinator.refreshTraceSettings()); coordinator.seedRefreshTrace() }
        catch {
            tracePresentationTimer?.cancel()
            coordinator.setRefreshTracePresentation(title:"갱신 추적 시작 실패 · " + error.localizedDescription,url:nil,recording:false,finishing:false)
            tracePresentationTimer = Task { @MainActor [weak self] in
                try? await Task.sleep(for:.seconds(5))
                guard !Task.isCancelled else { return }
                self?.coordinator.setRefreshTracePresentation(title:"",url:nil,recording:false,finishing:false)
            }
        }
    }
    @objc private func openRefreshTrace() { RefreshTrace.shared.open() }
    @objc private func revealRefreshTrace() { RefreshTrace.shared.reveal() }
#endif
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
#if !LST_EXCLUDE_DEBUG_FEATURES
        if menuItem.action == #selector(toggleRefreshTrace) {
            let trace = RefreshTrace.shared
            return !trace.isFinishing && (trace.isRecording || coordinator.hasActiveRefreshTraceSession)
        }
        if menuItem.action == #selector(revealRefreshTrace) { return RefreshTrace.shared.lastDirectory != nil }
        if menuItem.action == #selector(openRefreshTrace) {
            let trace = RefreshTrace.shared
            return trace.lastDirectory != nil && !trace.isRecording && !trace.isFinishing
        }
#endif
        return menuItem.isEnabled
    }
    @objc private func exportDiagnostics() { coordinator.exportDiagnostics() }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        let selectionItem = menu.addItem(
            withTitle: L10n.text("영역 선택…"),
            action: #selector(beginSelection), keyEquivalent: ""
        )
        selectionMenuItem = selectionItem
        clipboardMenuItem = menu.addItem(
            withTitle: L10n.text("클립보드 번역"),
            action: #selector(translateClipboard), keyEquivalent: ""
        )
        settingsMenuItem = menu.addItem(
            withTitle: L10n.text("설정…"), action: #selector(showSettings),
            keyEquivalent: ""
        )
#if LST_EXCLUDE_DEBUG_FEATURES
        appUpdater.addCheckForUpdatesItem(to: menu)
#else
        menu.addItem(withTitle: L10n.text("새로운 기능 미리보기") + "…",
                     action: #selector(previewWhatsNew), keyEquivalent: "")
#endif
        updateStatusMenuShortcuts()
#if !LST_EXCLUDE_DEBUG_FEATURES
        let separator = NSMenuItem.separator()
        debugMenuSeparator = separator
        menu.addItem(separator)
        debugMenuItems = [
            menu.addItem(withTitle: L10n.text("프로파일링 시작"), action: #selector(startProfiling), keyEquivalent: ""),
            menu.addItem(withTitle: L10n.text("프로파일링 종료 및 결과 보기"), action: #selector(stopProfiling), keyEquivalent: ""),
            menu.addItem(withTitle: L10n.text("최근 프로파일 결과 보기"), action: #selector(showRecentProfile), keyEquivalent: ""),
            menu.addItem(withTitle: L10n.text("내장 벤치마크 실행 (60초)"), action: #selector(runBenchmark), keyEquivalent: "")
        ]
        setDebugMenuItemsVisible(DebugFeatures.load())
#endif
#if !LST_EXCLUDE_DEBUG_FEATURES
        let trace = RefreshTrace.shared
        let reportItem = menu.addItem(withTitle: "마지막 갱신 추적 보고서 열기", action: #selector(openRefreshTrace), keyEquivalent: "")
        reportItem.isEnabled = trace.lastDirectory != nil && !trace.isRecording && !trace.isFinishing
        let folderItem=menu.addItem(withTitle:"갱신 추적 폴더 보기",action:#selector(revealRefreshTrace),keyEquivalent:"")
        folderItem.isEnabled=trace.lastDirectory != nil
        debugMenuItems += [reportItem, folderItem]
        reportItem.isHidden = !DebugFeatures.load()
        folderItem.isHidden = !DebugFeatures.load()
#endif
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.text("진단 자료 내보내기…"), action: #selector(exportDiagnostics), keyEquivalent: "")
        menu.addItem(withTitle: L10n.text("Rearview 정보…"), action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(withTitle: L10n.text("종료"), action: #selector(quit), keyEquivalent: "")
        menu.items.forEach { item in
            if item.target == nil { item.target = self }
        }
        return menu
    }

    func statusMenuForTesting() -> NSMenu { makeStatusMenu() }

    @objc func translateClipboard() {
        guard !selector.isSelecting, !hotKeyRecording else { return }

        let input: ClipboardInput
        do {
            input = try ClipboardInput.read(from: clipboard())
        } catch {
            if let clipboardTranslation {
                clipboardTranslation.window.activate()
                clipboardTranslation.window.showNotice(error.localizedDescription, warning: true)
            } else {
                ClipboardTranslationWindow.showInputError(error.localizedDescription)
            }
            return
        }
        if clipboardTranslation == nil {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                    ?? NSScreen.main else { return }
            let translation = ClipboardTranslationCoordinator(screen: screen, defaults: defaults)
            translation.onPreferencesChange = { [weak self] preferences in
                guard let settings = self?.settingsWindow, settings.window?.isVisible == true else { return }
                settings.clipboardSettings.refresh(preferences)
            }
            translation.onClose = { [weak self] in
                guard let self else { return }
                self.clipboardTranslation = nil
                if !self.permissionsReady, self.permissionIntroductionWindow != nil ||
                    self.permissionRecoveryWindow != nil || self.accessibilityPermissionWindow != nil {
                    self.presentCurrentPermissionGate()
                }
            }
            clipboardTranslation = translation
        }
        if !permissionsReady {
            hidePermissionWindows()
            accessibilityPermissionWindow?.window?.orderOut(nil)
        }
        clipboardTranslation?.present(input)
    }

    func installShortcutDelivery() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard hotKeyID.signature == OSType(0x4C535452) else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                guard !delegate.selector.isSelecting, !delegate.hotKeyRecording else { return }
                if hotKeyID.id == 5, delegate.clipboardHotKey.isEnabled {
                    delegate.translateClipboard()
                    return
                }
                guard delegate.permissionsReady else {
                    delegate.presentCurrentPermissionGate()
                    return
                }
                if hotKeyID.id == 1 {
                    #if !LST_EXCLUDE_DEBUG_FEATURES
                    delegate.shortcutLogger.debug("Selection shortcut delivery: global")
                    #endif
                    delegate.beginSelection()
                }
                if hotKeyID.id == 2, DebugFeatures.load() { delegate.runBenchmark() }
                if hotKeyID.id == 3 { delegate.coordinator.translateImmediately() }
                if hotKeyID.id == 4 { delegate.coordinator.activateMirrorWindow() }
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        registerClipboardHotKeyIfNeeded()
        installLocalShortcutMonitor()
    }

    private func registerSessionHotKeys() {
        guard !hotKeyRecording else { return }
        if selectionHotKey.isEnabled, hotKeyRef == nil { _ = registerSelectionHotKey(selectionHotKey) }
        if immediateTranslationHotKey.isEnabled, immediateTranslationHotKeyRef == nil { _ = registerImmediateTranslationHotKey(immediateTranslationHotKey) }
        if mirrorActivationHotKey.isEnabled, mirrorActivationHotKeyRef == nil { _ = registerFixedHotKey(
            keyCode: mirrorActivationHotKey.keyCode, modifiers: mirrorActivationHotKey.modifiers, id: 4,
            reference: &mirrorActivationHotKeyRef
        ) }
        let benchmarkHotKeyID = EventHotKeyID(signature: OSType(0x4C535452), id: 2)
        RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey), benchmarkHotKeyID,
                            GetApplicationEventTarget(), 0, &benchmarkHotKeyRef)

    }

    private func installLocalShortcutMonitor() {
        localShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, NSApp.isActive, !self.hotKeyRecording, !self.selector.isSelecting
            else { return event }
            if self.handleFixedShortcut(event) { return nil }
            if handleLocalSelectionShortcut(event, hotKey: self.clipboardHotKey,
                isActive: NSApp.isActive, isRecording: self.hotKeyRecording,
                isSelecting: self.selector.isSelecting, perform: { self.translateClipboard() }) { return nil }
            if handleLocalSelectionShortcut(event, hotKey: self.selectionHotKey,
                isActive: NSApp.isActive, isRecording: self.hotKeyRecording,
                isSelecting: self.selector.isSelecting, perform: {
                    #if !LST_EXCLUDE_DEBUG_FEATURES
                    self.shortcutLogger.debug("Selection shortcut delivery: local")
                    #endif
                    self.beginSelection()
                }) { return nil }
            if self.handleToolbarShortcut(event) { return nil }
            return event
        }
    }

    /// Closing a standalone window is independent of the live session's stop shortcut.
    func handleFixedShortcut(_ event: NSEvent) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
        guard event.modifierFlags.intersection(relevant) == [.command],
              event.keyCode == kVK_ANSI_W || event.charactersIgnoringModifiers?.lowercased() == "w",
              let window = event.window ?? NSApp.keyWindow
        else { return false }

        if let clipboardTranslation, clipboardTranslation.window.owns(window) {
            if !event.isARepeat { clipboardTranslation.close() }
            return true
        }
        if window === settingsWindow?.window {
            settingsWindow?.close()
            return true
        }
        return false
    }

    private func keyWindowHasEditableTextResponder(_ window: NSWindow?) -> Bool {
        guard let textView = window?.firstResponder as? NSTextView else { return false }
        return textView.isEditable
    }

    /// Blocks the single-key session control while any text view (including a
    /// non-editable selection or search result view) is the first responder, so
    /// Space keeps its standard scrolling and editing behavior there.
    private func keyWindowHasTextViewResponder(_ window: NSWindow?) -> Bool {
        window?.firstResponder is NSTextView
    }

    func handleToolbarShortcut(_ event: NSEvent) -> Bool {
        guard let action = toolbarHotKeys.first(where: { entry in
            entry.value.isEnabled && matchesLocalShortcut(
                eventKeyCode: event.keyCode,
                eventModifiers: event.modifierFlags,
                shortcutKeyCode: entry.value.keyCode,
                shortcutModifiers: entry.value.modifiers
            )
        })?.key else { return false }
        if let clipboardTranslation, clipboardTranslation.window.owns(event.window ?? NSApp.keyWindow) {
            if action == .openSettings { showSettings(); return true }
            return clipboardTranslation.window.performShortcut(action, isRepeat: event.isARepeat)
        }
        guard permissionsReady else {
            presentCurrentPermissionGate()
            return true
        }
        if action == .overlayOriginalView {
            guard !event.isARepeat, coordinator.canToggleOverlayOriginalView,
                  coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow),
                  !keyWindowHasTextViewResponder(NSApp.keyWindow) else { return false }
            coordinator.toggleOverlayOriginalView()
            return true
        }
        if coordinator.overlayOriginalView {
            switch action {
            case .sessionControlSingleKey, .selectAll, .copySelection, .copyAndClearSelection,
                 .copyAll, .copyImage, .saveImage, .search, .selectionMode, .debugOverlay:
                return false
            default: break
            }
        }
        if action == .extractionMode {
            guard !event.isARepeat else { return true }
            Task { await coordinator.setTextExtractionMode(coordinator.textExtractionMode == .ax ? .ocr : .ax) }
            return true
        }
        guard permissionsReady else {
            presentCurrentPermissionGate()
            return true
        }
        switch action {
        case .openSettings:
            showSettings()
        case .stopTranslation:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            Task { @MainActor [weak self] in await self?.coordinator.stop() }
        case .applicationCapture:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.showApplicationCapturePopup()
        case .extractionMode, .overlayOriginalView: return true
        case .translationDirection:
            coordinator.setTranslationDirection(coordinator.currentTranslationDirection.toggled)
        case .translateEnglish:
            coordinator.setIncludesEnglish(!coordinator.includesEnglish)
        case .protectNonSourceText:
            coordinator.setProtectsNonSourceText(!coordinator.currentProtectsNonSourceText)
        case .displayMode:
            coordinator.setDisplayMode(
                TranslationDisplayMode.load() == .mirror ? .overlay : .mirror,
                focusBehavior: .transferIfDisplayIsKeyWindow
            )
        case .refreshMode:
            coordinator.setRefreshMode(
                coordinator.currentRefreshMode == .automatic ? .manual : .automatic
            )
        case .sessionControlSingleKey:
            // The bare single key must not fire while the user is typing or
            // holding the key, and only reacts when a session window is key.
            guard !event.isARepeat,
                  coordinator.isSessionActive,
                  coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow),
                  !keyWindowHasTextViewResponder(NSApp.keyWindow) else { return false }
            if coordinator.currentRefreshMode == .automatic {
                coordinator.setPaused(!coordinator.isPaused)
            } else {
                coordinator.translateImmediately()
            }
        case .selectAll, .copySelection, .copyAndClearSelection:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow),
                  !keyWindowHasEditableTextResponder(NSApp.keyWindow) else { return false }
            let character: String
            switch action {
            case .selectAll: character = "a"
            case .copySelection: character = "c"
            case .copyAndClearSelection: character = "x"
            default: fatalError("Unexpected text shortcut action")
            }
            return coordinator.performTranslationTextShortcut(character)
        case .copyAll:
            coordinator.copyAllText()
        case .copyImage:
            coordinator.copyImage()
        case .saveImage:
            coordinator.saveImage()
        case .search:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.showSearch()
        case .selectionMode:
            coordinator.toggleSelectionMode()
        case .modeSpecificDisplayControl:
            coordinator.toggleModeSpecificDisplayControl()
        case .zoomOut:
            coordinator.scaleMirrorContent(by: 1 / 1.1)
        case .zoomActual:
            coordinator.restoreMirrorContentSize()
        case .zoomIn:
            coordinator.scaleMirrorContent(by: 1.1)
        case .fitWindowToContent:
            coordinator.fitMirrorWindowToContent()
        case .followSelectionSize:
            let enabled = !coordinator.isMirrorFollowsSelectionSize
            coordinator.setMirrorFollowsSelectionSize(enabled)
            MirrorFollowsSelectionSize.save(enabled)
        case .dockTop:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.toggleMirrorDocking(.top)
        case .dockBottom:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.toggleMirrorDocking(.bottom)
        case .dockLeft:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.toggleMirrorDocking(.left)
        case .dockRight:
            guard coordinator.isTranslationSessionKeyWindow(NSApp.keyWindow) else { return false }
            coordinator.toggleMirrorDocking(.right)
        case .debugOverlay:
            coordinator.toggleOCRDebugOverlay()
        }
        return true
    }

    private func registerFixedHotKey(
        keyCode: UInt32, modifiers: UInt32, id: UInt32,
        reference: inout EventHotKeyRef?
    ) -> Bool {
        var newReference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C535452), id: id)
        let status = RegisterEventHotKey(
            keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &newReference
        )
        guard status == noErr, let newReference else { return false }
        if let reference { UnregisterEventHotKey(reference) }
        reference = newReference
        return true
    }

    private func registerClipboardHotKeyIfNeeded() {
        guard clipboardHotKey.isEnabled, clipboardHotKeyRef == nil else { return }
        // A pre-existing user assignment wins over the new default.
        guard shortcutRegistrationIsAvailable(keyCode: clipboardHotKey.keyCode,
            modifiers: clipboardHotKey.modifiers, excluding: "clipboardTranslation") else {
            _ = removeClipboardHotKey()
            return
        }
        // Another process may own the combination temporarily. Keep the saved
        // assignment and the in-app shortcut so a relaunch can retry registration.
        if !registerFixedHotKey(keyCode: clipboardHotKey.keyCode, modifiers: clipboardHotKey.modifiers,
                                id: 5, reference: &clipboardHotKeyRef) {
            shortcutLogger.warning("Clipboard shortcut registration failed")
        }
    }

    private func changeClipboardHotKey(_ value: SelectionHotKey) -> Bool {
        guard value != clipboardHotKey else { return true }
        guard shortcutRegistrationIsAvailable(keyCode: value.keyCode, modifiers: value.modifiers,
                                              excluding: "clipboardTranslation"),
              registerFixedHotKey(keyCode: value.keyCode, modifiers: value.modifiers,
                                  id: 5, reference: &clipboardHotKeyRef) else { return false }
        clipboardHotKey = value
        ClipboardTranslationHotKey.save(value, to: defaults)
        updateStatusMenuShortcuts()
        return true
    }

    private func removeClipboardHotKey() -> Bool {
        if let clipboardHotKeyRef { UnregisterEventHotKey(clipboardHotKeyRef) }
        clipboardHotKeyRef = nil
        clipboardHotKey = SelectionHotKey(keyCode: clipboardHotKey.keyCode, modifiers: clipboardHotKey.modifiers,
                                          keyLabel: clipboardHotKey.keyLabel, isEnabled: false)
        ClipboardTranslationHotKey.save(clipboardHotKey, to: defaults)
        updateStatusMenuShortcuts()
        return true
    }

    private func registerImmediateTranslationHotKey(_ hotKey: ImmediateTranslationHotKey) -> Bool {
        var newReference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C535452), id: 3)
        let status = RegisterEventHotKey(
            hotKey.keyCode, hotKey.modifiers, hotKeyID,
            GetApplicationEventTarget(), 0, &newReference
        )
        guard status == noErr, let newReference else { return false }
        if let immediateTranslationHotKeyRef { UnregisterEventHotKey(immediateTranslationHotKeyRef) }
        immediateTranslationHotKeyRef = newReference
        immediateTranslationHotKey = hotKey
        return true
    }

    private func registerSelectionHotKey(_ hotKey: SelectionHotKey) -> Bool {
        var newReference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4C535452), id: 1)
        let status = RegisterEventHotKey(
            hotKey.keyCode, hotKey.modifiers, hotKeyID,
            GetApplicationEventTarget(), 0, &newReference
        )
        #if !LST_EXCLUDE_DEBUG_FEATURES
        shortcutLogger.debug("Selection hotkey registration: status=\(status), hasReference=\(newReference != nil)")
        #endif
        guard status == noErr, let newReference else { return false }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = newReference
        selectionHotKey = hotKey
        updateSelectionMenuShortcut()
        return true
    }

    private func updateSelectionMenuShortcut() {
        guard let selectionMenuItem else { return }
        applyMenuShortcut(selectionHotKey, to: selectionMenuItem)
    }

    private func updateStatusMenuShortcuts() {
        updateSelectionMenuShortcut()
        if let clipboardMenuItem { applyMenuShortcut(clipboardHotKey, to: clipboardMenuItem) }
        if let settingsMenuItem {
            applyMenuShortcut(
                toolbarHotKeys[.openSettings]
                    ?? ToolbarHotKey.load(action: .openSettings),
                to: settingsMenuItem
            )
        }
    }

    private func setHotKeyRecording(_ recording: Bool) {
        guard hotKeyRecording != recording else { return }
        hotKeyRecording = recording
        if recording {
            [hotKeyRef, immediateTranslationHotKeyRef, mirrorActivationHotKeyRef, clipboardHotKeyRef,
             benchmarkHotKeyRef].compactMap { $0 }.forEach {
                UnregisterEventHotKey($0)
            }
            hotKeyRef = nil; immediateTranslationHotKeyRef = nil; clipboardHotKeyRef = nil
            mirrorActivationHotKeyRef = nil; benchmarkHotKeyRef = nil
        } else {
            registerClipboardHotKeyIfNeeded()
            if hasInstalledApplicationServices { registerSessionHotKeys() }
        }
    }

    private func shortcutRegistrationIsAvailable(
        keyCode: UInt32, modifiers: UInt32, excluding identifier: String
    ) -> Bool {
        let globalShortcuts = [
            ConfiguredShortcut(identifier: "clipboardTranslation", keyCode: clipboardHotKey.keyCode,
                               modifiers: clipboardHotKey.modifiers, isEnabled: clipboardHotKey.isEnabled),
            ConfiguredShortcut(identifier: "selection", keyCode: selectionHotKey.keyCode,
                               modifiers: selectionHotKey.modifiers, isEnabled: selectionHotKey.isEnabled),
            ConfiguredShortcut(identifier: "immediateTranslation", keyCode: immediateTranslationHotKey.keyCode,
                               modifiers: immediateTranslationHotKey.modifiers, isEnabled: immediateTranslationHotKey.isEnabled),
            ConfiguredShortcut(identifier: "mirrorActivation", keyCode: mirrorActivationHotKey.keyCode,
                               modifiers: mirrorActivationHotKey.modifiers, isEnabled: mirrorActivationHotKey.isEnabled),
        ]
        let toolbarShortcuts = toolbarHotKeys.map { action, hotKey in
            ConfiguredShortcut(identifier: "toolbar.\(action.rawValue)", keyCode: hotKey.keyCode,
                               modifiers: hotKey.modifiers, isEnabled: hotKey.isEnabled)
        }
        return isShortcutRegistrationAvailable(
            keyCode: keyCode, modifiers: modifiers, identifier: identifier,
            existing: globalShortcuts + toolbarShortcuts
        )
    }

    private func changeToolbarHotKey(
        _ action: ToolbarShortcutAction, _ hotKey: ToolbarHotKey
    ) -> Bool {
        guard shortcutRegistrationIsAvailable(
            keyCode: hotKey.keyCode, modifiers: hotKey.modifiers,
            excluding: "toolbar.\(action.rawValue)"
        ) else {
            return false
        }
        toolbarHotKeys[action] = hotKey
        hotKey.save(action: action)
        updateStatusMenuShortcuts()
        coordinator.refreshShortcutToolTips()
        clipboardTranslation?.window.controlBar.refreshShortcutToolTips()
        return true
    }

    private func removeToolbarHotKey(_ action: ToolbarShortcutAction) -> Bool {
        let disabled = ToolbarHotKey(
            keyCode: toolbarHotKeys[action]?.keyCode ?? 0,
            modifiers: toolbarHotKeys[action]?.modifiers ?? 0,
            keyLabel: toolbarHotKeys[action]?.keyLabel ?? "",
            isEnabled: false
        )
        toolbarHotKeys[action] = disabled
        disabled.save(action: action)
        updateStatusMenuShortcuts()
        coordinator.refreshShortcutToolTips()
        clipboardTranslation?.window.controlBar.refreshShortcutToolTips()
        return true
    }

    /// Records a selection-screen single key. Rejects `Esc` (reserved for
    /// cancel) and duplicates of the other selection keys.
    private func changeSelectionShortcut(
        _ action: SelectionShortcutAction, _ hotKey: ToolbarHotKey
    ) -> Bool {
        if hotKey.keyCode == UInt32(kVK_Escape) { return false }
        for other in SelectionShortcutAction.availableActions where other != action {
            let existing = ToolbarHotKey.load(selectionAction: other)
            if existing.isEnabled && existing.keyCode == hotKey.keyCode { return false }
        }
        hotKey.save(selectionAction: action)
        return true
    }

    private func removeSelectionShortcut(_ action: SelectionShortcutAction) -> Bool {
        let current = ToolbarHotKey.load(selectionAction: action)
        let disabled = ToolbarHotKey(
            keyCode: current.keyCode, modifiers: 0,
            keyLabel: current.keyLabel, isEnabled: false
        )
        disabled.save(selectionAction: action)
        return true
    }

    private func removeSelectionHotKey() -> Bool {
        if let ref = hotKeyRef { UnregisterEventHotKey(ref); hotKeyRef = nil }
        selectionHotKey = SelectionHotKey(keyCode: selectionHotKey.keyCode, modifiers: selectionHotKey.modifiers, keyLabel: selectionHotKey.keyLabel, isEnabled: false)
        selectionHotKey.save(); updateSelectionMenuShortcut(); return true
    }

    private func removeImmediateTranslationHotKey() -> Bool {
        if let ref = immediateTranslationHotKeyRef { UnregisterEventHotKey(ref); immediateTranslationHotKeyRef = nil }
        immediateTranslationHotKey = ImmediateTranslationHotKey(keyCode: immediateTranslationHotKey.keyCode, modifiers: immediateTranslationHotKey.modifiers, keyLabel: immediateTranslationHotKey.keyLabel, isEnabled: false)
        immediateTranslationHotKey.save(); return true
    }

    private func removeMirrorActivationHotKey() -> Bool {
        if let ref = mirrorActivationHotKeyRef { UnregisterEventHotKey(ref); mirrorActivationHotKeyRef = nil }
        mirrorActivationHotKey = MirrorActivationHotKey(keyCode: mirrorActivationHotKey.keyCode, modifiers: mirrorActivationHotKey.modifiers, keyLabel: mirrorActivationHotKey.keyLabel, isEnabled: false)
        mirrorActivationHotKey.save(); return true
    }

    private func changeSelectionHotKey(_ hotKey: SelectionHotKey) -> Bool {
        guard hotKey != selectionHotKey else { return true }
        guard shortcutRegistrationIsAvailable(
            keyCode: hotKey.keyCode, modifiers: hotKey.modifiers, excluding: "selection"
        ) else { return false }
        guard registerSelectionHotKey(hotKey) else { return false }
        hotKey.save()
        return true
    }

    private func changeImmediateTranslationHotKey(_ hotKey: ImmediateTranslationHotKey) -> Bool {
        guard hotKey != immediateTranslationHotKey else { return true }
        guard shortcutRegistrationIsAvailable(
            keyCode: hotKey.keyCode, modifiers: hotKey.modifiers,
            excluding: "immediateTranslation"
        ) else { return false }
        guard registerImmediateTranslationHotKey(hotKey) else { return false }
        hotKey.save()
        return true
    }

    private func changeMirrorActivationHotKey(_ hotKey: MirrorActivationHotKey) -> Bool {
        guard hotKey != mirrorActivationHotKey else { return true }
        guard shortcutRegistrationIsAvailable(
            keyCode: hotKey.keyCode, modifiers: hotKey.modifiers,
            excluding: "mirrorActivation"
        ) else { return false }
        guard registerFixedHotKey(keyCode: hotKey.keyCode, modifiers: hotKey.modifiers, id: 4, reference: &mirrorActivationHotKeyRef) else { return false }
        mirrorActivationHotKey = hotKey
        hotKey.save()
        return true
    }

    @objc func beginSelection() {
        guard !selector.isSelecting else { return }
        guard permissionsReady else {
            presentCurrentPermissionGate()
            return
        }

        // During selection the mode toggle and docking directions use their
        // own single-key shortcuts (no modifier), configured in the settings.
        let dockingShortcuts = Dictionary(uniqueKeysWithValues: MirrorDockingState.allCases.compactMap {
            state in state.selectionShortcutAction.map { (state, ToolbarHotKey.load(selectionAction: $0)) }
        })
        let displayModeShortcut = ToolbarHotKey.load(selectionAction: .displayMode)
        // No session exists yet, so the selection border can only reflect the
        // persisted refresh mode (manual = purple, otherwise automatic) and
        // the region border opacity setting.
        let presentationState: RegionBorderController.PresentationState =
            RefreshMode.load() == .manual ? .manual : .automatic
        var suspensionToken: UUID?
        self.selector.select(
            displayMode: TranslationDisplayMode.load(),
            dockingShortcuts: dockingShortcuts,
            displayModeShortcut: displayModeShortcut,
            presentationState: presentationState,
            regionBorderOpacity: RegionBorderOpacity.load(),
            willBegin: { suspensionToken = self.coordinator.suspendForSelection() }
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let selectionResult):
                self.coordinator.selectionDidFinish(token: suspensionToken, cancelled: false)
                self.startSession(selectionResult, selectionToken: suspensionToken)
            case .failure(let error):
                self.coordinator.resumeAfterSelection(token: suspensionToken) { [weak self] error in
                    if self?.isScreenCapturePermissionError(error) == true { self?.show(error: error) }
                }
                if !(error is CancellationError) { self.show(error: error) }
            }
        }
    }

    private func startSession(
        _ selectionResult: ScreenSelectionResult,
        selectionToken: UUID? = nil,
        debugCaptureTranscript: DebugCaptureTextTranscript? = nil,
        onComplete: ((Error?) -> Void)? = nil
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The coordinator presents immediately and serializes capture retirement
            // separately, so a slow stop cannot hold up the new surface.
            do {
                guard self.permissionsReady else { self.presentCurrentPermissionGate(); return }
                try await self.coordinator.start(
                    screen: selectionResult.screen,
                    selection: selectionResult.selection,
                    initialDockingState: selectionResult.initialDockingState,
                    initialDisplayMode: selectionResult.displayMode,
                    mirrorUpdateStyle: self.mirrorUpdateStyle,
                    captureTarget: selectionResult.application.map(CaptureTarget.application) ?? .allContent,
                    debugCaptureTranscript: debugCaptureTranscript, selectionToken: selectionToken
                )
                onComplete?(nil)
            } catch {
                onComplete?(error)
                if !(error is CancellationError), self.isScreenCapturePermissionError(error) { self.show(error: error) }
            }
        }
    }

#if !LST_EXCLUDE_DEBUG_FEATURES
    private func showDebugCaptureStatusWindow(
        region: DebugSelectionRegion, transcriptURL: URL?
    ) {
        let size = NSSize(width: 480, height: 184)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Rearview Debug Capture"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.level = .normal

        debugCaptureTranscriptURL = transcriptURL
        debugCaptureDetails = String(
            format: "Region: %.3f, %.3f, %.3f, %.3f\nTranscript: %@",
            Double(region.x), Double(region.y), Double(region.width), Double(region.height),
            transcriptURL?.path ?? "unavailable"
        )
        let label = NSTextField(wrappingLabelWithString:
            "Capture session: starting\n\(debugCaptureDetails)"
        )
        label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        label.maximumNumberOfLines = 0
        label.setAccessibilityIdentifier("rearview.debug-capture-status")
        label.frame = NSRect(x: 14, y: 58, width: size.width - 28, height: 112)
        label.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(label)

        let translateButton = NSButton(
            title: "Translate now",
            target: self,
            action: #selector(debugTranslateImmediately)
        )
        translateButton.bezelStyle = .rounded
        translateButton.setAccessibilityIdentifier("rearview.debug-translate-now")
        translateButton.isEnabled = false
        translateButton.frame = NSRect(x: 14, y: 12, width: 140, height: 30)
        debugTranslateButton = translateButton
        window.contentView?.addSubview(translateButton)

        let transcriptButton = NSButton(
            title: "Show transcript",
            target: self,
            action: #selector(showDebugCaptureTranscript)
        )
        transcriptButton.bezelStyle = .rounded
        transcriptButton.setAccessibilityIdentifier("rearview.debug-show-transcript")
        transcriptButton.isEnabled = transcriptURL != nil
        transcriptButton.frame = NSRect(x: 164, y: 12, width: 150, height: 30)
        window.contentView?.addSubview(transcriptButton)

        window.setFrameOrigin(NSPoint(
            x: (NSScreen.main?.visibleFrame.minX ?? 0) + 12,
            y: (NSScreen.main?.visibleFrame.maxY ?? size.height) - size.height - 12
        ))
        debugCaptureWindow = window
        debugCaptureStatusLabel = label
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateDebugCaptureStatus(error: Error?) {
        if let error {
            debugCaptureStatusLabel?.stringValue =
                "Capture session: failed\n\(error.localizedDescription)\n\(debugCaptureDetails)"
            debugTranslateButton?.isEnabled = false
        } else {
            debugCaptureStatusLabel?.stringValue = "Capture session: active\n\(debugCaptureDetails)"
            debugTranslateButton?.isEnabled = true
        }
    }

    @objc private func debugTranslateImmediately() {
        coordinator.translateImmediately()
    }

    @objc private func showDebugCaptureTranscript() {
        guard let debugCaptureTranscriptURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([debugCaptureTranscriptURL])
    }

    private func debugSelectionRegionFromCommandLine() -> DebugSelectionRegion? {
        guard let argument = CommandLine.arguments.first(where: {
            $0.hasPrefix("--debug-select-region=")
        }) else { return nil }
        let value = String(argument.dropFirst("--debug-select-region=".count))
        guard let region = DebugSelectionRegion(argumentValue: value) else {
            shortcutLogger.error(
                "Ignoring invalid --debug-select-region; expected normalized x,y,width,height"
            )
            return nil
        }
        return region
    }
#endif

    private func selectMirrorUpdateStyle(_ style: MirrorUpdateStyle) {
        guard mirrorUpdateStyle != style else { return }
        mirrorUpdateStyle = style
        style.save()
        Task { await coordinator.setMirrorUpdateStyle(style) }
    }

    @objc private func showSettings() {
        let controller: SettingsWindowController
        if let settingsWindow {
            controller = settingsWindow
        } else {
            controller = SettingsWindowController(clipboardDefaults: defaults)
            controller.clipboardSettings.onChange = { [weak self] preferences in
                self?.clipboardTranslation?.apply(preferences)
            }
            controller.launchAtLoginStatusProvider = { SMAppService.mainApp.status }
            controller.onSettingsReset = { [weak self] in self?.applyResetSettings() }
#if LST_EXCLUDE_DEBUG_FEATURES
            controller.updateSettingsProvider = { [weak self] in
                self?.appUpdater.settingsSnapshot ?? .defaults
            }
            controller.onAutomaticChecksChange = { [weak self] enabled in
                self?.appUpdater.setAutomaticallyChecksForUpdates(enabled)
            }
            controller.onAutomaticDownloadsChange = { [weak self] enabled in
                self?.appUpdater.setAutomaticallyDownloadsUpdates(enabled)
            }
#endif
            controller.onDebugFeaturesChange = { [weak self] enabled in self?.setDebugFeaturesEnabled(enabled) }
            controller.onFontCorrectionChange = { [weak self] in self?.coordinator.refreshFontCorrection() }
            controller.onMirrorBackgroundOpacityChange = { [weak self] opacity in self?.coordinator.setMirrorBackgroundOpacity(opacity) }
            controller.onDisplayModeChange = { [weak self] mode in
                self?.coordinator.setDisplayMode(mode)
            }
            controller.onDisplayLanguageChange = { [weak self] language in
                Task { @MainActor [weak self] in self?.applyDisplayLanguage(language) }
            }
            controller.onExtractionModeChange = { [weak self] mode in
                Task { await self?.coordinator.setTextExtractionMode(mode) }
            }
            coordinator.onExtractionModeChange = { [weak controller] _ in controller?.refresh() }
            controller.onTranslationDirectionChange = { [weak self] direction in
                self?.coordinator.setTranslationDirection(direction)
            }
            controller.onEnglishTranslationChange = { [weak self] in self?.coordinator.setIncludesEnglish($0) }
            controller.onNonSourceTextProtectionChange = { [weak self] enabled in
                self?.coordinator.setProtectsNonSourceText(enabled)
            }
            controller.onOverlayOpacityChange = { [weak self] opacity in
                self?.coordinator.setOverlayOpacity(opacity)
            }
            controller.onInactiveRegionBorderOpacityChange = { [weak self] opacity in
                self?.coordinator.setInactiveRegionBorderOpacity(opacity)
            }
            controller.onOverlayControlBarOpacityChange = { [weak self] opacity in
                self?.coordinator.setOverlayControlBarOpacity(opacity)
            }
            controller.onActiveOverlayControlBarOpacityChange = { [weak self] opacity in
                self?.coordinator.setActiveOverlayControlBarOpacity(opacity)
            }
            controller.onOverlayMouseEventIgnoringChange = { [weak self] enabled in
                self?.coordinator.setOverlayIgnoresMouseEvents(enabled)
            }
            controller.onRegionBorderOpacityChange = { [weak self] opacity in self?.coordinator.setRegionBorderOpacity(opacity) }
            controller.onMirrorAlwaysOnTopChange = { [weak self] enabled in self?.coordinator.setMirrorAlwaysOnTop(enabled) }
            controller.onMirrorFollowSelectionSizeChange = { [weak self] enabled in
                self?.coordinator.setMirrorFollowsSelectionSize(enabled)
            }
            controller.onTargetApplicationTrackingChange = { [weak self] enabled in
                self?.coordinator.setTargetApplicationTracking(enabled)
            }
            controller.onLaunchAtLoginChange = { [weak self] enabled in
                self?.setLaunchAtLogin(enabled) ?? false
            }
            controller.onMirrorUpdateStyleChange = { [weak self] style in
                self?.selectMirrorUpdateStyle(style)
            }
            controller.onSelectionHotKeyChange = { [weak self] hotKey in
                self?.changeSelectionHotKey(hotKey) ?? false
            }
            controller.onClipboardTranslationHotKeyChange = { [weak self] hotKey in
                self?.changeClipboardHotKey(hotKey) ?? false
            }
            controller.onClipboardTranslationHotKeyRemove = { [weak self] in self?.removeClipboardHotKey() ?? false }
            controller.onImmediateTranslationHotKeyChange = { [weak self] hotKey in
                self?.changeImmediateTranslationHotKey(hotKey) ?? false
            }
            controller.onMirrorActivationHotKeyChange = { [weak self] hotKey in
                self?.changeMirrorActivationHotKey(hotKey) ?? false
            }
            controller.onHotKeyRecordingChange = { [weak self] recording in
                self?.setHotKeyRecording(recording)
            }
            controller.onSelectionHotKeyRemove = { [weak self] in self?.removeSelectionHotKey() ?? false }
            controller.onImmediateTranslationHotKeyRemove = { [weak self] in self?.removeImmediateTranslationHotKey() ?? false }
            controller.onMirrorActivationHotKeyRemove = { [weak self] in self?.removeMirrorActivationHotKey() ?? false }
            controller.onToolbarHotKeyChange = { [weak self] action, hotKey in
                self?.changeToolbarHotKey(action, hotKey) ?? false
            }
            controller.onToolbarHotKeyRemove = { [weak self] action in
                self?.removeToolbarHotKey(action) ?? false
            }
            controller.onSelectionShortcutChange = { [weak self] action, hotKey in
                self?.changeSelectionShortcut(action, hotKey) ?? false
            }
            controller.onSelectionShortcutRemove = { [weak self] action in
                self?.removeSelectionShortcut(action) ?? false
            }
            controller.onAXCoordinateCorrectionChange = { [weak self] in
                self?.coordinator.coordinateCorrectionChanged()
            }
            controller.onCapturePolicyChange = { [weak self] _ in
                // Editing can end immediately before an engine switch. Read the
                // current provider's saved policy when this queued task executes.
                Task { await self?.coordinator.setCapturePolicy(CapturePolicy.load()) }
            }
            controller.onOCRProviderChange = { [weak self] _ in
                self?.coordinator.ocrProviderChanged()
            }
            controller.onOCRSettingsChange = { [weak self] mode, settings in
                self?.coordinator.setOCRSettings(settings, mode: mode)
            }
            controller.onRefinementOCRPolicyChange = { [weak self] policy in
                self?.coordinator.setRefinementOCRPolicy(policy)
            }
            coordinator.onDisplayModeChange = { [weak controller] _ in controller?.refresh() }
            coordinator.onTranslationDirectionChange = { [weak controller] _ in controller?.refresh() }
            coordinator.onEnglishTranslationChange = { [weak controller] _ in controller?.refresh() }
            coordinator.onNonSourceTextProtectionChange = { [weak controller] _ in controller?.refresh() }
            coordinator.onOverlayPresentationChange = { [weak controller] in
                controller?.refresh()
            }
            settingsWindow = controller
            coordinator.onOpenSettings = { [weak self] in self?.showSettings() }
        }
        controller.refresh()
        controller.showWindow(nil)
        controller.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showAbout() {
        let controller = aboutWindow ?? AboutWindowController()
        aboutWindow = controller
        refreshAboutWindow()
        controller.showWindow(nil)
        controller.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func refreshAboutWindow() {
        guard let aboutWindow else { return }
        let language = AppDisplayLanguage.load(from: defaults)
        aboutWindow.refreshLocalization(language: language)
        if let announcement = WhatsNew.load(version: appVersion, language: language) {
            aboutWindow.onShowWhatsNew = { [weak self] in self?.presentWhatsNew(announcement) }
        } else {
            aboutWindow.onShowWhatsNew = nil
        }
    }

    private func setDebugMenuItemsVisible(_ visible: Bool) {
        debugMenuSeparator?.isHidden = !visible
        debugMenuItems.forEach { $0.isHidden = !visible }
    }

    private func applyDisplayLanguage(
        _ language: AppDisplayLanguage,
        persistSelection: Bool = true
    ) {
        if persistSelection { language.save() }
        rebuildStatusMenu()
        coordinator.refreshLocalization()
        clipboardTranslation?.window.refreshLocalization()
        summaryWindow?.refreshLocalization()
        refreshAboutWindow()
        permissionIntroductionWindow?.refreshLocalization()
        permissionRecoveryWindow?.refreshLocalization()
        accessibilityPermissionWindow?.refreshLocalization()

        let shouldReopenSettings = settingsWindow?.window?.isVisible == true
        settingsWindow?.close()
        settingsWindow = nil
        if shouldReopenSettings { showSettings() }
    }

    private func setDebugFeaturesEnabled(_ enabled: Bool) {
        setDebugMenuItemsVisible(enabled)
        coordinator.setDebugFeaturesEnabled(enabled)
    }

    private func applyResetSettings() {
        setHotKeyRecording(true)
        clipboardHotKey = ClipboardTranslationHotKey.load(from: defaults)
        selectionHotKey = SelectionHotKey.load()
        immediateTranslationHotKey = ImmediateTranslationHotKey.load()
        mirrorActivationHotKey = MirrorActivationHotKey.load()
        toolbarHotKeys = Dictionary(
            uniqueKeysWithValues: ToolbarShortcutAction.configurableActions.map {
                ($0, ToolbarHotKey.load(action: $0))
            }
        )
        setHotKeyRecording(false)
        clipboardTranslation?.window.controlBar.refreshShortcutToolTips()
        clipboardTranslation?.apply(.load(from: defaults), reset: true)
        mirrorUpdateStyle = MirrorUpdateStyle.load()
        updateStatusMenuShortcuts()
        setDebugFeaturesEnabled(DebugFeatures.load())
        let mode = TranslationDisplayMode.load()
        coordinator.setDebugFeaturesEnabled(DebugFeatures.load())
        coordinator.setMirrorAlwaysOnTop(MirrorAlwaysOnTop.load())
        coordinator.reloadDisplaySettings()
        coordinator.setDisplayMode(mode)
        Task { await coordinator.setTextExtractionMode(TextExtractionPreference.load()) }
        coordinator.setTranslationDirection(TranslationDirection.load())
        coordinator.setIncludesEnglish(EnglishTranslationPreference.load())
        coordinator.setProtectsNonSourceText(TranslationTextProtection.load())
        coordinator.setMirrorFollowsSelectionSize(MirrorFollowsSelectionSize.load())
        coordinator.setTargetApplicationTracking(TargetApplicationTracking.load())
        _ = synchronizeLaunchAtLogin(showError: true)
#if LST_EXCLUDE_DEBUG_FEATURES
        appUpdater.resetSettings()
#endif
        Task { await coordinator.setMirrorUpdateStyle(mirrorUpdateStyle) }
        Task { await coordinator.setCapturePolicy(CapturePolicy.load()) }
        coordinator.ocrProviderChanged()
        coordinator.setRefinementOCRPolicy(RefinementOCRPolicy.load())
        for mode in [OCRMode.realtime, .refinement] {
            coordinator.setOCRSettings(OCRSettings.load(mode: mode), mode: mode)
        }
        applyDisplayLanguage(.load(), persistSelection: false)
    }

    private func synchronizeLaunchAtLogin(showError: Bool = false) -> Bool {
        let service = SMAppService.mainApp
        let enabled = LaunchAtLogin.load()
        let desiredAction = LaunchAtLogin.action(for: enabled, status: service.status)
        guard desiredAction != .none else { return true }
        return setLaunchAtLogin(enabled, showError: showError)
    }

    private func setLaunchAtLogin(_ enabled: Bool, showError: Bool = true) -> Bool {
        let service = SMAppService.mainApp
        let action = LaunchAtLogin.action(for: enabled, status: service.status)

        do {
            switch action {
            case .none:
                break
            case .register:
                try service.register()
            case .unregister:
                try service.unregister()
            }
            LaunchAtLogin.save(enabled)
            return true
        } catch {
            // The system state may have changed between the status read and
            // the operation. Treat the requested state as successful when it
            // is already reflected after the error.
            if LaunchAtLogin.isEnabled(service.status) == enabled {
                LaunchAtLogin.save(enabled)
                return true
            }
            if showError {
                let alert = NSAlert()
                alert.messageText = L10n.text("자동 실행 설정 실패")
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: L10n.text("확인"))
                alert.runModal()
            }
            return false
        }
    }
    @objc private func startProfiling() {
        PerformanceProfiler.shared.start()
        showNotification(
            title: L10n.text("프로파일링 시작"),
            body: L10n.text("번역 영역을 사용한 뒤 메뉴에서 프로파일링을 종료하세요.")
        )
    }

    @objc private func stopProfiling() {
        guard let report = PerformanceProfiler.shared.stop() else {
            show(error: NSError(domain: "Profiler", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("활성 프로파일링 세션이 없습니다.")
            ]))
            return
        }
        present(report)
    }

    @objc private func showRecentProfile() {
        guard let report = PerformanceProfiler.shared.mostRecentReport else {
            show(error: NSError(domain: "Profiler", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("아직 생성된 프로파일 결과가 없습니다.")
            ]))
            return
        }
        present(report)
    }

    @objc private func runBenchmark() {
        Task { await runBenchmarkSession() }
    }

    private func runBenchmarkSession() async {
        await coordinator.stop()
        benchmarkProcess?.terminate()
        guard let helperURL = benchmarkExecutableURL(), let screen = NSScreen.main else {
            show(error: NSError(domain: "Benchmark", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L10n.text(
                    "BenchmarkFixture 실행 파일을 찾을 수 없습니다. 앱 번들을 다시 패키징하세요."
                )
            ]))
            return
        }
        let process = Process()
        process.executableURL = helperURL
        do { try process.run() } catch { show(error: error); return }
        benchmarkProcess = process
        try? await Task.sleep(for: .seconds(1))
        let rect = benchmarkFrame(in: screen.visibleFrame)
        PerformanceProfiler.shared.start(benchmark: true)
        do {
            let captureTarget = CaptureTarget.application(CaptureApplication(
                processID: process.processIdentifier,
                bundleIdentifier: "io.github.bloodybear.rearview.benchmark",
                name: "BenchmarkFixture"
            ))
            try await coordinator.start(
                screen: screen, selection: rect,
                mirrorUpdateStyle: mirrorUpdateStyle,
                captureTarget: captureTarget,
                benchmarkDiagnostics: true
            )
            showNotification(
                title: L10n.text("벤치마크 실행 중"),
                body: L10n.text("정적 화면, 스크롤, 장면 전환을 60초 동안 측정합니다.")
            )
            try? await Task.sleep(for: .seconds(60))
            await coordinator.stop()
            process.terminate()
            benchmarkProcess = nil
            if let report = PerformanceProfiler.shared.stop() { present(report) }
            if CommandLine.arguments.contains("--benchmark-exit") { NSApp.terminate(nil) }
        } catch {
            process.terminate()
            _ = PerformanceProfiler.shared.stop()
            show(error: error)
            if CommandLine.arguments.contains("--benchmark-exit") { NSApp.terminate(nil) }
        }
    }

    private func benchmarkExecutableURL() -> URL? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/BenchmarkFixture.app/Contents/MacOS/BenchmarkFixture")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("BenchmarkFixture")
        if let sibling, FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        return nil
    }

    private func benchmarkFrame(in visibleFrame: CGRect) -> CGRect {
        let size = CGSize(width: min(1000, visibleFrame.width - 40), height: min(700, visibleFrame.height - 60))
        return CGRect(x: visibleFrame.midX - size.width / 2, y: visibleFrame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private func present(_ report: SessionReport) {
        let files = try? ProfileReportWriter.save(report)
        let controller = ProfileSummaryWindowController(report: report, files: files)
        summaryWindow = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showNotification(title: String, body: String) {
        statusItem.button?.toolTip = "\(title): \(body)"
        statusItem.button?.contentTintColor = .systemOrange
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.statusItem.button?.contentTintColor = nil
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func presentCurrentPermissionGate() {
        guard !permissionsReady else { return }
        if screenCapturePermissionGranted && !accessibilityTrusted() {
            if hasInstalledApplicationServices { coordinator.setAccessibilityPermissionAvailable(false) }
            continueAfterScreenCapturePermission()
            return
        }
        if let accessibilityPermissionWindow {
            presentPermissionWindow(accessibilityPermissionWindow)
        } else if permissionRecoveryWindow != nil {
            showPermissionRecoveryWindow()
        } else if permissionIntroductionWindow != nil {
            showPermissionIntroductionWindow()
        } else if permissionCheckTask == nil {
            showPermissionIntroductionWindow()
        }
    }

    private func showPermissionIntroductionWindow() {
        let controller = makePermissionIntroductionWindowIfNeeded()
        presentPermissionWindow(controller)
    }

    private func makePermissionIntroductionWindowIfNeeded()
        -> ScreenCapturePermissionWindowController
    {
        if let permissionIntroductionWindow { return permissionIntroductionWindow }
        let controller = ScreenCapturePermissionWindowController(kind: .introduction)
        controller.onContinue = { [weak self] in
            self?.continueScreenCapturePermissionRequest()
        }
        controller.onQuit = { [weak self] in self?.quit() }
        permissionIntroductionWindow = controller
        return controller
    }

    private func continueScreenCapturePermissionRequest() {
        permissionIntroductionWindow?.window?.orderOut(nil)
        showPermissionRequiredWindow()
        startScreenCapturePermissionProbe()
    }

    private func showPermissionRequiredWindow() {
        let controller = makePermissionRecoveryWindowIfNeeded()
        controller.showPermissionRequired()
        presentPermissionWindow(controller)
    }

    private func showPermissionRecoveryWindow() {
        let controller = makePermissionRecoveryWindowIfNeeded()
        presentPermissionWindow(controller)
    }

    private func makePermissionRecoveryWindowIfNeeded()
        -> ScreenCapturePermissionWindowController
    {
        if let permissionRecoveryWindow { return permissionRecoveryWindow }
        let controller = ScreenCapturePermissionWindowController(kind: .recovery)
        controller.onOpenSystemSettings = { [weak self] in
            self?.openScreenCaptureSettings()
        }
        controller.onRetryPermission = { [weak self] in
            self?.startScreenCapturePermissionProbe()
        }
        controller.onConfirmPermission = { [weak self] in
            self?.confirmScreenCapturePermission()
        }
        controller.onRecoveryWindowBecameKey = { [weak self] in
            self?.startScreenCapturePermissionProbe()
        }
        controller.onQuit = { [weak self] in self?.quit() }
        permissionRecoveryWindow = controller
        return controller
    }

    private func presentPermissionWindow(
        _ controller: ScreenCapturePermissionWindowController
    ) {
        let wasVisible = controller.window?.isVisible == true
        if !wasVisible {
            controller.showWindow(nil)
            controller.window?.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.orderFrontRegardless()
    }

    private func hidePermissionWindows() {
        permissionIntroductionWindow?.window?.orderOut(nil)
        permissionRecoveryWindow?.window?.orderOut(nil)
    }

    private func startScreenCapturePermissionProbe() {
        guard permissionCheckTask == nil else { return }
        permissionRecoveryWindow?.setChecking(true)
        permissionCheckGeneration &+= 1
        let generation = permissionCheckGeneration
        permissionCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.permissionClient.probe()
                try Task.checkCancellation()
                guard generation == self.permissionCheckGeneration else { return }
                self.permissionCheckTask = nil
                let recoveryIsVisible = self.permissionRecoveryWindow?.window?.isVisible == true
                let shouldShowConfirmation = recoveryIsVisible
                    || !ScreenCapturePermissionConfirmation.hasBeenShown(in: self.defaults)
                self.awaitsScreenCaptureConfirmation = shouldShowConfirmation
                if shouldShowConfirmation {
                    let controller = self.makePermissionRecoveryWindowIfNeeded()
                    let shortcutTitle = self.selectionHotKey.isEnabled
                        ? self.selectionHotKey.title : nil
                    controller.showPermissionConfirmed(
                        selectionShortcutTitle: shortcutTitle
                    )
                    ScreenCapturePermissionConfirmation.markShown(in: self.defaults)
                    if controller.window?.isVisible != true {
                        self.presentPermissionWindow(controller)
                    }
                } else {
                    self.hidePermissionWindows()
                    self.continueAfterScreenCapturePermission()
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.permissionCheckGeneration else { return }
                self.screenCapturePermissionGranted = false
                let controller = self.makePermissionRecoveryWindowIfNeeded()
                controller.setChecking(true)
                if controller.window?.isVisible != true {
                    self.presentPermissionWindow(controller)
                }
                self.permissionCheckTask = nil
                controller.showPermissionRequired()
            }
        }
    }

    private func confirmScreenCapturePermission() {
        guard awaitsScreenCaptureConfirmation else { return }
        awaitsScreenCaptureConfirmation = false
        hidePermissionWindows()
        continueAfterScreenCapturePermission()
    }

    private func continueAfterScreenCapturePermission() {
        if accessibilityTrusted() {
            installApplicationServices()
            return
        }

        if let accessibilityPermissionWindow {
            presentPermissionWindow(accessibilityPermissionWindow)
            return
        }
        let controller = ScreenCapturePermissionWindowController(kind: .accessibility)
        controller.onOpenSystemSettings = { [weak self] in
            guard let self else { return }
            if self.accessibilityTrusted() {
                self.finishAccessibilityPermission()
                return
            }
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
            if !NSWorkspace.shared.open(url) { NSSound.beep() }
        }
        controller.onRetryPermission = { [weak self] in self?.recheckAccessibilityPermission() }
        controller.onQuit = { [weak self] in self?.quit() }
        accessibilityPermissionWindow = controller
        presentPermissionWindow(controller)
    }

    private func recheckAccessibilityPermission() {
        if accessibilityTrusted() {
            coordinator.setAccessibilityPermissionAvailable(true)
            if accessibilityPermissionWindow != nil { finishAccessibilityPermission() }
        } else if hasInstalledApplicationServices {
            coordinator.setAccessibilityPermissionAvailable(false)
            if selector.isSelecting { selector.cancel() }
            if accessibilityPermissionWindow == nil { continueAfterScreenCapturePermission() }
        }
    }

    private func finishAccessibilityPermission() {
        guard accessibilityTrusted() else { return }
        coordinator.setAccessibilityPermissionAvailable(true)
        let controller = accessibilityPermissionWindow
        accessibilityPermissionWindow = nil
        controller?.window?.orderOut(nil)
        installApplicationServices()
    }

#if DEBUG
    func beginAccessibilityGateForTesting() {
        screenCapturePermissionGranted = true
        continueAfterScreenCapturePermission()
    }
    func recheckAccessibilityForTesting() { recheckAccessibilityPermission() }
    var accessibilityWindowForTesting: NSWindow? { accessibilityPermissionWindow?.window }
    var isSelectingForTesting: Bool { selector.isSelecting }
    func endAccessibilityGateForTesting() {
        accessibilityMonitor?.invalidate()
        accessibilityPermissionWindow?.window?.orderOut(nil)
        accessibilityPermissionWindow = nil
    }
#endif

    private func openScreenCaptureSettings() {
        if !permissionClient.openSystemSettings() { NSSound.beep() }
    }

    private func show(error: Error) {
        if isScreenCapturePermissionError(error) {
            screenCapturePermissionGranted = false
            showPermissionRequiredWindow()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.text("실시간 번역을 시작할 수 없습니다")
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func isScreenCapturePermissionError(_ error: Error) -> Bool {
        if let translatorError = error as? TranslatorError,
           case .screenPermission = translatorError { return true }
        let nsError = error as NSError
        return nsError.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && nsError.code == -3801
    }

}
