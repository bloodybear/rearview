import Foundation

/// Frame generations are independent of ScreenCaptureKit's dirty rectangle metadata.
/// A late callback from a stopped/reconfigured stream cannot publish a current stamp.
final class CaptureFrameStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: ObjectIdentifier?
    private var generation = UUID()
    private var latest: (UInt64, UUID)?

    func activate(_ value: AnyObject) { lock.withLock { stream = ObjectIdentifier(value); generation = UUID(); latest = nil } }
    func invalidate() { lock.withLock { generation = UUID(); latest = nil } }
    func deactivate() { lock.withLock { stream = nil; generation = UUID(); latest = nil } }
    func begin(_ value: AnyObject) -> UUID? { lock.withLock { stream == ObjectIdentifier(value) ? generation : nil } }
    func publish(_ value: AnyObject, generation token: UUID, frameID: UInt64) -> Bool {
        lock.withLock {
            guard stream == ObjectIdentifier(value), generation == token else { return false }
            latest = (frameID, token)
            return true
        }
    }
    func token(for frameID: UInt64) -> UUID? { lock.withLock { latest?.0 == frameID ? latest?.1 : nil } }
}
