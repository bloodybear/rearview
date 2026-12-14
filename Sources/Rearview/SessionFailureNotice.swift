import AppKit
import NotionAXCore

struct SessionFailure: Equatable {
    enum Stage: String { case capture, ax, ocr, translation }
    enum Permission: String { case accessibility, screenCapture }
    let stage: Stage
    let permission: Permission?
    let message: String
    var settingsURL: URL? {
        guard let permission else { return nil }
        let pane = permission == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    var key: String { "\(stage.rawValue):\(permission?.rawValue ?? message)" }

    static func make(_ error: Error?, stage: Stage) -> Self {
        if let ax = error as? AXExtractionError, ax == .permissionDenied {
            return Self(stage: stage, permission: .accessibility, message: L10n.text("손쉬운 사용 권한이 없어 AX 수집을 시작할 수 없습니다."))
        }
        let ns = error as NSError?
        let screenDenied = (error as? TranslatorError).map { if case .screenPermission = $0 { return true }; return false } ?? false
        if screenDenied || (ns?.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && ns?.code == -3801) {
            return Self(stage: stage, permission: .screenCapture, message: L10n.text("화면 기록 권한이 없어 화면을 캡처할 수 없습니다."))
        }
        let message: String
        if error is AXSnapshotIdentityFailure {
            return Self(stage:stage,permission:nil,message:L10n.text("번역에 실패했습니다."))
        }
        switch stage {
        case .capture: message = L10n.text("화면 캡처에 실패했습니다.")
        case .ocr: message = L10n.text("화면의 글자 인식에 실패했습니다.")
        case .translation:
            if case .englishLanguageModelUnavailable = error as? TranslatorError {
                message = TranslatorError.englishLanguageModelUnavailable.localizedDescription
            } else { message = L10n.text("번역에 실패했습니다.") }
        case .ax:
            switch error as? AXExtractionError {
            case .targetTerminated: message = L10n.text("대상 앱 또는 창이 종료되어 AX 수집에 실패했습니다.")
            case .windowMappingFailed, .windowChanged: message = L10n.text("대상 창을 확인할 수 없어 AX 수집에 실패했습니다.")
            default: message = L10n.text("앱의 텍스트를 가져오는 AX 수집에 실패했습니다.")
            }
        }
        return Self(stage: stage, permission: nil, message: message)
    }
}

/// Deduplication is tied to a stage/target, not a frame or content revision.
struct SessionFailureDeduplicator {
    private var failures: [SessionFailure.Stage: String] = [:]
    mutating func shouldPresent(_ failure: SessionFailure, userInitiated: Bool) -> Bool {
        let previous = failures.updateValue(failure.key, forKey: failure.stage)
        return userInitiated || previous != failure.key
    }
    mutating func succeeded(_ stage: SessionFailure.Stage) { failures[stage] = nil }
    mutating func reset() { failures.removeAll() }
}
