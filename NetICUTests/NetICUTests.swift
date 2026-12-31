import XCTest
@testable import NetICU

// MARK: - StatisticsCalculator

final class StatisticsCalculatorTests: XCTestCase {

    /// Calibration reads UserDefaults (shared with the host app), so the previous
    /// values are saved here and restored in tearDown.
    private var savedDefaults: [String: Any?] = [:]
    private let calibrationKeys = [
        DefaultsKey.latencyBest, DefaultsKey.latencyWorst, DefaultsKey.lossWorst,
        DefaultsKey.weightLatency, DefaultsKey.weightJitter, DefaultsKey.weightLoss
    ]

    override func setUp() {
        super.setUp()
        for key in calibrationKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)   // force default calibration
        }
    }

    override func tearDown() {
        for key in calibrationKeys {
            if let value = savedDefaults[key] ?? nil {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults = [:]
        super.tearDown()
    }

    /// Builds samples ending `secondsAgo` seconds in the past, 0.1 s apart.
    private func samples(_ rtts: [Double?], secondsAgo: Double = 10) -> [PingSample] {
        let start = Date().addingTimeInterval(-secondsAgo)
        return rtts.enumerated().map { i, rtt in
            PingSample(date: start.addingTimeInterval(Double(i) * 0.1), rttMs: rtt)
        }
    }

    // MARK: compute

    func testComputeEmptyInputReturnsEmpty() {
        let stats = StatisticsCalculator.compute(from: [])
        XCTAssertEqual(stats.sampleCount, 0)
        XCTAssertNil(stats.current)
        XCTAssertEqual(stats.score, 0)
    }

    func testComputeBasicStats() {
        let stats = StatisticsCalculator.compute(from: samples([100, 200, 300]))
        XCTAssertEqual(stats.sampleCount, 3)
        XCTAssertEqual(stats.average ?? 0, 200, accuracy: 0.001)
        XCTAssertEqual(stats.minimum, 100)
        XCTAssertEqual(stats.maximum, 300)
        XCTAssertEqual(stats.lossPercent, 0)
    }

    func testCurrentIsLatestSample() {
        let stats = StatisticsCalculator.compute(from: samples([100, 250]))
        XCTAssertEqual(stats.current, 250)
    }

    func testCurrentIsNilWhenLatestSampleFailed() {
        let stats = StatisticsCalculator.compute(from: samples([100, 250, nil]))
        XCTAssertNil(stats.current)
        XCTAssertEqual(stats.average ?? 0, 175, accuracy: 0.001)   // other stats unaffected
    }

    func testWorstPrefersMonitorWithNoReply() {
        var slow = TargetStatistics(); slow.sampleCount = 5; slow.score = 20; slow.current = 600
        var down = TargetStatistics(); down.sampleCount = 5; down.score = 90
        XCTAssertEqual(StatisticsCalculator.worst(of: [slow, down])?.score, 90)
        down.current = 50
        XCTAssertEqual(StatisticsCalculator.worst(of: [slow, down])?.score, 20)
        XCTAssertNil(StatisticsCalculator.worst(of: [.empty]))
    }

    func testLossPercent() {
        let stats = StatisticsCalculator.compute(from: samples([100, nil, 100, nil]))
        XCTAssertEqual(stats.lossPercent, 50, accuracy: 0.001)
    }

    func testSamplesOutsideWindowAreExcluded() {
        let old = samples([50], secondsAgo: StatisticsCalculator.statsWindowSeconds + 60)
        let recent = samples([100, 110])
        let stats = StatisticsCalculator.compute(from: old + recent)
        XCTAssertEqual(stats.sampleCount, 2)
        XCTAssertEqual(stats.minimum, 100)   // the old 50 ms sample must not count
    }

    // MARK: jitter

    func testJitterIsMeanAbsoluteDifference() {
        // diffs: |110-100| = 10, |90-110| = 20 → mean 15
        let j = StatisticsCalculator.jitter(of: samples([100, 110, 90]))
        XCTAssertEqual(j ?? 0, 15, accuracy: 0.001)
    }

    func testJitterSkipsFailedSamples() {
        let j = StatisticsCalculator.jitter(of: samples([100, nil, 110]))
        XCTAssertEqual(j ?? 0, 10, accuracy: 0.001)
    }

    func testJitterNeedsAtLeastTwoSuccessfulSamples() {
        XCTAssertNil(StatisticsCalculator.jitter(of: samples([100, nil])))
    }

    // MARK: percentile

    func testPercentile() {
        let values = (1...100).map(Double.init).shuffled()
        // idx = round(99 * 0.95) = 94 → sorted[94] = 95
        XCTAssertEqual(StatisticsCalculator.percentile(values, 0.95), 95)
        XCTAssertEqual(StatisticsCalculator.percentile(values, 0), 1)
        XCTAssertEqual(StatisticsCalculator.percentile(values, 1), 100)
        XCTAssertNil(StatisticsCalculator.percentile([], 0.5))
    }

    // MARK: qualityScore / scoreRamp

    func testQualityScoreWithoutDataIsZero() {
        XCTAssertEqual(StatisticsCalculator.qualityScore(latency: nil, jitter: nil,
                                                         lossPercent: 0, hasData: false), 0)
    }

    func testQualityScorePerfectConditionsIs100() {
        let s = StatisticsCalculator.qualityScore(latency: 10, jitter: 1,
                                                  lossPercent: 0, hasData: true)
        XCTAssertEqual(s, 100)
    }

    func testQualityScoreWorstConditionsIsZero() {
        let s = StatisticsCalculator.qualityScore(latency: 2000, jitter: 100,
                                                  lossPercent: 100, hasData: true)
        XCTAssertEqual(s, 0)
    }

    func testScoreRampBoundsAndMidpoint() {
        XCTAssertEqual(StatisticsCalculator.scoreRamp(value: 60, best: 60, worst: 700), 100)
        XCTAssertEqual(StatisticsCalculator.scoreRamp(value: 700, best: 60, worst: 700), 0)
        XCTAssertEqual(StatisticsCalculator.scoreRamp(value: 380, best: 60, worst: 700),
                       50, accuracy: 0.001)   // exact midpoint
    }

    func testSubScoresUseDefaultCalibration() {
        XCTAssertEqual(StatisticsCalculator.latencySubScore(10), 100)
        XCTAssertEqual(StatisticsCalculator.latencySubScore(2000), 0)
        XCTAssertEqual(StatisticsCalculator.lossSubScore(0), 100)
        XCTAssertEqual(StatisticsCalculator.lossSubScore(100), 0)
    }

    func testLossLimitsScore() {
        func score(_ loss: Double) -> Int {
            StatisticsCalculator.qualityScore(latency: 20, jitter: 1, lossPercent: loss, hasData: true)
        }
        XCTAssertGreaterThanOrEqual(score(1), 85)
        XCTAssertEqual(score(15), 40)          // "bad loss" setting
        XCTAssertLessThan(score(50), 30)       // was 75 before the limit
        XCTAssertLessThan(score(90), 10)
    }

    func testLossCountsEveryRoundAProbeCovered() {
        var failed = samples([nil])
        failed[0].rounds = 3
        let stats = StatisticsCalculator.compute(from: failed + samples([100, 100, 100], secondsAgo: 5))
        XCTAssertEqual(stats.lossPercent, 50, accuracy: 0.001)
    }

    // MARK: grade

    func testGradeMapping() {
        func grade(_ score: Int) -> String {
            var s = TargetStatistics(); s.score = score; return s.grade
        }
        XCTAssertEqual(grade(100), "A")
        XCTAssertEqual(grade(85), "A")
        XCTAssertEqual(grade(70), "B")
        XCTAssertEqual(grade(50), "C")
        XCTAssertEqual(grade(30), "D")
        XCTAssertEqual(grade(0), "F")
    }
}

// MARK: - PingBreakdown

final class PingBreakdownTests: XCTestCase {

    func testMergedTakesNewValuesAndKeepsOldOnes() {
        let old = PingBreakdown(dnsMs: 10, tcpMs: 20, tlsMs: nil, ttfbMs: 40)
        let new = PingBreakdown(dnsMs: nil, tcpMs: 25, tlsMs: 30, ttfbMs: nil)
        let merged = old.merged(with: new)
        XCTAssertEqual(merged.dnsMs, 10)    // kept (new was nil)
        XCTAssertEqual(merged.tcpMs, 25)    // replaced
        XCTAssertEqual(merged.tlsMs, 30)    // filled in
        XCTAssertEqual(merged.ttfbMs, 40)   // kept
        XCTAssertEqual(merged.date, new.date)
    }

    func testBottleneckDNS() {
        let bd = PingBreakdown(dnsMs: 200, tcpMs: 50, tlsMs: nil, ttfbMs: 150)
        XCTAssertEqual(bd.bottleneck, .dns)
    }

    func testBottleneckServer() {
        // ttfb (200) > tcp (50) * 1.5 and serverThink (150) > 80
        let bd = PingBreakdown(dnsMs: nil, tcpMs: 50, tlsMs: nil, ttfbMs: 200)
        XCTAssertEqual(bd.bottleneck, .server)
    }

    func testBottleneckNetwork() {
        // ttfb (120) is not > tcp (100) * 1.5 → network
        let bd = PingBreakdown(dnsMs: nil, tcpMs: 100, tlsMs: nil, ttfbMs: 120)
        XCTAssertEqual(bd.bottleneck, .network)
    }

    func testBottleneckNoneWithoutTTFB() {
        let bd = PingBreakdown(dnsMs: 10, tcpMs: 20, tlsMs: 5, ttfbMs: nil)
        XCTAssertEqual(bd.bottleneck, PingBreakdown.Bottleneck.none)
    }

    func testBottleneckNoneOnReusedConnection() {
        // No TCP (reused connection) and no slow DNS → no confident call.
        let bd = PingBreakdown(dnsMs: nil, tcpMs: nil, tlsMs: nil, ttfbMs: 90)
        XCTAssertEqual(bd.bottleneck, PingBreakdown.Bottleneck.none)
    }
}

extension PingBreakdownTests {

    func testDiagnosisIgnoresOldTCPWhenResponseTimeChanged() {
        let opened = PingBreakdown(dnsMs: nil, tcpMs: 50, tlsMs: nil, ttfbMs: 60)
        XCTAssertEqual(opened.bottleneck, .network)
        let congested = opened.merged(with: PingBreakdown(ttfbMs: 400))
        XCTAssertTrue(congested.isSetupStale)
        XCTAssertEqual(congested.bottleneck, PingBreakdown.Bottleneck.none)   // was "server"
        let reopened = congested.merged(with: PingBreakdown(tcpMs: 380, ttfbMs: 400))
        XCTAssertFalse(reopened.isSetupStale)
        XCTAssertEqual(reopened.bottleneck, .network)
    }

    func testDiagnosisHoldsWhileResponseTimeIsSimilar() {
        let bd = PingBreakdown(tcpMs: 50, ttfbMs: 200).merged(with: PingBreakdown(ttfbMs: 220))
        XCTAssertEqual(bd.bottleneck, .server)
    }
}

// MARK: - AlertEvaluator

final class AlertEvaluatorTests: XCTestCase {
    private let rule = AlertRule(pingThresholdMs: 200, durationSeconds: 10)
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// Feeds one sample every 2 s and returns the events.
    private func run(_ rtts: [Double?], _ evaluator: inout AlertEvaluator, from: Double = 0) -> [AlertEvaluator.Event] {
        rtts.enumerated().compactMap { i, rtt in
            evaluator.observe(PingSample(date: t0.addingTimeInterval(from + Double(i) * 2), rttMs: rtt), rule: rule)
        }
    }

    func testSustainedFiresOnceThenRecovers() {
        var e = AlertEvaluator()
        XCTAssertEqual(run(Array(repeating: 500, count: 10), &e), [.sustained])
        XCTAssertEqual(run(Array(repeating: 50, count: 10), &e, from: 20), [.recovered])
    }

    func testFlappingConnectionFires() {
        var e = AlertEvaluator()
        XCTAssertEqual(run([50, nil, 50, nil, 50, nil, 50, nil, 50, nil], &e), [.unstable])
    }

    func testSingleLostPingDoesNotFire() {
        var e = AlertEvaluator()
        XCTAssertEqual(run([50, 50, nil, 50, 50, 50, 50], &e), [])
    }

    func testPauseDoesNotCountAsSustained() {
        var e = AlertEvaluator()
        XCTAssertEqual(run([nil], &e), [])
        XCTAssertEqual(run([nil, 50], &e, from: 3600), [])   // e.g. right after sleep
    }
}

// MARK: - Verdict

final class VerdictTests: XCTestCase {
    private func monitor(_ name: String, _ zone: TargetZone, _ state: LinkState?, proxy: Bool = false) -> VerdictEvaluator.Monitor {
        .init(name: name, zone: zone, viaProxy: proxy, state: state)
    }
    private func kind(_ m: [VerdictEvaluator.Monitor], router: VerdictEvaluator.Router = .reachable,
                      hasNetwork: Bool = true) -> NetworkVerdict.Kind {
        VerdictEvaluator.evaluate(monitors: m, router: router, hasNetwork: hasNetwork).kind
    }
    private func pair(_ dom: LinkState, _ intl: LinkState) -> [VerdictEvaluator.Monitor] {
        [monitor("a", .domestic, dom), monitor("b", .domestic, dom),
         monitor("c", .international, intl), monitor("d", .international, intl)]
    }

    func testLocatesTheProblem() {
        XCTAssertEqual(kind(pair(.up, .up)), .healthy)
        XCTAssertEqual(kind(pair(.up, .down)), .internationalDown)
        XCTAssertEqual(kind(pair(.down, .up)), .domesticDown)
        XCTAssertEqual(kind(pair(.down, .down)), .noInternet)
        XCTAssertEqual(kind(pair(.down, .down), router: .noReply), .routerDown)
        XCTAssertEqual(kind(pair(.up, .slow)), .internationalDegraded)
        XCTAssertEqual(kind(pair(.unstable, .slow)), .allDegraded)
        XCTAssertEqual(kind(pair(.up, .up), hasNetwork: false), .macOffline)
        XCTAssertEqual(kind([]), .collecting)
    }

    func testOneBrokenServerIsNotAnOutage() {
        let m = pair(.up, .up) + [monitor("x", .international, .down)]
        XCTAssertEqual(kind(m), .serverDown)
        XCTAssertEqual(kind([monitor("a", .domestic, .up), monitor("x", .international, .down)]), .unclear)
    }

    func testProxyDown() {
        XCTAssertEqual(kind(pair(.up, .up) + [monitor("p", .international, .down, proxy: true)]), .proxyDown)
    }

    func testLinkState() {
        let now = Date()
        func state(_ rtts: [Double?]) -> LinkState? {
            LinkState.from(rtts.enumerated().map { i, r in
                PingSample(date: now.addingTimeInterval(Double(i - rtts.count) * 2), rttMs: r)
            }, now: now)
        }
        XCTAssertNil(state([]))
        XCTAssertEqual(state([50, 50, nil, nil]), .down)
        XCTAssertEqual(state([50, nil, 50, nil, 50]), .unstable)
        XCTAssertEqual(state([50, 50, 50, 50, nil]), .up)
    }

    func testZoneGuess() {
        XCTAssertEqual(TargetZone.guess(host: "https://www.example.ir/path"), .domestic)
        XCTAssertEqual(TargetZone.guess(host: "google.com"), .international)
    }

    func testTargetsSavedByOlderVersionsStillLoad() throws {
        let json = #"{"id":"6F1B1C52-6B0E-4B0B-9C53-0A4B8C1D2E3F","name":"G","host":"google.com","port":443,"isEnabled":true}"#
        let target = try JSONDecoder().decode(PingTarget.self, from: Data(json.utf8))
        XCTAssertNil(target.zone)
    }
}

// MARK: - Outage history

final class OutageStoreTests: XCTestCase {
    private let target = PingTarget(name: "T", host: "example.com")
    private let noon = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-43_200)   // yesterday, midday

    private func feed(_ store: OutageStore, _ rtts: [Double?], from: Double = 0) {
        for (i, rtt) in rtts.enumerated() {
            let sent = noon.addingTimeInterval(from + Double(i) * 2)
            store.record(target: target, sample: PingSample(date: sent.addingTimeInterval(1), rttMs: rtt), startedAt: sent)
        }
    }

    func testOutageOpensAfterTwoFailuresAndCloses() {
        let store = OutageStore(fileURL: nil)
        feed(store, [50, nil, 50])
        XCTAssertTrue(store.outages.isEmpty)
        feed(store, [nil, nil, nil, 50], from: 6)
        XCTAssertEqual(store.outages.count, 1)
        XCTAssertEqual(store.outages[0].start, noon.addingTimeInterval(6))
        XCTAssertEqual(store.outages[0].duration, 7, accuracy: 0.001)
        XCTAssertFalse(store.outages[0].isOngoing)
    }

    func testPauseEndsOutageWhenLastSeen() {
        let store = OutageStore(fileURL: nil)
        feed(store, [nil, nil])
        feed(store, [nil], from: 3600)
        XCTAssertEqual(store.outages.count, 1)
        XCTAssertEqual(store.outages[0].duration, 3, accuracy: 0.001)
    }

    func testDailyReport() {
        let store = OutageStore(fileURL: nil)
        feed(store, [100, nil, nil, 300])
        let rows = store.dailyReport(since: noon.addingTimeInterval(-86_400))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].availability, 50, accuracy: 0.001)
        XCTAssertEqual(rows[0].averageMs ?? 0, 200, accuracy: 0.001)
        XCTAssertEqual(rows[0].outages, 1)
    }

    func testSurvivesRestart() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("neticu-\(UUID().uuidString)/o.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = OutageStore(fileURL: url)
        feed(store, [nil, nil])
        store.save()
        let loaded = OutageStore(fileURL: url)
        XCTAssertEqual(loaded.outages.count, 1)
        XCTAssertFalse(loaded.outages[0].isOngoing)
        XCTAssertEqual(loaded.days.count, 1)
    }

    func testCSVEscaping() {
        XCTAssertEqual(OutageCSV.escape("plain"), "plain")
        XCTAssertEqual(OutageCSV.escape("a,\"b\""), "\"a,\"\"b\"\"\"")
    }
}

// MARK: - HostClassifier (TLS-bypass gating)

final class HostClassifierTests: XCTestCase {

    func testIPv4IsRawIP() {
        XCTAssertTrue(HostClassifier.isRawIPAddress("1.1.1.1"))
        XCTAssertTrue(HostClassifier.isRawIPAddress("8.8.8.8"))
        XCTAssertTrue(HostClassifier.isRawIPAddress("192.168.0.1"))
    }

    func testIPv6IsRawIP() {
        XCTAssertTrue(HostClassifier.isRawIPAddress("2606:4700:4700::1111"))
        XCTAssertTrue(HostClassifier.isRawIPAddress("::1"))
    }

    func testHostnamesAreNotRawIPs() {
        XCTAssertFalse(HostClassifier.isRawIPAddress("google.com"))
        XCTAssertFalse(HostClassifier.isRawIPAddress("1.1.1.1.example.com"))
        XCTAssertFalse(HostClassifier.isRawIPAddress(""))
        XCTAssertFalse(HostClassifier.isRawIPAddress("256.1.1.1"))   // invalid octet
    }
}
