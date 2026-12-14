import Foundation

/// Timing state is updated only when recognition actually starts.
struct OCRRefreshSchedule: Sendable {
    enum Kind: Sendable { case full, partial }
    private(set) var lastFull: ContinuousClock.Instant?
    private(set) var lastAny: ContinuousClock.Instant?

    /// Before damage is known, wait only when neither recognition path can start.
    func comparisonWaitKind(fullMilliseconds: Int, partialMilliseconds: Int,
                            now: ContinuousClock.Instant) -> Kind? {
        let full = remaining(for: .full, fullMilliseconds: fullMilliseconds,
                             partialMilliseconds: partialMilliseconds, now: now)
        let partial = remaining(for: .partial, fullMilliseconds: fullMilliseconds,
                                partialMilliseconds: partialMilliseconds, now: now)
        guard full > .zero, partial > .zero else { return nil }
        return full <= partial ? .full : .partial
    }

    func remaining(for kind: Kind, fullMilliseconds: Int, partialMilliseconds: Int,
                   now: ContinuousClock.Instant) -> Duration {
        let reference: ContinuousClock.Instant?
        let interval: Int
        switch kind {
        case .full:
            reference = lastFull
            interval = max(100, min(2000, fullMilliseconds))
        case .partial:
            reference = lastAny
            interval = max(0, min(2000, partialMilliseconds))
        }
        guard let reference else { return .zero }
        return max(.zero, .milliseconds(Int64(interval)) - reference.duration(to: now))
    }

    mutating func started(_ kind: Kind, at now: ContinuousClock.Instant) {
        lastAny = now
        if case .full = kind { lastFull = now }
    }
}
