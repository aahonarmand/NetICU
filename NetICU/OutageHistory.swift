import Foundation
import Combine

// MARK: - Models

/// One period without replies: from a monitor, or of the connection as a whole.
struct Outage: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var targetID: UUID?     // nil for a connection outage
    var name: String        // monitor name, or what was down
    var host: String        // empty for a connection outage
    var start: Date
    var end: Date           // while ongoing: the last moment it was seen down
    var isOngoing: Bool

    var isConnection: Bool { targetID == nil }
    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// Seconds of this outage that fall inside a period.
    func overlap(from: Date, to: Date) -> TimeInterval {
        max(0, min(end, to).timeIntervalSince(max(start, from)))
    }
}

/// Totals of one monitor on one day.
struct DailyRecord: Codable, Equatable {
    var day: Date           // start of the day, local time
    var targetID: UUID
    var name: String
    var rounds: Int = 0
    var failedRounds: Int = 0
    var replies: Int = 0
    var totalRttMs: Double = 0
}

/// One line of the daily report.
struct DailyReportRow: Identifiable, Equatable {
    var day: Date
    var targetID: UUID
    var name: String
    var availability: Double    // percent of probes answered
    var averageMs: Double?
    var outages: Int
    var downtime: TimeInterval
    var longest: TimeInterval
    var id: String { "\(targetID.uuidString)-\(day.timeIntervalSince1970)" }
}

// MARK: - Store

/// Records outages and daily totals, and keeps them on disk for `retentionDays`.
@MainActor
final class OutageStore: ObservableObject {

    static let retentionDays = 90
    /// Failed probes in a row that make an outage (a single lost ping does not).
    static let failuresToOpen = 2
    /// A pause longer than this means nobody was measuring (sleep, stopped).
    static let maximumGapSeconds: Double = 30
    private static let saveIntervalSeconds: Double = 60

    @Published private(set) var outages: [Outage] = []      // oldest first
    @Published private(set) var days: [DailyRecord] = []

    private struct Streak { var failures = 0; var start: Date? = nil; var lastDate: Date? = nil }
    private struct Payload: Codable { var outages: [Outage]; var days: [DailyRecord] }

    private var streaks: [UUID: Streak] = [:]
    private var openIDs: [UUID: UUID] = [:]     // target id -> outage id
    private var openConnection: (kind: NetworkVerdict.Kind, id: UUID, seen: Date)?
    private let fileURL: URL?
    private var lastSave = Date.distantPast
    private let calendar: Calendar

    init(fileURL: URL? = OutageStore.defaultURL, calendar: Calendar = .current) {
        self.fileURL = fileURL
        self.calendar = calendar
        load()
    }

    // MARK: Recording

    /// Records one finished probe. `startedAt` is when the probe was sent.
    func record(target: PingTarget, sample: PingSample, startedAt: Date) {
        var streak = streaks[target.id] ?? Streak()
        if let last = streak.lastDate, startedAt.timeIntervalSince(last) > Self.maximumGapSeconds {
            close(target.id, at: nil)
            streak = Streak()
        }
        streak.lastDate = sample.date

        addToDay(target: target, sample: sample)

        if sample.success {
            close(target.id, at: sample.date)
            streak.failures = 0
            streak.start = nil
        } else {
            if streak.failures == 0 { streak.start = startedAt }
            streak.failures += 1
            if let openID = openIDs[target.id] {
                update(openID) { $0.end = sample.date }
            } else if streak.failures >= Self.failuresToOpen {
                let outage = Outage(targetID: target.id, name: target.name, host: target.displayHost,
                                    start: streak.start ?? startedAt, end: sample.date, isOngoing: true)
                outages.append(outage)
                openIDs[target.id] = outage.id
                save()
            }
        }
        streaks[target.id] = streak
        saveIfDue()
    }

    /// Follows the overall verdict: opens, extends or closes the connection outage.
    func record(verdict: NetworkVerdict, at now: Date = Date()) {
        if let open = openConnection {
            let gap = now.timeIntervalSince(open.seen) > Self.maximumGapSeconds
            if verdict.kind == open.kind, !gap {
                openConnection?.seen = now
                update(open.id) { $0.end = now }
                saveIfDue()
                return
            }
            update(open.id) { if !gap { $0.end = now }; $0.isOngoing = false }
            openConnection = nil
            save()
        }
        guard verdict.isOutage else { return }
        // The verdict needs a few seconds of evidence; the monitors know when replies stopped.
        let monitorStart = openIDs.values
            .compactMap { id in outages.last { $0.id == id }?.start }
            .filter { now.timeIntervalSince($0) <= Self.maximumGapSeconds }
            .max()
        let start = verdict.kind == .macOffline ? now : (monitorStart ?? now)
        let outage = Outage(targetID: nil, name: verdict.title, host: "", start: start, end: now, isOngoing: true)
        outages.append(outage)
        openConnection = (verdict.kind, outage.id, now)
        save()
    }

    /// Ends a monitor's open outage at the last moment it was seen down.
    func endTracking(_ id: UUID) {
        close(id, at: nil)
        streaks[id] = nil
    }

    /// Monitoring paused (stop, sleep, quit): nothing after this moment is known.
    func pause() {
        for id in Array(openIDs.keys) { close(id, at: nil) }
        streaks = [:]
        if let open = openConnection {
            update(open.id) { $0.isOngoing = false }
            openConnection = nil
        }
        save()
    }

    func clearAll() {
        outages = []
        days = []
        streaks = [:]
        openIDs = [:]
        openConnection = nil
        save()
    }

    private func close(_ targetID: UUID, at end: Date?) {
        guard let openID = openIDs.removeValue(forKey: targetID) else { return }
        update(openID) {
            if let end { $0.end = end }
            $0.isOngoing = false
        }
        save()
    }

    private func update(_ id: UUID, _ change: (inout Outage) -> Void) {
        guard let index = outages.lastIndex(where: { $0.id == id }) else { return }
        var outage = outages[index]
        change(&outage)
        outages[index] = outage
    }

    private func addToDay(target: PingTarget, sample: PingSample) {
        let day = calendar.startOfDay(for: sample.date)
        let index: Int
        if let found = days.lastIndex(where: { $0.day == day && $0.targetID == target.id }) {
            index = found
        } else {
            days.append(DailyRecord(day: day, targetID: target.id, name: target.name))
            index = days.count - 1
        }
        var record = days[index]
        record.name = target.name
        record.rounds += sample.rounds
        if let rtt = sample.rttMs {
            record.replies += 1
            record.totalRttMs += rtt
        } else {
            record.failedRounds += sample.rounds
        }
        days[index] = record
    }

    // MARK: Reports

    /// Start of a period that covers `count` days including today.
    func periodStart(days count: Int, now: Date = Date()) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(count - 1), to: today) ?? today
    }

    /// Outages that touch the period, newest first.
    func recentOutages(since start: Date) -> [Outage] {
        outages.filter { $0.end >= start }.sorted { $0.start > $1.start }
    }

    /// One row per day and monitor, newest day first.
    func dailyReport(since start: Date) -> [DailyReportRow] {
        days.filter { $0.day >= start && $0.rounds > 0 }
            .map { record in
                let next = calendar.date(byAdding: .day, value: 1, to: record.day)
                    ?? record.day.addingTimeInterval(86_400)
                let parts = outages
                    .filter { $0.targetID == record.targetID }
                    .map { $0.overlap(from: record.day, to: next) }
                    .filter { $0 > 0 }
                return DailyReportRow(
                    day: record.day, targetID: record.targetID, name: record.name,
                    availability: Double(record.rounds - record.failedRounds) / Double(record.rounds) * 100,
                    averageMs: record.replies > 0 ? record.totalRttMs / Double(record.replies) : nil,
                    outages: parts.count, downtime: parts.reduce(0, +), longest: parts.max() ?? 0)
            }
            .sorted { $0.day != $1.day ? $0.day > $1.day : $0.name < $1.name }
    }

    // MARK: Disk

    nonisolated static var defaultURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("NetICU", isDirectory: true).appendingPathComponent("outages.json")
    }

    private func saveIfDue() {
        if Date().timeIntervalSince(lastSave) >= Self.saveIntervalSeconds { save() }
    }

    func save() {
        lastSave = Date()
        prune()
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(Payload(outages: outages, days: days)).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("NetICU: could not save the outage history: \(error.localizedDescription)")
        }
    }

    private func prune() {
        let limit = periodStart(days: Self.retentionDays)
        if outages.contains(where: { $0.end < limit && !$0.isOngoing }) {
            outages.removeAll { $0.end < limit && !$0.isOngoing }
        }
        if days.contains(where: { $0.day < limit }) { days.removeAll { $0.day < limit } }
    }

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            // Keep an unreadable file instead of overwriting it.
            let backup = fileURL.deletingLastPathComponent()
                .appendingPathComponent("outages-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            return
        }
        days = payload.days
        // The app quit during an outage: it ends at the last moment it was seen down.
        outages = payload.outages.map { var o = $0; o.isOngoing = false; return o }
    }
}

// MARK: - CSV

enum OutageCSV {

    static func outages(_ list: [Outage]) -> String {
        var rows = [["start", "end", "duration_seconds", "type", "name", "host", "ongoing"]]
        for o in list.sorted(by: { $0.start < $1.start }) {
            rows.append([time(o.start), time(o.end), String(Int(o.duration.rounded())),
                         o.isConnection ? "connection" : "monitor", o.name, o.host, o.isOngoing ? "yes" : "no"])
        }
        return text(rows)
    }

    static func daily(_ list: [DailyReportRow]) -> String {
        var rows = [["day", "monitor", "availability_percent", "average_ms", "outages",
                     "downtime_seconds", "longest_outage_seconds"]]
        for r in list.reversed() {
            rows.append([format(r.day, "yyyy-MM-dd"), r.name, decimal(r.availability, 2),
                         r.averageMs.map { decimal($0, 0) } ?? "", String(r.outages),
                         String(Int(r.downtime.rounded())), String(Int(r.longest.rounded()))])
        }
        return text(rows)
    }

    /// Quotes a field when it holds a separator, a quote or a line break.
    static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func text(_ rows: [[String]]) -> String {
        // The byte-order mark lets Excel read Persian names correctly.
        "\u{FEFF}" + rows.map { row in row.map { escape($0) }.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    private static func time(_ d: Date) -> String { format(d, "yyyy-MM-dd HH:mm:ss") }

    private static func decimal(_ v: Double, _ places: Int) -> String {
        String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), v)
    }

    private static func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = pattern
        return f.string(from: date)
    }
}
