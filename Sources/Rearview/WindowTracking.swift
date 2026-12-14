import AppKit
import ApplicationServices
import NotionAXCore

let minimumTrackedSelectionSize = CGSize(width: 32, height: 20)

struct WindowTrackingDisplay: Equatable {
    let displayID: CGDirectDisplayID
    let bounds: CGRect
}

struct WindowTrackingProjection: Equatable {
    let captureRect: CGRect
    let displayID: CGDirectDisplayID
    let wasResized: Bool
}

struct WindowTrackingInsets: Equatable {
    let left: CGFloat
    let top: CGFloat
    let right: CGFloat
    let bottom: CGFloat

    init(captureRect: CGRect, windowFrame: CGRect) {
        left = captureRect.minX - windowFrame.minX
        top = captureRect.minY - windowFrame.minY
        right = windowFrame.maxX - captureRect.maxX
        bottom = windowFrame.maxY - captureRect.maxY
    }
}

func projectTrackedSelection(
    insets: WindowTrackingInsets,
    windowFrame: CGRect,
    displays: [WindowTrackingDisplay],
    preferredDisplayID: CGDirectDisplayID? = nil
) -> WindowTrackingProjection? {
    guard !displays.isEmpty else { return nil }

    let left = windowFrame.minX + insets.left
    let right = windowFrame.maxX - insets.right
    let top = windowFrame.minY + insets.top
    let bottom = windowFrame.maxY - insets.bottom
    let desiredWidth = right - left
    let desiredHeight = bottom - top
    let center = CGPoint(x: (left + right) / 2, y: (top + bottom) / 2)
    let desired = CGRect(x: center.x - max(0, desiredWidth) / 2,
                         y: center.y - max(0, desiredHeight) / 2,
                         width: max(0, desiredWidth), height: max(0, desiredHeight))
    let selectedDisplay = displays.first(where: { $0.bounds.contains(desired) })
        ?? displays.first(where: { $0.bounds.contains(desired.center) })
        ?? displays.first(where: { $0.displayID == preferredDisplayID })
    guard let selectedDisplay else { return nil }

    let availableWidth = selectedDisplay.bounds.width
    let availableHeight = selectedDisplay.bounds.height
    guard availableWidth >= minimumTrackedSelectionSize.width,
          availableHeight >= minimumTrackedSelectionSize.height else {
        return nil
    }

    let width = max(
        minimumTrackedSelectionSize.width,
        min(desired.width, availableWidth)
    )
    let height = max(
        minimumTrackedSelectionSize.height,
        min(desired.height, availableHeight)
    )
    let wasResized = abs(width - desiredWidth) > 0.01
        || abs(height - desiredHeight) > 0.01

    var projected = CGRect(
        x: desired.midX - width / 2,
        y: desired.midY - height / 2,
        width: width,
        height: height
    )
    projected.origin.x = min(
        max(selectedDisplay.bounds.minX, projected.minX),
        selectedDisplay.bounds.maxX - projected.width
    )
    projected.origin.y = min(
        max(selectedDisplay.bounds.minY, projected.minY),
        selectedDisplay.bounds.maxY - projected.height
    )
    return WindowTrackingProjection(
        captureRect: projected,
        displayID: selectedDisplay.displayID,
        wasResized: wasResized
    )
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// A session-owned AX binding. Geometry calls never wait behind text collection.
final class TrackedAXWindow: @unchecked Sendable {
    private let queue = DispatchQueue(label: "rearview.ax-window-geometry", qos: .userInitiated)
    private let processID: pid_t
    private let windowID: CGWindowID
    private var window: AXUIElement?

    init(processID: pid_t, windowID: CGWindowID) {
        self.processID = processID
        self.windowID = windowID
    }

    typealias Measurement = (frame: CGRect?, state: WindowTrackingObservation.GeometryState)

    func logicalFrame(matching bounds: CGRect) async -> Measurement {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.readFrame(matching: bounds))
            }
        }
    }

    private func readFrame(matching bounds: CGRect) -> Measurement {
        guard AXIsProcessTrusted() else { return (nil, .permissionDenied) }
        if let window {
            let rect = validFrame(of: window)
            return (rect, rect == nil ? .cachedFrameUnavailable : .cached)
        }

        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let candidates = get(app, "AXWindows") as? [AXUIElement] else { return (nil, .windowsUnavailable) }
        let matches = candidates.compactMap { candidate -> (AXUIElement, CGRect)? in
            AXUIElementSetMessagingTimeout(candidate, 0.1)
            guard let frame = validFrame(of: candidate), AXWindowMatch.near(frame, bounds) else { return nil }
            return (candidate, frame)
        }
        guard !matches.isEmpty else { return (nil, .noMatchingFrame) }
        let visible = AXWindowMatch.visibleWindows(processID: processID, matching: bounds)
        guard let target = visible.first(where: { $0.id == windowID }) else { return (nil, .targetNotVisible) }

        let match: (AXUIElement, CGRect)
        if matches.count == 1, visible.count == 1 {
            match = matches[0]
        } else {
            let titles = matches.map { get($0.0, "AXTitle") as? String }
            guard let index = AXWindowMatch.uniqueTitleIndex(
                target: target.title,
                otherVisibleTitles: visible.filter { $0.id != windowID }.map(\.title),
                accessibilityTitles: titles
            ) else { return (nil, .ambiguousTitle) }
            match = matches[index]
        }
        guard AXWindowMatch.near(target.frame, match.1) else { return (nil, .boundsMismatch) }
        window = match.0
        return (match.1, .matched)
    }

    private func validFrame(of element: AXUIElement) -> CGRect? {
        guard let rect = frame(element), !rect.isEmpty,
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        return rect
    }
}

struct WindowTrackingObservation: Equatable {
    enum ProcessState: String { case notChecked, running, lookupFailed, terminated }
    enum PIDState: String { case notChecked, exists, missing, permissionDenied, unknown }
    enum WindowState: String { case notChecked, noAnchor, queryFailed, missing, invalidBounds, offscreen, stabilizing, visible }
    enum GeometryState: String {
        case notChecked, matched, cached, permissionDenied, cachedFrameUnavailable
        case windowsUnavailable, noMatchingFrame, targetNotVisible, ambiguousTitle, boundsMismatch
    }

    var process: ProcessState = .notChecked
    var pid: PIDState = .notChecked
    var window: WindowState = .notChecked
    var geometry: GeometryState = .notChecked
}

enum TrackedWindowLookup {
    case visible(CGRect)
    case unavailable(WindowTrackingObservation.WindowState)
    case queryFailed

    var state: WindowTrackingObservation.WindowState {
        switch self {
        case .visible: .visible
        case .unavailable(let reason): reason
        case .queryFailed: .queryFailed
        }
    }
}

@MainActor
struct WindowTrackingProbe {
    var process: (pid_t) -> WindowTrackingObservation.ProcessState = { pid in
        guard let app = NSRunningApplication(processIdentifier: pid) else { return .lookupFailed }
        return app.isTerminated ? .terminated : .running
    }

    var window: (pid_t, CGWindowID) -> TrackedWindowLookup = { processID, windowID in
        guard let windowInfo = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return .queryFailed }
        guard let currentEntry = windowInfo.first(where: {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == Int32(processID)
        }) else { return .unavailable(.missing) }
        guard let bounds = currentEntry[kCGWindowBounds as String] as? [String: Any],
              let currentFrame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
            return .unavailable(.invalidBounds)
        }
        let isOnscreen = (currentEntry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
        return isOnscreen ? .visible(currentFrame) : .unavailable(.offscreen)
    }

    // Only for diagnostics after AppKit reports a lost process, or when exporting
    // a stalled session. Signal 0 checks PID existence without sending a signal.
    func corroborate(_ app: CaptureApplication, process: WindowTrackingObservation.ProcessState) -> WindowTrackingObservation {
        let pid = app.processID
        let status: WindowTrackingObservation.PIDState
        if pid <= 0 { status = .unknown }
        else if Darwin.kill(pid, 0) == 0 { status = .exists }
        else {
            status = switch errno {
            case ESRCH: .missing
            case EPERM: .permissionDenied
            default: .unknown
            }
        }
        return .init(process: process, pid: status,
                     window: app.anchorWindowID.map { window(pid, $0).state } ?? .noAnchor)
    }
}
