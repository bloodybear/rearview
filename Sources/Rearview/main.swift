import AppKit
#if !LST_EXCLUDE_DEBUG_FEATURES
if let index=CommandLine.arguments.firstIndex(of:"--render-refresh-trace"), CommandLine.arguments.count > index+1 {
    do { try RefreshTrace.regenerate(URL(fileURLWithPath:CommandLine.arguments[index+1])); exit(0) }
    catch { fputs("Refresh trace report: \(error)\n",stderr); exit(1) }
}
#endif

import ScreenCaptureKit
import ServiceManagement

// Runs before the single-instance check and app services. The uninstaller
// invokes this only for bundles advertising RearviewUninstallProtocol = 1.
if CommandLine.arguments.contains("--unregister-login-item") {
    guard CommandLine.arguments.dropFirst().elementsEqual(["--unregister-login-item"]) else {
        fputs("usage: Rearview --unregister-login-item\n", stderr)
        exit(2)
    }
    let service = SMAppService.mainApp
    do {
        if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
        guard service.status != .enabled && service.status != .requiresApproval else {
            fputs("Login item remains registered.\n", stderr)
            exit(EXIT_FAILURE)
        }
        print("Login item unregistered or absent.")
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Unable to unregister login item: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

// Keep the application entry point synchronous: AppKit owns the main run
// loop, and asynchronous developer commands run as jobs on that loop.
@MainActor func runAsyncCommand(_ command: @escaping @MainActor () async -> Int32) -> Never {
    DiagnosticBundleWriter.cleanupOrphans()
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let status = await command()
#if !LST_EXCLUDE_DEBUG_FEATURES
        RefreshTrace.shared.stop(reason:"command_ended")
        await RefreshTrace.shared.waitUntilFinished()
        if let i = CommandLine.arguments.firstIndex(of:"--command-status-file"), i+1 < CommandLine.arguments.count {
            do { try String(status).write(toFile:CommandLine.arguments[i+1],atomically:true,encoding:.utf8) }
            catch { fputs("Command status receipt failed: \(error)\n",stderr); exit(EXIT_FAILURE) }
        }
#endif
        exit(status)
    }
    app.run()
    exit(EXIT_FAILURE)
}

if CommandLine.arguments.contains("--verify-yomi") || CommandLine.arguments.contains("--verify-vision") {
    runAsyncCommand { await YomiIntegrationRunner.run() }
}

if CommandLine.arguments.contains("--self-test") {
    runAsyncCommand { await SelfTest.run(); return EXIT_SUCCESS }
}

#if !LST_EXCLUDE_DEBUG_FEATURES
#if DEBUG
if CommandLine.arguments.contains("--calibrate-ocr-fonts") {
    runAsyncCommand { await OCRFontCalibrationRunner.run() }
}
#endif
if CommandLine.arguments.contains("--verify-ax-partial") {
    runAsyncCommand { await AXPartialVerificationRunner.run() }
}
if CommandLine.arguments.contains("--verify-ocr-settings") {
    runAsyncCommand { OCRScheduleSettingsRunner.run() }
}
if CommandLine.arguments.contains("--verify-comparison-live") {
    runAsyncCommand { await OCRComparisonLiveRunner.run() }
}
if CommandLine.arguments.contains("--sweep-image-comparison") {
    runAsyncCommand { await OCRComparisonSweepRunner.run() }
}
if CommandLine.arguments.contains("--benchmark-comparison-ocr") {
    runAsyncCommand { await OCRComparisonSweepRunner.benchmarkOCR() }
}
if CommandLine.arguments.contains("--capture-comparison-corpus") {
    runAsyncCommand { await OCRComparisonCaptureRunner.run() }
}
if CommandLine.arguments.contains("--verify-scroll-live") {
    runAsyncCommand { await OCRScrollLiveRunner.run() }
}
if CommandLine.arguments.contains("--verify-scroll-ocr") {
    runAsyncCommand { await OCRScrollVerificationRunner.run() }
}
if CommandLine.arguments.contains("--verify-partial-planner") {
    exit(OCRPartialVerificationRunner.runPlanner())
}
if CommandLine.arguments.contains("--verify-partial-live") {
    runAsyncCommand { await OCRPartialLiveRunner.run() }
}
if CommandLine.arguments.contains("--verify-partial-ocr") {
    runAsyncCommand { await OCRPartialVerificationRunner.run() }
}
if CommandLine.arguments.contains("--diagnostic-export-ui") {
    runAsyncCommand {
        let coordinator=SessionCoordinator(broker:TranslationBroker(),createsOutputWindow:false)
        DiagnosticExportController.shared.present(coordinator.diagnosticSnapshot())
        while DiagnosticExportController.shared.isExporting { try? await Task.sleep(for:.milliseconds(50)) }
        return 0
    }
}
if CommandLine.arguments.contains("--diagnostic-ocr-smoke") {
    runAsyncCommand { await DiagnosticSmokeRunner.runOCR() }
}
if CommandLine.arguments.contains("--review-diagnostics") {
    runAsyncCommand { await DiagnosticReviewRunner.run() }
}
if CommandLine.arguments.contains("--review-ax-report") {
    runAsyncCommand { await AXReportCollectionRunner.reviewSaved() }
}
if CommandLine.arguments.contains("--verify-ax-scroll-boundaries") {
    runAsyncCommand { await AXScrollBoundaryVerificationRunner.run() }
}
if CommandLine.arguments.contains("--collect-ax-report") {
    runAsyncCommand { await AXReportCollectionRunner.run() }
}
if CommandLine.arguments.contains("--translate-ax-report") {
    runAsyncCommand { await AXReportTranslationRunner.run() }
}
if CommandLine.arguments.contains("--english-translation-smoke") {
    runAsyncCommand { await TranslationProviderSmokeRunner.runEnglish() }
}
if CommandLine.arguments.contains("--translation-provider-smoke") {
    runAsyncCommand { await TranslationProviderSmokeRunner.run() }
}
#endif

if CommandLine.arguments.contains("--check-screen-permission") {
    if CGPreflightScreenCaptureAccess() {
        print("Screen capture permission: granted")
        exit(EXIT_SUCCESS)
    }
    runAsyncCommand {
    do {
        _ = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true
        )
        print("Screen capture permission: granted (ScreenCaptureKit probe)")
        return EXIT_SUCCESS
    } catch {
        fputs(
            "Screen capture permission: denied. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 Rearview를 허용한 뒤 앱을 다시 실행하세요.\n",
            stderr
        )
        return 2
    }
    }
}

if CommandLine.arguments.contains("--layout-benchmark") {
    let lineCount = CommandLine.arguments.first(where: { $0.hasPrefix("--layout-lines=") })
        .flatMap { Int($0.dropFirst("--layout-lines=".count)) } ?? 200
    let iterations = CommandLine.arguments.first(where: { $0.hasPrefix("--layout-iterations=") })
        .flatMap { Int($0.dropFirst("--layout-iterations=".count)) }
        ?? NativeMirrorCompositeBenchmark.defaultIterations
    do {
        _ = NSApplication.shared
        let result = try NativeMirrorCompositeBenchmark.run(lineCount: lineCount, iterations: iterations)
        print("Native composite benchmark passed: lines=\(lineCount), iterations=\(iterations)")
        print(String(
            format: "mirrorComposite p50=%.3fms p95=%.3fms; opacityComposite p50=%.3fms p95=%.3fms",
            result.compositeP50Milliseconds, result.compositeP95Milliseconds,
            result.opacityP50Milliseconds, result.opacityP95Milliseconds
        ))
        print("Report: \(result.reportURL.path)")
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Layout benchmark failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

// Keep the menu-bar app single-instance even when its executable is launched
// directly from inside the app bundle instead of through Finder or `open`.
let bundleIdentifier = Bundle.main.bundleIdentifier ?? "io.github.bloodybear.rearview"
let currentProcessID = NSRunningApplication.current.processIdentifier
let anotherInstanceIsRunning = NSRunningApplication
    .runningApplications(withBundleIdentifier: bundleIdentifier)
    .contains { $0.processIdentifier != currentProcessID }
if anotherInstanceIsRunning {
    fputs("Rearview is already running.\n", stderr)
    exit(EXIT_SUCCESS)
}

let application = NSApplication.shared
AppSettings.migrate()
let delegate = AppDelegate()
application.delegate = delegate
#if !LST_EXCLUDE_DEBUG_FEATURES
if CommandLine.arguments.contains(where: { $0.hasPrefix("--debug-select-region=") }) {
    // Make the mirror window discoverable to desktop automation for this debug launch.
    application.setActivationPolicy(.regular)
} else {
    application.setActivationPolicy(.accessory)
}
#else
application.setActivationPolicy(.accessory)
#endif
application.run()
