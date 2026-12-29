import Foundation
import Testing
@testable import ClashNodeSelectorCore

private final class MockMihomoClient: MihomoControlling, @unchecked Sendable {
    private let lock = NSLock()
    var snapshot: CoreSnapshot
    var currentSelections: [String: String]
    var allDelays: [String: Double]
    var isolatedDelays: [String: [Double]] = [:]
    var serviceProbeResults: [String: [ServiceProbeID: Double?]] = [:]
    var routeObserver: ((SpeedTarget) async throws -> ActiveRouteObservation?)?
    var burstRunner: (String, SpeedTarget, Int) async throws -> BurstProbeResult
    var speedRunner: (String, ScenarioProfile) async throws -> AdaptiveSpeedResult
    var burstVisitedNodes: [String] = []
    var burstTargetsUsed: [SpeedTargetPreset] = []
    var stage2VisitedNodes: [String] = []
    var syncRestored: [(group: String, node: String)] = []

    init(
        snapshot: CoreSnapshot,
        currentSelections: [String: String],
        allDelays: [String: Double],
        burstRunner: ((String, SpeedTarget, Int) async throws -> BurstProbeResult)? = nil,
        speedRunner: ((String, ScenarioProfile) async throws -> AdaptiveSpeedResult)? = nil
    ) {
        self.snapshot = snapshot
        self.currentSelections = currentSelections
        self.allDelays = allDelays
        self.burstRunner = burstRunner ?? { node, target, _ in
            BurstProbeResult(
                sample: DownloadSample(
                    bytes: 18_000_000,
                    totalDuration: 3.4,
                    steadyDuration: 2.5,
                    bytesPerSecond: 18_000_000,
                    ttfbMs: 240,
                    sparklineMBps: Array(repeating: 18.0, count: 14)
                ),
                route: RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
            )
        }
        self.speedRunner = speedRunner ?? { _, _ in
            AdaptiveSpeedResult(
                pilot: DownloadSample(bytes: 18_000_000, totalDuration: 3.4, steadyDuration: 2.5, bytesPerSecond: 18_000_000, ttfbMs: 240),
                sampleSpeeds: [20.0],
                parallelSpeed: 42.0,
                loadedDelayMs: 75.0,
                adaptiveBytes: 24_000_000,
                totalBytes: 24_000_000,
                parallelError: nil
            )
        }
    }

    func fetchSnapshot(settings: ControllerSettings) async throws -> CoreSnapshot {
        snapshot
    }

    func currentSelection(group: String, settings: ControllerSettings) async throws -> String {
        lock.withLock {
            currentSelections[group] ?? ""
        }
    }

    func selectNode(_ node: String, in group: String, settings: ControllerSettings) async throws {
        lock.withLock {
            currentSelections[group] = node
        }
    }

    func restoreNodeSync(_ node: String, in group: String, settings: ControllerSettings) throws {
        lock.withLock {
            currentSelections[group] = node
            syncRestored.append((group, node))
        }
    }

    func testAllDelays(in group: String, settings: ControllerSettings) async throws -> [String: Double] {
        allDelays
    }

    func testNodeDelay(_ node: String, settings: ControllerSettings) async throws -> Double {
        popIsolatedDelay(for: node)
    }

    func testNodeDelay(
        _ node: String,
        url: String,
        expectedStatus: String?,
        timeoutMs: Int,
        settings: ControllerSettings
    ) async throws -> Double {
        if let matchedProbe = ServiceProbeID.allCases.first(where: { $0.probeURL == url }) {
            let configured = lock.withLock { serviceProbeResults[node]?[matchedProbe] }
            if let configured {
                if let ms = configured {
                    return ms
                }
                throw MihomoError.invalidResponse("Blocked or status mismatch")
            }
            return allDelays[node] ?? 60.0
        }
        return popIsolatedDelay(for: node)
    }

    private func popIsolatedDelay(for node: String) -> Double {
        lock.withLock {
            if var list = isolatedDelays[node], !list.isEmpty {
                let first = list.removeFirst()
                isolatedDelays[node] = list
                return first
            }
            return allDelays[node] ?? 50.0
        }
    }

    func observeCurrentRoute(
        through proxyAddress: String,
        target: SpeedTarget,
        settings: ControllerSettings
    ) async throws -> ActiveRouteObservation? {
        if let observer = routeObserver {
            return try await observer(target)
        }
        return nil
    }

    func verifyRoute(
        for node: String,
        through proxyAddress: String,
        target: SpeedTarget,
        settings: ControllerSettings
    ) async throws -> RouteVerification {
        RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
    }

    func fastBurstTest(
        nodeName: String,
        throughProxy proxyAddress: String,
        target: SpeedTarget,
        durationSeconds: Double,
        maxBytes: Int,
        settings: ControllerSettings,
        onProgress: @escaping @Sendable (_ liveBytesPerSecond: Double?) -> Void
    ) async throws -> BurstProbeResult {
        lock.withLock {
            burstVisitedNodes.append(nodeName)
            burstTargetsUsed.append(target.preset)
        }
        onProgress(18_000_000)
        return try await burstRunner(nodeName, target, maxBytes)
    }

    func adaptiveSpeedTest(
        nodeName: String,
        throughProxy proxyAddress: String,
        target: SpeedTarget,
        pilotHint: DownloadSample?,
        profile: ScenarioProfile,
        settings: ControllerSettings,
        onProgress: @escaping @Sendable (_ phase: String, _ liveBytesPerSecond: Double?) -> Void
    ) async throws -> AdaptiveSpeedResult {
        lock.withLock { stage2VisitedNodes.append(nodeName) }
        onProgress("稳态压测中", 35_000_000)
        return try await speedRunner(nodeName, profile)
    }
}

@Suite("AppModel Funnel, Stratified Sampling, Preflight Fallback & Undo Tests")
@MainActor
struct AppModelTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "ClashNodeSelectorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeSampleSnapshot() -> CoreSnapshot {
        let nodes = [
            NodeDescriptor(name: "HK-01", type: "SS"),
            NodeDescriptor(name: "HK-02", type: "VLESS"),
            NodeDescriptor(name: "HK-03", type: "VLESS"),
            NodeDescriptor(name: "SG-01", type: "Trojan"),
            NodeDescriptor(name: "JP-01", type: "VLESS"),
            NodeDescriptor(name: "VIP-IPLC [3x]", type: "VLESS"),
            NodeDescriptor(name: "US-Current", type: "Hysteria2"),
            NodeDescriptor(name: "Dead-Node", type: "VMess")
        ]
        let group = ProxyGroup(
            name: "PROXY",
            type: "Selector",
            current: "US-Current",
            members: nodes.map(\.name),
            leafCount: nodes.count
        )
        return CoreSnapshot(
            version: "1.19",
            coreMode: "rule",
            groups: [group],
            nodesByGroup: ["PROXY": nodes],
            activeGroupName: "PROXY",
            proxyAddress: "http://127.0.0.1:7897"
        )
    }

    @Test func latencyOnlyPerformsZeroSwitchStage0WithoutFakeBestNodeRecommendation() async {
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: ["HK-01": 35, "SG-01": 65]
        )
        client.serviceProbeResults["HK-01"] = [.openai: nil, .gemini: nil, .github: 55, .telegram: 40]
        client.serviceProbeResults["SG-01"] = [.openai: 110, .gemini: 95, .github: 80, .telegram: 70]

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        model.scenarioProfile = .aiProductivity
        await model.refresh()
        await model.runLatencyOnly()

        let dead = model.nodes.first(where: { $0.name == "Dead-Node" })
        #expect(dead?.latencyStatus == .timeout)
        #expect(dead?.isTimedOut == true)

        #expect(client.currentSelections["PROXY"] == "US-Current")
        // Critical truthfulness guarantee: bestNode MUST stay nil until actual throughput is verified!
        #expect(model.bestNode == nil)
        #expect(model.bestStage0Candidate?.name == "SG-01")
    }

    @Test func stratifiedRegionSamplingPreventsLowPingHKClusterMonopoly() async {
        let nodes = [
            NodeDescriptor(name: "HK-01", type: "VLESS"),
            NodeDescriptor(name: "HK-02", type: "VLESS"),
            NodeDescriptor(name: "HK-03", type: "VLESS"),
            NodeDescriptor(name: "HK-04", type: "VLESS"),
            NodeDescriptor(name: "JP-01", type: "VLESS"),
            NodeDescriptor(name: "SG-01", type: "Trojan"),
            NodeDescriptor(name: "US-01", type: "Hysteria2")
        ]
        let group = ProxyGroup(name: "PROXY", type: "Selector", current: "HK-01", members: nodes.map(\.name), leafCount: nodes.count)
        let snapshot = CoreSnapshot(
            version: "1.19",
            coreMode: "rule",
            groups: [group],
            nodesByGroup: ["PROXY": nodes],
            activeGroupName: "PROXY",
            proxyAddress: "http://127.0.0.1:7897"
        )
        let client = MockMihomoClient(
            snapshot: snapshot,
            currentSelections: ["PROXY": "HK-01"],
            allDelays: [
                "HK-01": 24, "HK-02": 26, "HK-03": 28, "HK-04": 30,
                "JP-01": 85, "SG-01": 95, "US-01": 165
            ]
        )
        for hk in ["HK-01", "HK-02", "HK-03", "HK-04"] {
            client.serviceProbeResults[hk] = [.openai: nil, .gemini: nil, .github: 50, .telegram: 45]
        }
        for overseas in ["JP-01", "SG-01", "US-01"] {
            client.serviceProbeResults[overseas] = [.openai: 130, .gemini: 120, .github: 110, .telegram: 105]
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        model.scenarioProfile = .aiProductivity
        model.candidateLimit = 4
        model.includeCurrentNodeBaseline = false
        await model.refresh()
        await model.runSmartTest()

        // Even though all 4 HK nodes had much lower gstatic 204 ping (24-30ms), stratified sampling
        // ensures JP-01, SG-01, and US-01 all enter the real download & TTFB benchmark!
        #expect(client.burstVisitedNodes.contains("JP-01"))
        #expect(client.burstVisitedNodes.contains("SG-01"))
        #expect(client.burstVisitedNodes.contains("US-01"))
        // And Stage 2 now runs for AI Productivity finalists too!
        #expect(!client.stage2VisitedNodes.isEmpty)
    }

    @Test func preflightAutoFallbacksFromAppleCDNDirectAndBridgesSubGroup() async {
        let hkLeaves = [
            NodeDescriptor(name: "HK-01", type: "VLESS"),
            NodeDescriptor(name: "HK-02", type: "VLESS")
        ]
        let topGroup = ProxyGroup(
            name: "节点选择",
            type: "Selector",
            current: "自动选择",
            members: ["自动选择", "香港分组", "HK-01", "HK-02"],
            leafCount: 2,
            subGroupNames: ["自动选择", "香港分组"]
        )
        let subGroup = ProxyGroup(
            name: "香港分组",
            type: "Selector",
            current: "HK-01",
            members: ["HK-01", "HK-02"],
            leafCount: 2
        )
        let snapshot = CoreSnapshot(
            version: "1.19",
            coreMode: "rule",
            groups: [topGroup, subGroup],
            nodesByGroup: ["节点选择": hkLeaves, "香港分组": hkLeaves],
            activeGroupName: "香港分组",
            defaultMatchGroupName: "节点选择",
            proxyAddress: "http://127.0.0.1:7897"
        )
        let client = MockMihomoClient(
            snapshot: snapshot,
            currentSelections: ["节点选择": "自动选择", "香港分组": "HK-01"],
            allDelays: ["HK-01": 35, "HK-02": 40]
        )
        // Simulate Apple CDN hitting DIRECT via RuleSet(apple), while Cloudflare routes via 节点选择 -> 自动选择!
        client.routeObserver = { target in
            if target.isAppleCDNEndpoint {
                return ActiveRouteObservation(targetHost: target.host, chains: ["DIRECT"], rule: "RuleSet(apple)")
            }
            return ActiveRouteObservation(targetHost: target.host, chains: ["HK-01", "自动选择", "节点选择"], rule: "MATCH")
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        model.settings.speedPreset = .appleCDN
        await model.refresh()
        model.selectGroup("香港分组")
        await model.runSmartTest()

        // 1. Automatically fell back from Apple CDN (DIRECT) to Cloudflare!
        #expect(client.burstTargetsUsed.allSatisfy { $0 == .cloudflare })
        #expect(model.directRuleWarning?.contains("Cloudflare") == true)
        // 2. Both HK-01 and HK-02 completed real speed testing!
        #expect(model.testedSpeedCount == 2)
        // 3. BOTH outer parent group ("节点选择" -> "自动选择") and sub-group ("香港分组" -> "HK-01") were restored!
        #expect(client.currentSelections["节点选择"] == "自动选择")
        #expect(client.currentSelections["香港分组"] == "HK-01")
    }

    @Test func funnelSkipsHighMultiplierInBatchAndPrunesToTop4Finalists() async {
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: [
                "VIP-IPLC [3x]": 22,
                "HK-01": 30,
                "HK-02": 40,
                "HK-03": 45,
                "SG-01": 55,
                "JP-01": 70,
                "US-Current": 160
            ]
        )
        client.burstRunner = { node, target, _ in
            let speedMB: Double
            switch node {
            case "HK-01": speedMB = 32
            case "HK-02": speedMB = 26
            case "SG-01": speedMB = 22
            case "HK-03": speedMB = 18
            case "JP-01": speedMB = 1.2
            default: speedMB = 9
            }
            return BurstProbeResult(
                sample: DownloadSample(bytes: 18_000_000, totalDuration: 3.3, steadyDuration: 2.4, bytesPerSecond: speedMB * 1_000_000, ttfbMs: 250),
                route: RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
            )
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        model.scenarioProfile = .streaming
        model.candidateLimit = 8
        model.includeCurrentNodeBaseline = true
        await model.refresh()
        await model.runSmartTest()

        let vip = model.nodes.first(where: { $0.name == "VIP-IPLC [3x]" })
        #expect(vip?.skippedDownloadDueToMultiplier == true)
        #expect(!client.burstVisitedNodes.contains("VIP-IPLC [3x]"))

        #expect(client.burstVisitedNodes.contains("JP-01"))
        #expect(!client.stage2VisitedNodes.contains("JP-01"))
        #expect(model.nodes.first(where: { $0.name == "JP-01" })?.funnelStageReached == 1)

        #expect(client.stage2VisitedNodes.contains("HK-01"))
        #expect(client.stage2VisitedNodes.contains("US-Current"))
        #expect(client.currentSelections["PROXY"] == "US-Current")
    }

    @Test func manualSingleTestOnHighMultiplierNodeCapsAt8MBLightBurst() async {
        var observedMaxBytes = 0
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: ["VIP-IPLC [3x]": 25]
        )
        client.burstRunner = { node, target, maxBytes in
            observedMaxBytes = maxBytes
            return BurstProbeResult(
                sample: DownloadSample(bytes: 5_000_000, totalDuration: 2.0, steadyDuration: 1.5, bytesPerSecond: 25_000_000, ttfbMs: 210),
                route: RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
            )
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        await model.refresh()

        model.triggerSingleNodeTest("VIP-IPLC [3x]")
        #expect(model.showConfirmation)
        #expect(model.estimatedBilledTrafficMB == 24)

        await model.runSmartTest(singleTargetNode: "VIP-IPLC [3x]")
        #expect(observedMaxBytes == 8_000_000)
        #expect(client.stage2VisitedNodes.isEmpty)
        #expect(client.currentSelections["PROXY"] == "US-Current")
    }

    @Test func externalSwitchDuringDownloadDiscardsPollutedResultAndStops() async {
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: ["HK-01": 30, "HK-02": 40, "US-Current": 150]
        )
        client.burstRunner = { node, target, _ in
            if node == "HK-01" {
                client.currentSelections["PROXY"] = "SG-01"
            }
            return BurstProbeResult(
                sample: DownloadSample(bytes: 12_000_000, totalDuration: 3.3, steadyDuration: 2.4, bytesPerSecond: 40_000_000),
                route: RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
            )
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        await model.refresh()
        await model.runSmartTest(singleTargetNode: "HK-01")

        let hk01 = model.nodes.first(where: { $0.name == "HK-01" })
        #expect(hk01?.pilotSpeed == nil)
        #expect(hk01?.errorMessage != nil)
        #expect(client.currentSelections["PROXY"] == "SG-01")
    }

    @Test func instantSwitchAndOneClickUndo() async {
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: ["HK-01": 30]
        )
        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        await model.refresh()

        model.switchNodeInstant("HK-01")
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(model.currentNodeName == "HK-01")
        #expect(model.undoSwitchState?.previousNode == "US-Current")

        model.undoLastSwitch()
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(model.currentNodeName == "US-Current")
        #expect(model.undoSwitchState == nil)
    }

    @Test func terminationRestorerWorksMidFlight() async throws {
        let client = MockMihomoClient(
            snapshot: makeSampleSnapshot(),
            currentSelections: ["PROXY": "US-Current"],
            allDelays: ["HK-01": 30, "US-Current": 120]
        )
        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var entered = false
        }
        let flag = Flag()
        client.burstRunner = { node, target, _ in
            flag.lock.withLock { flag.entered = true }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return BurstProbeResult(
                sample: DownloadSample(bytes: 1_000_000, totalDuration: 0.2, steadyDuration: 0.1, bytesPerSecond: 10_000_000),
                route: RouteVerification(host: target.host, chains: [node, "PROXY"], rule: "MATCH")
            )
        }

        let model = AppModel(client: client, userDefaults: makeIsolatedDefaults())
        await model.refresh()
        model.startSmartTestTask(singleTarget: "HK-01")

        for _ in 0..<40 {
            if flag.lock.withLock({ flag.entered }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(flag.lock.withLock { flag.entered })

        let restorer = model.makeTerminationRestorer()
        #expect(restorer != nil)
        restorer?()
        #expect(client.currentSelections["PROXY"] == "US-Current")
        #expect(client.syncRestored.last?.node == "US-Current")
    }
}
