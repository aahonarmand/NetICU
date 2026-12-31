import Foundation

/// Decides when a monitor's alert fires and when it is over. Pure logic (no clock, no
/// notifications), so it can be unit-tested.
///
/// Fires in two cases:
/// - sustained: every probe was slow or unanswered for the rule's duration;
/// - unstable: a large share of the last minute's probes got no reply, even if some
///   succeeded in between (a connection that keeps dropping and coming back).
struct AlertEvaluator {

    enum Event: Equatable { case sustained, unstable, recovered }

    static let windowSeconds: Double = 60
    static let unstableShare: Double = 0.3
    /// Unanswered probes needed before "unstable", so one lost ping never alerts.
    static let minimumFailures = 3
    static let minimumRounds = 6
    /// Quiet time required before reporting recovery (or the rule's duration, if longer).
    static let recoverySeconds: Double = 15
    /// A pause longer than this (sleep, stopped monitoring) breaks continuity.
    static let maximumGapSeconds: Double = 30

    private struct Entry { let date: Date; let failed: Bool; let rounds: Int }

    private var entries: [Entry] = []
    private var breachStart: Date? = nil
    private var lastBreach: Date? = nil
    private var lastDate: Date? = nil
    private(set) var isActive = false

    init() {}

    mutating func observe(_ sample: PingSample, rule: AlertRule) -> Event? {
        let now = sample.date
        if let last = lastDate, now.timeIntervalSince(last) > Self.maximumGapSeconds {
            entries = []
            breachStart = nil
            if lastBreach != nil { lastBreach = now }   // recovery needs fresh evidence
        }
        lastDate = now

        entries.append(Entry(date: now, failed: !sample.success, rounds: sample.rounds))
        entries.removeAll { now.timeIntervalSince($0.date) > Self.windowSeconds }

        var breach = true   // no reply counts as a breach
        if let rtt = sample.rttMs { breach = rtt > rule.pingThresholdMs }
        if breach {
            if breachStart == nil { breachStart = now }
            lastBreach = now
        } else {
            breachStart = nil
        }

        let sustained = breachStart.map { now.timeIntervalSince($0) >= rule.durationSeconds } ?? false
        let unstable = isUnstable

        if !isActive {
            if sustained { isActive = true; return .sustained }
            if unstable { isActive = true; return .unstable }
            return nil
        }
        let quiet = lastBreach.map { now.timeIntervalSince($0) } ?? .infinity
        if !breach, !unstable, quiet >= max(Self.recoverySeconds, rule.durationSeconds) {
            isActive = false
            return .recovered
        }
        return nil
    }

    private var isUnstable: Bool {
        let failures = entries.filter { $0.failed }
        let total = entries.reduce(0) { $0 + $1.rounds }
        let failed = failures.reduce(0) { $0 + $1.rounds }
        return failures.count >= Self.minimumFailures
            && total >= Self.minimumRounds
            && Double(failed) / Double(total) >= Self.unstableShare
    }
}
