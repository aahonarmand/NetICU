import Foundation
import SwiftUI
import AppKit
import Combine
import UserNotifications

/// Display order of monitors.
enum SortOrder: String, CaseIterable {
    case manual, name, ping, quality
}

/// Manages the whole app's state: targets, sample history, the monitoring loop and persistence.
@MainActor
final class MonitorViewModel: ObservableObject {

    @Published var targets: [PingTarget] = []
    /// Sample history per target id.
    @Published private(set) var histories: [UUID: [PingSample]] = [:]
    @Published private(set) var stats: [UUID: TargetStatistics] = [:]
    /// Latest timing breakdown per target (DNS/TCP/TLS/TTFB).
    @Published private(set) var breakdowns: [UUID: PingBreakdown] = [:]
    @Published var isMonitoring: Bool = false
    /// Where the problem is right now (router, domestic, international, proxy or one server).
    @Published private(set) var verdict: NetworkVerdict = .collecting

    let outages: OutageStore
    private let router = RouterMonitor()

    /// Interval between measurement rounds (seconds). Persisted on change.
    @Published var intervalSeconds: Double {
        didSet { UserDefaults.standard.set(intervalSeconds, forKey: DefaultsKey.intervalSeconds) }
    }
    /// Display sort order. Persisted on change.
    @Published var sortOrder: SortOrder {
        didSet { UserDefaults.standard.set(sortOrder.rawValue, forKey: DefaultsKey.sortOrder) }
    }

    /// Maximum number of samples kept per target.
    /// Always covers at least the statistics window (2 minutes), even at short intervals (e.g. 0.5 s).
    private var maxSamples: Int {
        max(120, Int(StatisticsCalculator.statsWindowSeconds / max(0.5, intervalSeconds)) + 10)
    }

    private let engine = PingEngine()
    private var monitorTask: Task<Void, Never>?

    // MARK: Probe state

    private struct Probe {
        let token: UUID
        let startedAt: DispatchTime
        let startDate: Date
        let task: Task<Void, Never>
        var rounds = 1      // rounds that passed while waiting for this probe
    }
    private struct Finished {
        let id: UUID
        let startDate: Date
        let sample: PingSample
        let breakdown: PingBreakdown?
    }
    /// The probe in flight per target id (at most one each).
    private var probes: [UUID: Probe] = [:]
    /// Finished probes waiting for the next publish.
    private var pendingResults: [Finished] = []
    private var flushTask: Task<Void, Never>?

    /// A probe unanswered for this long shows as "no reply" (checked at every round).
    /// Shorter than `ProbeTimeout`, which stays long enough to measure slow links.
    private static let overdueSeconds: Double = 2
    /// How long a result waits for others before publishing.
    private static let publishDelayNanos: UInt64 = 100_000_000

    /// Extra connections opened only to refresh a stale diagnosis.
    private var diagnosisDates: [UUID: Date] = [:]
    private static let diagnosisIntervalSeconds: Double = 30

    // MARK: Sleep

    /// No probes before this time: right after waking, the network is not back yet.
    private var resumeAt = Date.distantPast
    private var isAsleep = false
    private static let wakeDelaySeconds: Double = 10
    private var systemObservers: [NSObjectProtocol] = []

    // MARK: User IP

    @Published private(set) var publicIP: String? = nil
    @Published private(set) var localIP: String? = nil
    private var ipTask: Task<Void, Never>?

    /// Cadence of the (opt-in) automatic public-IP refresh.
    static let ipAutoRefreshSeconds: UInt64 = 300   // 5 minutes

    /// PRIVACY: the public IP is looked up via third-party services (see `publicIPEndpoints`).
    /// Automatic polling is OFF by default — when disabled, those services are contacted
    /// only when the user presses the refresh button. Persisted on change.
    @Published var autoRefreshIP: Bool {
        didSet {
            UserDefaults.standard.set(autoRefreshIP, forKey: DefaultsKey.autoRefreshIP)
            if autoRefreshIP, isMonitoring { startIPAutoRefresh() } else { stopIPAutoRefresh() }
        }
    }

    // MARK: Alert state

    // Per-target alert state (prevents duplicate notifications).
    private var alertStates: [UUID: AlertEvaluator] = [:]

    init() {
        outages = OutageStore()
        let saved = UserDefaults.standard.double(forKey: DefaultsKey.intervalSeconds)
        intervalSeconds = saved > 0 ? saved : 2.0
        sortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.sortOrder) ?? "") ?? .manual
        autoRefreshIP = UserDefaults.standard.bool(forKey: DefaultsKey.autoRefreshIP)
        loadTargets()
        if targets.isEmpty {
            targets = MonitorViewModel.defaultTargets
            saveTargets()
        }
        observeSystem()
    }

    private func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        systemObservers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.systemWillSleep() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.systemDidWake() }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                // Runs on the main queue; a Task would be too late, the app is quitting.
                MainActor.assumeIsolated { self?.outages.pause() }
            }
        ]
    }

    private func systemWillSleep() {
        isAsleep = true
        cancelProbes()
        outages.pause()
    }

    private func systemDidWake() {
        isAsleep = false
        resumeAt = Date().addingTimeInterval(Self.wakeDelaySeconds)
    }

    private func cancelProbes() {
        probes.values.forEach { $0.task.cancel() }
        probes = [:]
        flushTask?.cancel()
        flushTask = nil
        pendingResults = []
    }

    // MARK: - Monitoring lifecycle

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        router.start()
        monitorTask = Task { [weak self] in
            await self?.runLoop()
        }
        // Local IP costs nothing and contacts no one; public IP only if the user opted in.
        localIP = MonitorViewModel.currentLocalIP()
        if autoRefreshIP { startIPAutoRefresh() }
        requestNotificationPermissionIfNeeded()
    }

    func stop() {
        isMonitoring = false
        monitorTask?.cancel()
        monitorTask = nil
        cancelProbes()
        router.stop()
        outages.pause()
        verdict = .collecting
        stopIPAutoRefresh()
    }

    // MARK: - Notifications

    private var didRequestNotifPermission = false
    func requestNotificationPermissionIfNeeded() {
        guard !didRequestNotifPermission else { return }
        didRequestNotifPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// Feeds one finished probe to the monitor's alert rule.
    private func evaluateAlert(target: PingTarget, sample: PingSample) {
        guard target.isEnabled, let rule = target.alert else { alertStates[target.id] = nil; return }
        var state = alertStates[target.id] ?? AlertEvaluator()
        let event = state.observe(sample, rule: rule)
        alertStates[target.id] = state
        guard let event else { return }

        let now = sample.rttMs.map { "\(Int($0)) ms" } ?? "no response"
        let body: String
        switch event {
        case .sustained:
            body = "Ping above \(Int(rule.pingThresholdMs)) ms for \(Int(rule.durationSeconds))s (now: \(now))"
        case .unstable:
            body = "Connection keeps dropping: many pings got no reply in the last minute (now: \(now))"
        case .recovered:
            body = "Back to normal (now: \(now))"
        }
        sendNotification(title: "NetICU — \(target.name)", body: body)
    }

    // MARK: - User IP

    private func startIPAutoRefresh() {
        guard ipTask == nil else { return }
        ipTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshIP()
                try? await Task.sleep(nanoseconds: MonitorViewModel.ipAutoRefreshSeconds * 1_000_000_000)
            }
        }
    }

    private func stopIPAutoRefresh() {
        ipTask?.cancel()
        ipTask = nil
    }

    /// Manual refresh (the dashboard button) — always available regardless of the auto setting.
    func refreshIP() async {
        localIP = MonitorViewModel.currentLocalIP()
        publicIP = await MonitorViewModel.fetchPublicIP()
    }

    /// Shared session for fetching the public IP (built once instead of per request).
    private static let ipSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    /// Third-party services used to discover the public IP (documented in the README).
    static let publicIPEndpoints = ["https://api.ipify.org", "https://ifconfig.me/ip", "https://icanhazip.com"]

    /// Tries the public-IP services in order.
    private static func fetchPublicIP() async -> String? {
        let session = ipSession
        for ep in publicIPEndpoints {
            guard let url = URL(string: ep) else { continue }
            do {
                let (data, _) = try await session.data(from: url)
                let ip = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let ip, !ip.isEmpty, ip.count <= 45 { return ip }
            } catch { continue }
        }
        return nil
    }

    /// Local (IPv4) address of the active network interface.
    private static func currentLocalIP() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(bitPattern: cur.pointee.ifa_flags)
            let addr = cur.pointee.ifa_addr
            if (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
               (flags & IFF_LOOPBACK) == 0,
               let addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: cur.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("utun") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                   &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        address = String(cString: host)
                        if name.hasPrefix("en") { break } // prefer the primary interface (en0/en1)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return address
    }

    // MARK: - Measurement loop

    /// Starts a round every `intervalSeconds`. Rounds never wait for replies, so one
    /// unreachable target can't slow down the updates of the others.
    private func runLoop() async {
        while !Task.isCancelled && isMonitoring {
            startRound()
            let nanos = UInt64(max(0.5, intervalSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
        }
    }

    /// Probes every enabled target that has no probe in flight.
    private func startRound() {
        guard !isAsleep, Date() >= resumeAt else { return }
        router.checkIfDue()
        markOverdueProbes()
        for target in targets where target.isEnabled {
            if probes[target.id] != nil {
                probes[target.id]?.rounds += 1
                continue
            }
            let token = UUID()
            let task = Task { [weak self, engine] in
                let r = await engine.ping(host: target.host, port: target.port, proxy: target.proxy)
                self?.finishProbe(targetID: target.id, token: token, sample: r.sample, breakdown: r.breakdown)
            }
            probes[target.id] = Probe(token: token, startedAt: .now(), startDate: Date(), task: task)
        }
        updateVerdict()
    }

    private func updateVerdict() {
        let monitors = targets.filter { $0.isEnabled }.map { target in
            VerdictEvaluator.Monitor(name: target.name, zone: target.effectiveZone, viaProxy: target.usesProxy,
                                     state: LinkState.from(histories[target.id] ?? []))
        }
        let new = VerdictEvaluator.evaluate(monitors: monitors, router: router.state, hasNetwork: router.hasNetwork)
        if new != verdict { verdict = new }
        outages.record(verdict: new)
    }

    /// Opens one new connection when the diagnosis no longer matches the current response time.
    private func refreshDiagnosisIfNeeded(_ target: PingTarget) {
        guard breakdowns[target.id]?.isSetupStale == true,
              Date().timeIntervalSince(diagnosisDates[target.id] ?? .distantPast) >= Self.diagnosisIntervalSeconds
        else { return }
        diagnosisDates[target.id] = Date()
        Task { [weak self, engine] in
            guard let fresh = await engine.freshBreakdown(host: target.host, port: target.port, proxy: target.proxy),
                  let self, self.isMonitoring, self.targets.contains(target) else { return }
            self.breakdowns[target.id] = (self.breakdowns[target.id] ?? PingBreakdown()).merged(with: fresh)
        }
    }

    /// Shows "no reply" for probes that are taking too long, without waiting for the full
    /// timeout. Display only: if a late reply arrives, it is still recorded normally.
    private func markOverdueProbes() {
        let now = DispatchTime.now().uptimeNanoseconds
        var newStats = stats
        var changed = false
        for (id, probe) in probes {
            let waited = Double(now - probe.startedAt.uptimeNanoseconds) / 1_000_000_000
            if waited >= Self.overdueSeconds, newStats[id]?.current != nil {
                newStats[id]?.current = nil
                changed = true
            }
        }
        if changed { stats = newStats }
    }

    /// Queues a finished probe. Results arriving close together are published as one update
    /// (frequent publishing during layout can cause crashes).
    private func finishProbe(targetID: UUID, token: UUID, sample: PingSample, breakdown: PingBreakdown?) {
        // Ignore probes cancelled by stopping, or by editing/removing the target.
        guard let probe = probes[targetID], probe.token == token else { return }
        probes[targetID] = nil
        var sample = sample
        sample.rounds = probe.rounds
        pendingResults.append(Finished(id: targetID, startDate: probe.startDate, sample: sample, breakdown: breakdown))
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.publishDelayNanos)
            guard !Task.isCancelled else { return }
            self?.publishPendingResults()
        }
    }

    private func publishPendingResults() {
        flushTask = nil
        let results = pendingResults
        pendingResults = []
        guard !results.isEmpty else { return }

        var newHistories = histories
        var newStats = stats
        var newBreakdowns = breakdowns
        for result in results {
            let id = result.id
            var list = newHistories[id] ?? []
            list.append(result.sample)
            if list.count > maxSamples {
                list.removeFirst(list.count - maxSamples)
            }
            newHistories[id] = list
            newStats[id] = StatisticsCalculator.compute(from: list)
            if let bd = result.breakdown {
                newBreakdowns[id] = (newBreakdowns[id] ?? PingBreakdown()).merged(with: bd)
            }
        }
        histories = newHistories
        stats = newStats
        breakdowns = newBreakdowns

        for result in results {
            guard let target = targets.first(where: { $0.id == result.id }) else { continue }
            evaluateAlert(target: target, sample: result.sample)
            // With the Mac itself offline, the monitors say nothing about the internet;
            // that time is recorded once, as a connection outage.
            if router.hasNetwork {
                outages.record(target: target, sample: result.sample, startedAt: result.startDate)
            } else {
                outages.endTracking(target.id)
            }
            refreshDiagnosisIfNeeded(target)
        }
        updateVerdict()
    }

    /// Drops a target's in-flight probe and unpublished results.
    private func discardProbe(for id: UUID) {
        probes.removeValue(forKey: id)?.task.cancel()
        pendingResults.removeAll { $0.id == id }
    }

    // MARK: - Data access

    func history(for target: PingTarget) -> [PingSample] {
        histories[target.id] ?? []
    }

    func statistics(for target: PingTarget) -> TargetStatistics {
        stats[target.id] ?? .empty
    }

    func breakdown(for target: PingTarget) -> PingBreakdown? {
        breakdowns[target.id]
    }

    /// Monitors in the selected display order.
    var sortedTargets: [PingTarget] {
        switch sortOrder {
        case .manual:
            return targets
        case .name:
            return targets.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .ping:
            return targets.sorted { a, b in
                let pa = stats[a.id]?.current ?? .greatestFiniteMagnitude
                let pb = stats[b.id]?.current ?? .greatestFiniteMagnitude
                return pa < pb   // lowest ping first
            }
        case .quality:
            return targets.sorted { a, b in
                let sa = (stats[a.id]?.sampleCount ?? 0) > 0 ? (stats[a.id]?.score ?? -1) : -1
                let sb = (stats[b.id]?.sampleCount ?? 0) > 0 ? (stats[b.id]?.score ?? -1) : -1
                return sa > sb   // best quality first
            }
        }
    }

    /// Manual reordering (drag). Takes the current display order as the base,
    /// applies the move, and saves it as the new manual order.
    func moveTargets(from source: IndexSet, to destination: Int) {
        var display = sortedTargets
        display.move(fromOffsets: source, toOffset: destination)
        targets = display
        sortOrder = .manual
        saveTargets()
    }

    /// Worst state among all enabled targets (for the menu-bar icon).
    var overallStatistics: TargetStatistics? {
        let active = targets.filter { $0.isEnabled }
        return StatisticsCalculator.worst(of: active.compactMap { stats[$0.id] })
    }

    /// Statistics of the monitor selected for the menu bar ("auto" = worst monitor).
    func menuBarStats(for sel: String) -> TargetStatistics? {
        if sel != "auto", let id = UUID(uuidString: sel),
           targets.contains(where: { $0.id == id }), let s = stats[id] {
            return s
        }
        return overallStatistics
    }

    // MARK: - Target management

    func addTarget(_ target: PingTarget) {
        targets.append(target)
        saveTargets()
    }

    func updateTarget(_ target: PingTarget) {
        guard let idx = targets.firstIndex(where: { $0.id == target.id }) else { return }
        let old = targets[idx]
        targets[idx] = target
        discardProbe(for: target.id)
        diagnosisDates[target.id] = nil
        // Another server, port or route: earlier measurements no longer describe this monitor.
        if old.host != target.host || old.port != target.port || old.proxy != target.proxy {
            histories[target.id] = nil
            stats[target.id] = nil
            breakdowns[target.id] = nil
            outages.endTracking(target.id)
        } else if !target.isEnabled {
            outages.endTracking(target.id)
        }
        alertStates[target.id] = nil   // reset alert state after an edit
        saveTargets()
        requestNotificationPermissionIfNeeded()
    }

    func removeTarget(_ target: PingTarget) {
        targets.removeAll { $0.id == target.id }
        discardProbe(for: target.id)
        outages.endTracking(target.id)
        histories[target.id] = nil
        stats[target.id] = nil
        breakdowns[target.id] = nil
        alertStates[target.id] = nil
        saveTargets()
    }

    /// Clears a monitor's history and statistics (without removing the monitor itself).
    func clearHistory(for target: PingTarget) {
        discardProbe(for: target.id)
        histories[target.id] = []
        stats[target.id] = .empty
        breakdowns[target.id] = nil
        alertStates[target.id] = nil
    }

    // MARK: - Local persistence

    private func saveTargets() {
        if let data = try? JSONEncoder().encode(targets) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.savedTargets)
        }
    }

    private func loadTargets() {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.savedTargets),
              let decoded = try? JSONDecoder().decode([PingTarget].self, from: data) else { return }
        targets = decoded
    }

    static let defaultTargets: [PingTarget] = [
        PingTarget(name: "Google DNS", host: "8.8.8.8", port: 443),
        PingTarget(name: "Cloudflare", host: "1.1.1.1", port: 443),
        PingTarget(name: "Google", host: "google.com", port: 443),
        PingTarget(name: "Aparat", host: "www.aparat.com", port: 443, zone: .domestic),
        PingTarget(name: "Digikala", host: "www.digikala.com", port: 443, zone: .domestic)
    ]
}
