import Foundation
import Network

// MARK: - Zones

/// Which part of the network a monitor stands for.
enum TargetZone: String, Codable, CaseIterable, Sendable {
    case domestic, international

    /// Guess used while the user has not chosen a zone: ".ir" names are domestic.
    static func guess(host raw: String) -> TargetZone {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        host = String(host.prefix { $0 != "/" && $0 != ":" && $0 != "?" })
        return host.hasSuffix(".ir") ? .domestic : .international
    }
}

// MARK: - State of one monitor

/// Condition of one monitor over the last seconds, from best to worst.
enum LinkState: Int, Comparable {
    case up, slow, unstable, down

    static func < (a: LinkState, b: LinkState) -> Bool { a.rawValue < b.rawValue }

    static let windowSeconds: Double = 30
    static let unstableLossPercent: Double = 30

    /// nil when there is not enough recent data.
    static func from(_ samples: [PingSample], now: Date = Date()) -> LinkState? {
        let recent = samples.filter { now.timeIntervalSince($0.date) <= windowSeconds }
        guard !recent.isEmpty else { return nil }
        let lastTwo = recent.suffix(2)
        if lastTwo.allSatisfy({ !$0.success }) {
            return lastTwo.count == 2 ? .down : nil   // one lost ping proves nothing
        }
        if StatisticsCalculator.lossPercent(of: recent) >= unstableLossPercent, recent.count >= 3 {
            return .unstable
        }
        let rtts = recent.compactMap { $0.rttMs }
        let average = rtts.reduce(0, +) / Double(max(1, rtts.count))
        return average >= Calibration.latencyWorst ? .slow : .up
    }
}

// MARK: - Verdict

/// Where the problem is, in one sentence.
struct NetworkVerdict: Equatable {
    enum Kind: String, Codable {
        case collecting, healthy
        case macOffline, routerDown, noInternet
        case internationalDown, domesticDown
        case internationalDegraded, domesticDegraded, allDegraded
        case proxyDown, serverDown, unclear
    }
    enum Severity { case neutral, good, warning, bad }

    var kind: Kind
    var title: String
    var detail: String

    static let collecting = NetworkVerdict(kind: .collecting, title: "Checking your connection…", detail: "")

    var severity: Severity {
        switch kind {
        case .collecting: return .neutral
        case .healthy: return .good
        case .internationalDegraded, .domesticDegraded, .allDegraded,
             .proxyDown, .serverDown, .unclear: return .warning
        case .macOffline, .routerDown, .noInternet, .internationalDown, .domesticDown: return .bad
        }
    }

    /// Kinds written to the outage history as a connection outage.
    var isOutage: Bool { severity == .bad }
}

/// Compares the monitors of each zone, the router and the proxies to locate a problem.
enum VerdictEvaluator {

    struct Monitor {
        var name: String
        var zone: TargetZone
        var viaProxy: Bool
        var state: LinkState?
    }

    /// `noReply` is only set when this router has answered before, because some never do.
    enum Router { case reachable, noReply, unknown }

    static func evaluate(monitors: [Monitor], router: Router, hasNetwork: Bool) -> NetworkVerdict {
        guard hasNetwork else {
            return NetworkVerdict(kind: .macOffline, title: "Your Mac is not connected to a network",
                                  detail: "Check Wi-Fi or the network cable.")
        }
        let known = monitors.filter { $0.state != nil }
        let direct = known.filter { !$0.viaProxy }
        let proxied = known.filter { $0.viaProxy }
        let domestic = direct.filter { $0.zone == .domestic }
        let international = direct.filter { $0.zone == .international }

        // One healthy monitor is enough to show that a path works.
        let dom = best(domestic), intl = best(international), prox = best(proxied)

        guard let overall = best(direct) else {
            guard let prox else { return .collecting }
            if prox == .down {
                return NetworkVerdict(kind: .proxyDown, title: "Nothing answers through the proxy",
                                      detail: "Add a monitor without a proxy to see whether the internet itself works.")
            }
            return NetworkVerdict(kind: .healthy, title: "The proxy is working",
                                  detail: "Add a monitor without a proxy to check the direct connection too.")
        }

        let proxyNote = (prox != nil && prox != .down) ? " Your proxy still works." : ""

        // Everything direct is down.
        if overall == .down {
            if router == .noReply {
                return NetworkVerdict(kind: .routerDown, title: "Your router is not answering",
                                      detail: "The problem is between this Mac and the router (Wi-Fi, cable or the router itself).")
            }
            if direct.count == 1 {
                return unclear(direct[0].name, proxyNote)
            }
            if dom == nil {
                return NetworkVerdict(kind: .internationalDown, title: "No international site answers",
                                      detail: "Add a domestic monitor to see whether only the international link is down." + proxyNote)
            }
            let routerNote = router == .reachable ? "The router answers, so the problem is likely your internet provider." : "The problem is likely the router or your internet provider."
            return NetworkVerdict(kind: .noInternet, title: "No internet connection", detail: routerNote + proxyNote)
        }

        // One side is down while the other answers.
        if intl == .down, let dom, dom != .down {
            if international.count == 1 { return unclear(international[0].name, proxyNote) }
            return NetworkVerdict(kind: .internationalDown,
                                  title: "Domestic internet works, the international link is down",
                                  detail: "None of your international monitors answers." + proxyNote)
        }
        if dom == .down, let intl, intl != .down {
            if domestic.count == 1 { return unclear(domestic[0].name, proxyNote) }
            return NetworkVerdict(kind: .domesticDown,
                                  title: "International sites work, domestic ones do not answer",
                                  detail: "A VPN that is on can also cause this.")
        }

        // Slow or unstable.
        if let dom, let intl, dom > .up, intl > .up {
            return NetworkVerdict(kind: .allDegraded, title: "Your whole connection is \(word(max(dom, intl)))",
                                  detail: "Domestic and international monitors are both affected. Check Wi-Fi and your internet provider.")
        }
        if let intl, intl > .up {
            let title = dom == nil ? "International sites are \(word(intl))"
                                   : "Domestic internet is fine, the international link is \(word(intl))"
            return NetworkVerdict(kind: .internationalDegraded, title: title,
                                  detail: dom == nil ? "Add a domestic monitor to see whether only the international link is affected." : "")
        }
        if let dom, dom > .up {
            return NetworkVerdict(kind: .domesticDegraded, title: "Domestic sites are \(word(dom))", detail: "")
        }

        // The connection is fine; look for a single broken monitor.
        if prox == .down {
            return NetworkVerdict(kind: .proxyDown, title: "The internet works, your proxy does not",
                                  detail: "Monitors that go through a proxy get no reply.")
        }
        let broken = known.filter { $0.state == .down }.map { $0.name }
        if !broken.isEmpty {
            return NetworkVerdict(kind: .serverDown, title: "Your internet is fine",
                                  detail: "No reply from \(broken.joined(separator: ", ")). The problem is likely on that side, or the site is blocked on your network.")
        }
        return NetworkVerdict(kind: .healthy, title: "Your internet is fine",
                              detail: dom == nil ? "Add a domestic monitor so NetICU can tell a domestic problem from an international one." : "")
    }

    private static func best(_ group: [Monitor]) -> LinkState? { group.compactMap { $0.state }.min() }

    private static func word(_ s: LinkState) -> String { s == .slow ? "slow" : "unstable" }

    private static func unclear(_ name: String, _ note: String) -> NetworkVerdict {
        NetworkVerdict(kind: .unclear, title: "\(name) is not answering",
                       detail: "One monitor can't show whether that server or the link to it is down. Add a second one in the same zone." + note)
    }
}

// MARK: - Router

/// Tracks the network path and whether the router answers.
@MainActor
final class RouterMonitor {
    private(set) var hasNetwork = true
    private(set) var state: VerdictEvaluator.Router = .unknown

    private var pathMonitor: NWPathMonitor?
    private var gateway: NWEndpoint.Host?
    private var hasReplied = false
    private var lastCheck = Date.distantPast
    private var checkTask: Task<Void, Never>?

    private static let checkIntervalSeconds: Double = 5

    func start() {
        guard pathMonitor == nil else { return }
        // VPN tunnels are "other" interfaces; leaving them out gives the real router.
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        monitor.pathUpdateHandler = { @Sendable [weak self] path in
            let connected = path.status == .satisfied
            var host: NWEndpoint.Host?
            for case .hostPort(let h, _) in path.gateways {
                if case .ipv4 = h { host = h; break }
                if host == nil { host = h }
            }
            let found = host
            Task { @MainActor [weak self] in self?.update(connected: connected, gateway: found) }
        }
        monitor.start(queue: DispatchQueue(label: "NetICU.path"))
        pathMonitor = monitor
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        checkTask?.cancel()
        checkTask = nil
        gateway = nil
        hasReplied = false
        hasNetwork = true
        state = .unknown
    }

    private func update(connected: Bool, gateway new: NWEndpoint.Host?) {
        guard pathMonitor != nil else { return }
        hasNetwork = connected
        if new != gateway {
            gateway = new
            hasReplied = false
            state = .unknown
            lastCheck = .distantPast
        }
    }

    /// Called every round; checks at most once per `checkIntervalSeconds`.
    func checkIfDue() {
        guard hasNetwork, let gateway, checkTask == nil,
              Date().timeIntervalSince(lastCheck) >= Self.checkIntervalSeconds else { return }
        lastCheck = Date()
        checkTask = Task { [weak self] in
            let replied = await RouterProbe.replies(gateway)
            guard let self, !Task.isCancelled else { return }
            self.checkTask = nil
            guard self.gateway == gateway else { return }
            if replied { self.hasReplied = true }
            self.state = replied ? .reachable : (self.hasReplied ? .noReply : .unknown)
        }
    }
}

/// Tries to open a TCP connection to the router. A refused connection is a reply too.
enum RouterProbe {
    nonisolated static func replies(_ host: NWEndpoint.Host) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let queue = DispatchQueue(label: "NetICU.router")
            let ports: [NWEndpoint.Port] = [80, 443, 53]
            let connections = ports.map { port -> NWConnection in
                let parameters = NWParameters.tcp
                parameters.prohibitedInterfaceTypes = [.other]
                return NWConnection(host: host, port: port, using: parameters)
            }
            let once = ResumeOnce(continuation, connections)
            for connection in connections {
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.finish(true)
                    case .waiting(let error), .failed(let error):
                        if case .posix(let code) = error, code == .ECONNREFUSED { once.finish(true) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
            queue.asyncAfter(deadline: .now() + 2) { once.finish(false) }
        }
    }
}

/// Resumes a continuation exactly once and closes the connections.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var continuation: CheckedContinuation<Bool, Never>?
    private nonisolated(unsafe) var connections: [NWConnection]

    nonisolated init(_ continuation: CheckedContinuation<Bool, Never>, _ connections: [NWConnection]) {
        self.continuation = continuation
        self.connections = connections
    }

    nonisolated func finish(_ value: Bool) {
        lock.lock()
        let waiting = continuation
        let open = connections
        continuation = nil
        connections = []
        lock.unlock()
        guard let waiting else { return }
        open.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        waiting.resume(returning: value)
    }
}
