import Combine
import Foundation

public enum ConfirmationAction: Equatable {
    case smartTest
    case singleNodeTest(String)
    case switchNode(String)
}

public struct UndoSwitchState: Equatable, Sendable {
    public let groupName: String
    public let previousNode: String
    public let activeNode: String
    public let switchedAt: Date
}

@MainActor
public final class AppModel: ObservableObject {
    @Published public var coreVersion = "未连接"
    @Published public var coreMode = "rule"
    @Published public var controllerDescription = ""
    @Published public var directRuleWarning: String?
    @Published public var isConnected = false
    @Published public var isLoading = false
    @Published public var isTesting = false
    @Published public var progress = 0.0
    @Published public var statusText = "正在连接 Clash Verge…"
    @Published public var liveSpeedMBps: Double?
    @Published public var groups: [ProxyGroup] = []
    @Published public var nodes: [NodeResult] = []
    @Published public var activeGroupName = ""
    @Published public var proxyAddress = ""
    @Published public var lastTestedAt: Date?
    @Published public var undoSwitchState: UndoSwitchState?

    @Published public var scenarioProfile: ScenarioProfile = .streaming {
        didSet { savePreferences() }
    }
    @Published public var candidateLimit: Int = 12 {
        didSet { savePreferences() }
    }
    @Published public var testScope: TestScope = .topByLatency {
        didSet { savePreferences() }
    }
    @Published public var includeCurrentNodeBaseline: Bool = true {
        didSet { savePreferences() }
    }
    @Published public var sortMode: SortMode = .scenarioScore {
        didSet { savePreferences() }
    }
    @Published public var settings: ControllerSettings = ControllerSettings() {
        didSet { saveSettings() }
    }
    @Published public var searchText = ""
    @Published public var showConfirmation = false
    @Published public var confirmationAction: ConfirmationAction?
    @Published public var showError = false
    @Published public var errorMessage = ""

    private let client: MihomoControlling
    private let defaults: UserDefaults
    private var lastSnapshot: CoreSnapshot?
    private var stopRequested = false
    private var activeTask: Task<Void, Never>?
    private var pendingRestorations: [(group: String, originalNode: String)] = []

    private enum Keys {
        static let prefSchemaVersion = "cns.prefSchemaVersion"
        static let scenarioProfile = "cns.scenarioProfile"
        static let candidateLimit = "cns.candidateLimit"
        static let testScope = "cns.testScope"
        static let includeBaseline = "cns.includeBaseline"
        static let sortMode = "cns.sortMode"
        static let activeGroupName = "cns.activeGroupName"
        static let settings = "cns.controllerSettings"
        static let cachedResultsPrefix = "cns.cachedResults.v3."
    }

    public init(
        client: MihomoControlling = MihomoClient(),
        userDefaults: UserDefaults = .standard
    ) {
        self.client = client
        self.defaults = userDefaults
        loadPreferences()
    }

    public var activeGroup: ProxyGroup? {
        groups.first(where: { $0.name == activeGroupName })
    }

    public var currentNodeName: String {
        activeGroup?.current ?? ""
    }

    public var latencyTested: Bool {
        nodes.contains { $0.latencyStatus != .untested || !$0.serviceProbes.isEmpty }
    }

    public var availableCount: Int {
        nodes.filter(\.isAvailable).count
    }

    public var testedSpeedCount: Int {
        nodes.filter(\.hasVerifiedThroughput).count
    }

    /// Strictly recommends ONLY nodes that have verified data-plane throughput (`hasVerifiedThroughput == true`).
    /// Never recommends latency-only nodes.
    public var bestNode: NodeResult? {
        let verifiedPool = nodes.filter(\.hasVerifiedThroughput)
        guard !verifiedPool.isEmpty else { return nil }
        return verifiedPool.max { lhs, rhs in
            compareScenarioPriority(lhs: lhs, rhs: rhs) == .orderedAscending
        }
    }

    /// Highest Stage-0 connectivity candidate (unlock + target service RTT), used only as informational hint before download testing.
    public var bestStage0Candidate: NodeResult? {
        let alive = nodes.filter { $0.isAvailable && !$0.isTimedOut && $0.routeVerified != false }
        guard !alive.isEmpty else { return nil }
        return alive.max { lhs, rhs in
            let lp = ScenarioScorer.stage0TriagePriority(lhs, profile: scenarioProfile)
            let rp = ScenarioScorer.stage0TriagePriority(rhs, profile: scenarioProfile)
            if abs(lp - rp) > 0.01 { return lp < rp }
            return (lhs.delayMs ?? .infinity) > (rhs.delayMs ?? .infinity)
        }
    }

    public var currentBaselineNode: NodeResult? {
        guard !currentNodeName.isEmpty else { return nil }
        return nodes.first(where: {
            $0.name == currentNodeName && $0.hasVerifiedThroughput
        })
    }

    public var medianLatency: Double? {
        let values = nodes.compactMap(\.effectiveResponseMs).filter { $0 > 0 }.sorted()
        guard !values.isEmpty else { return nil }
        let middle = values.count / 2
        if values.count.isMultiple(of: 2) {
            return (values[middle - 1] + values[middle]) / 2
        }
        return values[middle]
    }

    private var previewEligibleCandidates: [NodeResult] {
        let scopePool: [NodeResult]
        switch testScope {
        case .topByLatency, .allAvailable:
            scopePool = nodes
        case .filteredTop:
            scopePool = nodes.filter { matchesSearch($0) }
        }

        let nonSkipped = scopePool.filter {
            !settings.multiplierThreshold.shouldSkipAutoDownload(for: $0.metadata.multiplier)
        }

        let count: Int
        switch testScope {
        case .topByLatency:
            count = min(nonSkipped.count, candidateLimit)
        case .filteredTop, .allAvailable:
            count = nonSkipped.count
        }
        var chosen = Array(nonSkipped.prefix(count))
        if includeCurrentNodeBaseline,
           !currentNodeName.isEmpty,
           !chosen.contains(where: { $0.name == currentNodeName }),
           let current = nonSkipped.first(where: { $0.name == currentNodeName }) {
            chosen.append(current)
        }
        return chosen
    }

    public var previewCandidateCount: Int {
        previewEligibleCandidates.count
    }

    public var protectedHighMultiplierCount: Int {
        nodes.filter {
            settings.multiplierThreshold.shouldSkipAutoDownload(for: $0.metadata.multiplier)
        }.count
    }

    public var estimatedMaxTrafficMB: Int {
        if case .singleNodeTest(let name) = confirmationAction,
           let node = nodes.first(where: { $0.name == name }) {
            if settings.multiplierThreshold.shouldSkipAutoDownload(for: node.metadata.multiplier) {
                return 8
            }
            return scenarioProfile.estimatedPerNodePhysicalMB
        }
        let candidates = previewEligibleCandidates
        guard !candidates.isEmpty else { return 0 }
        let finalists = min(4, candidates.count)
        switch scenarioProfile {
        case .streaming:
            return candidates.count * 18 + finalists * 24
        case .aiProductivity:
            return candidates.count * 14 + finalists * 14
        case .realtime:
            return candidates.count * 15 + finalists * 18
        }
    }

    public var estimatedBilledTrafficMB: Int {
        if case .singleNodeTest(let name) = confirmationAction,
           let node = nodes.first(where: { $0.name == name }) {
            let physical = settings.multiplierThreshold.shouldSkipAutoDownload(for: node.metadata.multiplier)
                ? 8.0
                : Double(scenarioProfile.estimatedPerNodePhysicalMB)
            return Int((physical * node.metadata.multiplier).rounded(.up))
        }
        let candidates = previewEligibleCandidates
        guard !candidates.isEmpty else { return 0 }
        let avgMultiplier = candidates.map(\.metadata.multiplier).reduce(0, +) / Double(candidates.count)
        return Int((Double(estimatedMaxTrafficMB) * max(1.0, avgMultiplier)).rounded(.up))
    }

    private func matchesSearch(_ node: NodeResult) -> Bool {
        guard !searchText.isEmpty else { return true }
        return node.name.localizedCaseInsensitiveContains(searchText)
            || (node.metadata.regionCode?.localizedCaseInsensitiveContains(searchText) == true)
    }

    public var filteredNodes: [NodeResult] {
        let filtered = nodes.filter { matchesSearch($0) }
        switch sortMode {
        case .scenarioScore:
            return filtered.sorted { lhs, rhs in
                compareScenarioPriority(lhs: lhs, rhs: rhs) == .orderedDescending
            }
        case .speed:
            return filtered.sorted { lhs, rhs in
                let ls = lhs.sustainedSpeed ?? -1
                let rs = rhs.sustainedSpeed ?? -1
                if abs(ls - rs) > 0.01 { return ls > rs }
                let lp = lhs.parallelSpeed ?? -1
                let rp = rhs.parallelSpeed ?? -1
                if abs(lp - rp) > 0.01 { return lp > rp }
                return (lhs.effectiveResponseMs ?? lhs.delayMs ?? .infinity) < (rhs.effectiveResponseMs ?? rhs.delayMs ?? .infinity)
            }
        case .latency:
            return filtered.sorted { lhs, rhs in
                if lhs.isTimedOut != rhs.isTimedOut {
                    return !lhs.isTimedOut
                }
                let lr = lhs.effectiveResponseMs ?? .infinity
                let rr = rhs.effectiveResponseMs ?? .infinity
                if lr != rr {
                    return lr < rr
                }
                let ld = lhs.delayMs ?? .infinity
                let rd = rhs.delayMs ?? .infinity
                if ld != rd {
                    return ld < rd
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        case .stability:
            return filtered.sorted { lhs, rhs in
                if lhs.isQualifiedForStabilitySort != rhs.isQualifiedForStabilitySort {
                    return lhs.isQualifiedForStabilitySort
                }
                if lhs.isQualifiedForStabilitySort && rhs.isQualifiedForStabilitySort {
                    let lb = lhs.bufferbloatDeltaMs ?? 45.0
                    let rb = rhs.bufferbloatDeltaMs ?? 45.0
                    let lcv = (lhs.sparklineCV ?? 0.20) * 100.0
                    let rcv = (rhs.sparklineCV ?? 0.20) * 100.0
                    let ls = lcv + lb * 0.16
                    let rs = rcv + rb * 0.16
                    if abs(ls - rs) > 0.5 { return ls < rs }
                    return (lhs.sustainedSpeed ?? 0) > (rhs.sustainedSpeed ?? 0)
                }
                return (lhs.sustainedSpeed ?? -1) > (rhs.sustainedSpeed ?? -1)
            }
        }
    }

    private func compareScenarioPriority(lhs: NodeResult, rhs: NodeResult) -> ComparisonResult {
        // 1. Nodes with verified data-plane throughput ALWAYS rank above unverified latency-only nodes.
        if lhs.hasVerifiedThroughput != rhs.hasVerifiedThroughput {
            return lhs.hasVerifiedThroughput ? .orderedDescending : .orderedAscending
        }

        let ls = lhs.score(for: scenarioProfile)
        let rs = rhs.score(for: scenarioProfile)

        if let ls, let rs {
            // In streaming mode, if verified scores are within 2 points, prefer low-multiplier economy nodes.
            if scenarioProfile == .streaming, ls > 0, rs > 0, abs(ls - rs) <= 2 {
                if lhs.metadata.isLowMultiplier != rhs.metadata.isLowMultiplier {
                    return lhs.metadata.isLowMultiplier ? .orderedDescending : .orderedAscending
                }
            }
            if ls != rs {
                return ls < rs ? .orderedAscending : .orderedDescending
            }
            let lSpeed = lhs.sustainedSpeed ?? -1
            let rSpeed = rhs.sustainedSpeed ?? -1
            if abs(lSpeed - rSpeed) > 0.05 {
                return lSpeed < rSpeed ? .orderedAscending : .orderedDescending
            }
            let lResp = lhs.effectiveResponseMs ?? .infinity
            let rResp = rhs.effectiveResponseMs ?? .infinity
            if lResp != rResp {
                return lResp > rResp ? .orderedAscending : .orderedDescending
            }
        }

        // 2. Among untested / Stage-0-only nodes, rank by service unlock & service probe RTT before failed/timed-out nodes.
        let lFailed = (lhs.routeVerified == false || lhs.isTimedOut || lhs.errorMessage != nil)
        let rFailed = (rhs.routeVerified == false || rhs.isTimedOut || rhs.errorMessage != nil)
        if lFailed != rFailed {
            return lFailed ? .orderedAscending : .orderedDescending
        }

        let lTriage = ScenarioScorer.stage0TriagePriority(lhs, profile: scenarioProfile)
        let rTriage = ScenarioScorer.stage0TriagePriority(rhs, profile: scenarioProfile)
        if abs(lTriage - rTriage) > 0.05 {
            return lTriage < rTriage ? .orderedAscending : .orderedDescending
        }

        let lDelay = lhs.delayMs ?? .infinity
        let rDelay = rhs.delayMs ?? .infinity
        if lDelay != rDelay {
            return lDelay > rDelay ? .orderedAscending : .orderedDescending
        }
        return rhs.name.localizedCaseInsensitiveCompare(lhs.name)
    }

    public var confirmationTitle: String {
        switch confirmationAction {
        case .smartTest:
            return "开始「\(scenarioProfile.shortTitle)」真实带宽与首包评测？"
        case .singleNodeTest(let name):
            return "单独实测「\(name)」？"
        case .switchNode:
            return "确认切换节点？"
        case nil:
            return "请确认操作"
        }
    }

    public var confirmationButtonTitle: String {
        switch confirmationAction {
        case .smartTest, .singleNodeTest: return "开始实测"
        case .switchNode: return "确认切换"
        case nil: return "确定"
        }
    }

    public var confirmationMessage: String {
        switch confirmationAction {
        case .smartTest:
            let skippedNote = protectedHighMultiplierCount > 0
                ? "\n• 已自动保护跳过 \(protectedHighMultiplierCount) 个高倍率节点的下载阶段"
                : ""
            return """
            将对 \(previewCandidateCount) 个候选节点执行「\(scenarioProfile.rawValue)」真实数据面评测：
            • 测前自动自检分流链路（若测速源被直连将自动切换备用国际源）
            • 逐节点测量 3.3s 稳态吞吐、真实 HTTPS 首包时间 (TTFB) 与突发掉速
            • 对前 4 名决赛节点加测 4 路并发与满载抗膨胀\(skippedNote)

            预计物理流量最多约 \(estimatedMaxTrafficMB) MB（折算倍率计费约 \(estimatedBilledTrafficMB) MB），完成后自动恢复原节点。
            """
        case .singleNodeTest(let name):
            if let node = nodes.first(where: { $0.name == name }),
               settings.multiplierThreshold.shouldSkipAutoDownload(for: node.metadata.multiplier) {
                let billed = Int((8.0 * node.metadata.multiplier).rounded(.up))
                return "「\(name)」识别为 \(node.metadata.formattedMultiplierText) 高倍率节点，已启用 8 MB 封顶保护：物理下载最多 8 MB × \(node.metadata.formattedMultiplierText) ≈ 预计扣除订阅流量 \(billed) MB。完成后自动恢复原节点。"
            }
            return "将临时切换到「\(name)」测量真实 HTTPS 首包响应、持续稳态带宽与并发抗膨胀（预计最多约 \(estimatedBilledTrafficMB) MB 计费流量），完成后自动恢复原节点。"
        case .switchNode(let name):
            return "将把当前出站组 \(activeGroupName) 切换到「\(name)」。"
        case nil:
            return ""
        }
    }

    public func refresh() async {
        guard !isLoading, !isTesting else { return }
        isLoading = true
        statusText = "正在读取 Clash 节点与策略拓扑…"
        defer { isLoading = false }

        do {
            let snapshot = try await client.fetchSnapshot(settings: settings)
            lastSnapshot = snapshot

            let savedGroup = defaults.string(forKey: Keys.activeGroupName)
            let avoidGlobalInRule = (snapshot.coreMode == "rule" && snapshot.activeGroupName != "GLOBAL")
            let chosenGroup: String
            if !activeGroupName.isEmpty,
               !(avoidGlobalInRule && activeGroupName == "GLOBAL"),
               snapshot.groups.contains(where: { $0.name == activeGroupName }) {
                chosenGroup = activeGroupName
            } else if let savedGroup,
                      !(avoidGlobalInRule && savedGroup == "GLOBAL"),
                      snapshot.groups.contains(where: { $0.name == savedGroup }) {
                chosenGroup = savedGroup
            } else {
                chosenGroup = snapshot.activeGroupName
            }

            groups = snapshot.groups
            proxyAddress = snapshot.proxyAddress
            coreVersion = snapshot.version
            coreMode = snapshot.coreMode
            controllerDescription = snapshot.controllerDescription
            if snapshot.coreMode == "rule" && chosenGroup == "GLOBAL" {
                directRuleWarning = "当前处于 RULE 模式，修改 GLOBAL 分组不会影响实际代理流量；请先切换为实际生效的代理分组，或在 Clash 中切为 Global 模式。"
            } else {
                directRuleWarning = snapshot.directRuleWarning
            }
            isConnected = true

            applyGroupSelection(chosenGroup, from: snapshot)

            if let warning = directRuleWarning {
                statusText = warning
            } else {
                let highMultText = protectedHighMultiplierCount > 0 ? " · 已保护 \(protectedHighMultiplierCount) 个高倍节点" : ""
                statusText = "已连接 · \(nodes.count) 个节点 · 分组 \(chosenGroup)\(highMultText)"
            }
        } catch {
            isConnected = false
            coreVersion = "未连接"
            statusText = "无法连接 Clash Verge / Mihomo"
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    public func selectGroup(_ groupName: String) {
        guard !isLoading, !isTesting, groupName != activeGroupName, let snapshot = lastSnapshot else { return }
        guard snapshot.groups.contains(where: { $0.name == groupName }) else { return }
        undoSwitchState = nil
        applyGroupSelection(groupName, from: snapshot)
        if coreMode == "rule" && groupName == "GLOBAL" {
            directRuleWarning = "当前处于 RULE 模式，修改 GLOBAL 分组不会影响实际代理流量；请切换为实际生效的代理分组，或在 Clash 中切为 Global 模式。"
        } else {
            directRuleWarning = snapshot.directRuleWarning
        }
        if let group = activeGroup, group.leafCount == 0 && !group.subGroupNames.isEmpty {
            statusText = "分组「\(groupName)」仅包含子策略组（\(group.subGroupNames.joined(separator: "、"))），请切换至包含具体节点的分组"
        } else {
            statusText = "已切换分组：\(groupName) · \(nodes.count) 个节点"
        }
    }

    /// Starts benchmark directly unless estimated billed quota > 380 MB or user explicitly enabled always-confirm.
    public func triggerSmartTest() {
        guard isConnected, !nodes.isEmpty else {
            errorMessage = "当前分组没有可测速的节点，请先连接或切换到包含具体节点的分组"
            showError = true
            return
        }
        confirmationAction = .smartTest
        if settings.alwaysConfirmBeforeBatchTest || estimatedBilledTrafficMB > 380 {
            showConfirmation = true
        } else {
            showConfirmation = false
            startSmartTestTask(singleTarget: nil)
        }
    }

    public func askForSmartTest() {
        guard isConnected, !nodes.isEmpty else {
            errorMessage = "当前分组没有可测速的节点，请先连接或切换到包含具体节点的分组"
            showError = true
            return
        }
        confirmationAction = .smartTest
        showConfirmation = true
    }

    public func triggerSingleNodeTest(_ nodeName: String) {
        guard isConnected, !isLoading, !isTesting else { return }
        if let node = nodes.first(where: { $0.name == nodeName }),
           settings.multiplierThreshold.shouldSkipAutoDownload(for: node.metadata.multiplier) {
            confirmationAction = .singleNodeTest(nodeName)
            showConfirmation = true
        } else {
            startSmartTestTask(singleTarget: nodeName)
        }
    }

    public func askForSingleNodeTest(_ nodeName: String) {
        guard isConnected, !isLoading, !isTesting else { return }
        confirmationAction = .singleNodeTest(nodeName)
        showConfirmation = true
    }

    public func switchNodeInstant(_ nodeName: String) {
        guard !isLoading, !isTesting, nodeName != currentNodeName else { return }
        let previous = currentNodeName
        let groupName = activeGroupName
        Task {
            let ok = await switchNode(nodeName)
            if ok, !previous.isEmpty {
                undoSwitchState = UndoSwitchState(
                    groupName: groupName,
                    previousNode: previous,
                    activeNode: nodeName,
                    switchedAt: Date()
                )
            }
        }
    }

    public func undoLastSwitch() {
        guard let undo = undoSwitchState, !isLoading, !isTesting else { return }
        let targetGroup = undo.groupName
        let targetNode = undo.previousNode
        undoSwitchState = nil
        Task {
            if targetGroup == activeGroupName {
                _ = await switchNode(targetNode)
                statusText = "已撤销切换，恢复为 \(targetNode)"
            } else {
                do {
                    try await client.selectNode(targetNode, in: targetGroup, settings: settings)
                    if let idx = groups.firstIndex(where: { $0.name == targetGroup }) {
                        groups[idx].current = targetNode
                    }
                    statusText = "已恢复 \(targetGroup) 为 \(targetNode)"
                } catch {
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
    }

    public func dismissUndoBanner() {
        undoSwitchState = nil
    }

    public func askToSwitch(_ nodeName: String) {
        confirmationAction = .switchNode(nodeName)
        showConfirmation = true
    }

    public func confirmAction() {
        let action = confirmationAction
        showConfirmation = false
        switch action {
        case .smartTest:
            startSmartTestTask(singleTarget: nil)
        case .singleNodeTest(let name):
            startSmartTestTask(singleTarget: name)
        case .switchNode(let name):
            switchNodeInstant(name)
        case nil:
            break
        }
    }

    public func startLatencyOnlyTask() {
        guard !isLoading, !isTesting else { return }
        stopRequested = false
        activeTask = Task {
            await runLatencyOnly()
        }
    }

    public func startSmartTestTask(singleTarget: String?) {
        guard !isLoading, !isTesting else { return }
        stopRequested = false
        activeTask = Task {
            await runSmartTest(singleTargetNode: singleTarget)
        }
    }

    /// Zero-switch connectivity & service unlock sweep (does NOT assign overall recommendation scores without throughput).
    public func runLatencyOnly() async {
        guard !isLoading, !isTesting, let group = activeGroup else { return }
        isLoading = true
        statusText = "零切流初筛：正在并发探测 \(nodes.count) 个节点的连通性与「\(scenarioProfile.shortTitle)」服务真解锁…"
        defer {
            isLoading = false
            activeTask = nil
        }

        do {
            let delays = try await client.testAllDelays(in: group.name, settings: settings)
            applyAllDelays(delays)

            // Sample up to 20 responsive nodes stratified across all regions for service unlock & real service RTT!
            let aliveNodes = nodes.filter(\.isAvailable)
            let diverseTargets = BenchmarkRunner.stratifiedSample(from: aliveNodes, limit: 20) { node in
                -(node.delayMs ?? 9999.0)
            }.map(\.name)

            if !diverseTargets.isEmpty {
                try await BenchmarkRunner.runStage0Probes(
                    nodeNames: diverseTargets,
                    profile: scenarioProfile,
                    initialDelays: delays,
                    client: client,
                    settings: settings
                ) { [weak self] outcome in
                    Task { @MainActor [weak self] in
                        self?.applyStage0Outcome(outcome)
                    }
                }
            }

            saveResultsCache(for: group.name)
            let topHint = bestStage0Candidate.map { " · 解锁响应最快：\($0.name)" } ?? ""
            statusText = "连通与解锁初筛完成（可用 \(availableCount)/\(nodes.count)\(topHint)）· 点击「开始测速」实测真实带宽"
        } catch is CancellationError {
            statusText = "已取消连通初筛"
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            statusText = "连通与解锁探测失败"
        }
    }

    public func runSmartTest(singleTargetNode: String? = nil) async {
        guard !isLoading, !isTesting, let group = activeGroup else { return }

        let configuredTarget: SpeedTarget
        do {
            configuredTarget = try SpeedTarget.resolve(preset: settings.speedPreset, customURL: settings.customSpeedURL)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return
        }

        if coreMode == "direct" {
            errorMessage = "当前 Clash 处于 Direct（直连）模式，测速请求不会经过代理节点。请先切换为 Rule 或 Global 模式并刷新。"
            showError = true
            return
        }

        if coreMode == "rule" && group.name == "GLOBAL" {
            errorMessage = "当前 Clash 处于 RULE 模式，切换 GLOBAL 分组里的节点不会改变实际出站路由。\n\n请在左上角切换为你实际使用的代理分组（如节点选择/Proxy），或者先把 Clash 切换为 Global 模式后再测速。"
            showError = true
            return
        }

        isTesting = true
        stopRequested = false
        progress = 0.02
        liveSpeedMBps = nil
        undoSwitchState = nil

        defer {
            isTesting = false
            progress = 0
            liveSpeedMBps = nil
            pendingRestorations = []
            activeTask = nil
        }

        var stopMessage: String?
        let profile = scenarioProfile

        do {
            let originalSelectedInActiveGroup = try await client.currentSelection(group: group.name, settings: settings)
            updateGroupSelection(originalSelectedInActiveGroup, in: group.name)

            // MARK: Pre-flight Route & Carrier Group Self-Check
            statusText = "测前链路自检：正在核对分流规则与实际代理出口…"
            let preflight = try await prepareEffectiveTargetAndCarrier(
                requestedTarget: configuredTarget,
                selectedGroup: group,
                originalInSelectedGroup: originalSelectedInActiveGroup
            )
            let effectiveTarget = preflight.target
            let driverGroupName = preflight.driverGroupName
            var expectedDriverSelection = preflight.initialDriverSelection
            pendingRestorations = preflight.restorations

            // MARK: Stage 0 — Alive + Diverse Region Service Unlock Triage
            let downloadCandidates: [NodeResult]
            var singleHighMultiplierLightCap = false

            if let singleTargetNode {
                guard let single = nodes.first(where: { $0.name == singleTargetNode }) else {
                    await restoreAllPendingGroupsAsync()
                    statusText = "找不到目标节点 \(singleTargetNode)"
                    return
                }
                if let allowedMembers = preflight.allowedDriverMembers, !allowedMembers.contains(singleTargetNode) {
                    await restoreAllPendingGroupsAsync()
                    errorMessage = "当前测速源流量经过主分组「\(driverGroupName)」，但该主分组不包含节点「\(singleTargetNode)」。请先在 Clash 中将主分组指向「\(group.name)」后再测速。"
                    showError = true
                    return
                }
                resetSpeedFields(for: singleTargetNode)
                singleHighMultiplierLightCap = settings.multiplierThreshold.shouldSkipAutoDownload(for: single.metadata.multiplier)

                statusText = "Stage 0：探测 \(singleTargetNode) 服务解锁与响应耗时…"
                try await BenchmarkRunner.runStage0Probes(
                    nodeNames: [singleTargetNode],
                    profile: profile,
                    client: client,
                    settings: settings
                ) { [weak self] outcome in
                    Task { @MainActor [weak self] in
                        self?.applyStage0Outcome(outcome)
                    }
                }
                progress = 0.16
                downloadCandidates = [nodes.first(where: { $0.name == singleTargetNode }) ?? single]
            } else {
                statusText = "Stage 0：并发筛查 \(nodes.count) 个节点基础连通性…"
                let delays = try await client.testAllDelays(in: group.name, settings: settings)
                let resetAll = (testScope != .filteredTop || searchText.isEmpty)
                applyAllDelays(delays, resetSpeedFields: resetAll)
                progress = 0.10

                let prePool = selectPreStage0Pool(
                    originalNode: originalSelectedInActiveGroup,
                    allowedNames: preflight.allowedDriverMembers
                )
                guard !prePool.isEmpty else {
                    await restoreAllPendingGroupsAsync()
                    statusText = "没有找到可用节点，请检查订阅、筛选条件或网络"
                    return
                }

                statusText = "Stage 0：跨地区并发验证 \(prePool.count) 个候选节点的「\(profile.shortTitle)」真解锁与响应…"
                var completedStage0 = 0
                let totalPre = prePool.count
                try await BenchmarkRunner.runStage0Probes(
                    nodeNames: prePool.map(\.name),
                    profile: profile,
                    initialDelays: delays,
                    client: client,
                    settings: settings
                ) { [weak self] outcome in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.applyStage0Outcome(outcome)
                        completedStage0 += 1
                        self.progress = 0.10 + 0.16 * (Double(completedStage0) / Double(max(1, totalPre)))
                    }
                }

                downloadCandidates = selectDownloadCandidates(
                    originalNode: originalSelectedInActiveGroup,
                    allowedNames: preflight.allowedDriverMembers
                )
                if downloadCandidates.isEmpty {
                    await restoreAllPendingGroupsAsync()
                    let now = Date()
                    lastTestedAt = now
                    saveResultsCache(for: group.name, testedAt: now)
                    statusText = "连通探测完成 · 候选节点均为高倍率已自动保护跳过下载，可点击行右侧单测"
                    return
                }
            }

            // If pre-flight bridged an outer parent group -> selectedGroup, apply that bridge right before Stage 1 begins.
            if let bridge = preflight.parentBridge {
                try await client.selectNode(bridge.targetSubGroup, in: bridge.parentGroup, settings: settings)
                updateGroupSelection(bridge.targetSubGroup, in: bridge.parentGroup)
                try await Task.sleep(nanoseconds: 180_000_000)
            }

            // MARK: Stage 1 — Sustained 3.3s Single-Stream Benchmark + Zero-Race Route Verification
            var stage1Survivors: [(name: String, sample: DownloadSample)] = []
            var firstStage1Error: String?
            var failedCandidateCount = 0
            let stage1Span = singleHighMultiplierLightCap ? 0.72 : 0.46

            for (index, candidate) in downloadCandidates.enumerated() {
                if stopRequested || Task.isCancelled { break }

                let observedBefore = try await client.currentSelection(group: driverGroupName, settings: settings)
                if observedBefore != expectedDriverSelection {
                    stopRequested = true
                    stopMessage = "检测到你在 Clash 中手动切换了节点，已停止测速并保留你的选择"
                    updateGroupSelection(observedBefore, in: driverGroupName)
                    pendingRestorations.removeAll { $0.group == driverGroupName }
                    break
                }

                progress = 0.26 + stage1Span * (Double(index) / Double(downloadCandidates.count))
                statusText = "稳态带宽与首包实测 (\(index + 1)/\(downloadCandidates.count)) · \(candidate.name)"

                do {
                    if candidate.name != expectedDriverSelection {
                        try await client.selectNode(candidate.name, in: driverGroupName, settings: settings)
                        expectedDriverSelection = candidate.name
                        updateGroupSelection(candidate.name, in: driverGroupName)
                        try await Task.sleep(nanoseconds: 180_000_000)
                    }

                    let confirmed = try await client.currentSelection(group: driverGroupName, settings: settings)
                    guard confirmed == candidate.name else {
                        throw MihomoError.invalidResponse("切换节点后，Mihomo 当前生效选择与目标不一致")
                    }

                    let transferDuration = singleHighMultiplierLightCap ? 2.0 : 3.3
                    let transferMaxBytes = singleHighMultiplierLightCap ? 8_000_000 : 36_000_000

                    let burst = try await client.fastBurstTest(
                        nodeName: candidate.name,
                        throughProxy: proxyAddress,
                        target: effectiveTarget,
                        durationSeconds: transferDuration,
                        maxBytes: transferMaxBytes,
                        settings: settings
                    ) { [weak self] bytesPerSec in
                        Task { @MainActor [weak self] in
                            guard let self, self.isTesting else { return }
                            self.liveSpeedMBps = bytesPerSec.map { $0 / 1_000_000 }
                            let rateSuffix = bytesPerSec.map { String(format: " · %.1f MB/s", $0 / 1_000_000) } ?? ""
                            self.statusText = "稳态带宽与首包实测 (\(index + 1)/\(downloadCandidates.count)) · \(candidate.name)\(rateSuffix)"
                        }
                    }

                    let observedAfter = try await client.currentSelection(group: driverGroupName, settings: settings)
                    guard observedAfter == candidate.name else {
                        stopRequested = true
                        stopMessage = "测速期间检测到外部切换节点，已丢弃当前污染样本并保留你的选择"
                        updateGroupSelection(observedAfter, in: driverGroupName)
                        updateNode(candidate.name) {
                            $0.errorMessage = "测速期间检测到外部切节点，已放弃记录"
                        }
                        pendingRestorations.removeAll { $0.group == driverGroupName }
                        break
                    }

                    updateNode(candidate.name) {
                        $0.routeVerified = true
                        $0.routeDescription = burst.route.chains.joined(separator: " → ")
                        $0.routeRule = burst.route.rule
                        $0.pilotSpeed = burst.sample.megabytesPerSecond
                        $0.speedSamples = [burst.sample.megabytesPerSecond]
                        $0.ttfbMs = burst.sample.ttfbMs
                        $0.peakBurstSpeed = burst.sample.peakEarlyMBps
                        $0.tailSteadySpeed = burst.sample.tailSteadyMBps
                        $0.isBurstThrottled = burst.sample.isBurstThrottled
                        $0.throughputSparkline = burst.sample.sparklineMBps
                        $0.bytesDownloaded = burst.sample.bytes
                        $0.funnelStageReached = 1
                        $0.errorMessage = nil
                        if singleHighMultiplierLightCap {
                            $0.warningMessage = "已启用高倍率 8 MB 封顶保护测速"
                        } else if burst.sample.isBurstThrottled,
                                  let peak = burst.sample.peakEarlyMBps,
                                  let tail = burst.sample.tailSteadyMBps {
                            $0.warningMessage = String(format: "检测到突发限速掉速：前段峰值 %.1f MB/s，后段稳态掉至 %.1f MB/s", peak, tail)
                        } else {
                            $0.warningMessage = nil
                        }
                        $0.lastTestedAt = Date()
                    }
                    stage1Survivors.append((name: candidate.name, sample: burst.sample))
                } catch is CancellationError {
                    stopRequested = true
                    stopMessage = stopMessage ?? "已手动停止测速，正在恢复原节点"
                    break
                } catch {
                    failedCandidateCount += 1
                    if firstStage1Error == nil {
                        firstStage1Error = error.localizedDescription
                    }
                    updateNode(candidate.name) {
                        if case MihomoError.routeMismatch = error {
                            $0.routeVerified = false
                        } else if case MihomoError.routeNotVerified = error {
                            $0.routeVerified = false
                        }
                        $0.errorMessage = error.localizedDescription
                        $0.lastTestedAt = Date()
                    }
                }
                liveSpeedMBps = nil
            }

            // MARK: Stage 2 — Top-4 Finalists 4-Way Concurrency & Bufferbloat Pressure Test (All 3 Scenarios!)
            let shouldRunStage2 = !stopRequested
                && !Task.isCancelled
                && !singleHighMultiplierLightCap
                && !stage1Survivors.isEmpty

            if shouldRunStage2 {
                let finalists = pickStage2Finalists(
                    survivors: stage1Survivors,
                    originalNode: originalSelectedInActiveGroup,
                    isSingleTarget: singleTargetNode != nil
                )

                for (fIdx, finalist) in finalists.enumerated() {
                    if stopRequested || Task.isCancelled { break }

                    let observedBefore = try await client.currentSelection(group: driverGroupName, settings: settings)
                    if observedBefore != expectedDriverSelection {
                        stopRequested = true
                        stopMessage = "检测到你在 Clash 中手动切换了节点，已停止测速并保留你的选择"
                        updateGroupSelection(observedBefore, in: driverGroupName)
                        pendingRestorations.removeAll { $0.group == driverGroupName }
                        break
                    }

                    progress = 0.72 + 0.26 * (Double(fIdx) / Double(max(1, finalists.count)))
                    statusText = "决赛圈 4 路并发与满载抗膨胀 (\(fIdx + 1)/\(finalists.count)) · \(finalist.name)"

                    do {
                        if finalist.name != expectedDriverSelection {
                            try await client.selectNode(finalist.name, in: driverGroupName, settings: settings)
                            expectedDriverSelection = finalist.name
                            updateGroupSelection(finalist.name, in: driverGroupName)
                            try await Task.sleep(nanoseconds: 180_000_000)
                        }

                        let speed = try await client.adaptiveSpeedTest(
                            nodeName: finalist.name,
                            throughProxy: proxyAddress,
                            target: effectiveTarget,
                            pilotHint: finalist.sample,
                            profile: profile,
                            settings: settings
                        ) { [weak self] phase, bytesPerSec in
                            Task { @MainActor [weak self] in
                                guard let self, self.isTesting else { return }
                                self.liveSpeedMBps = bytesPerSec.map { $0 / 1_000_000 }
                                let rateSuffix = bytesPerSec.map { String(format: " · %.1f MB/s", $0 / 1_000_000) } ?? ""
                                self.statusText = "\(phase) (\(fIdx + 1)/\(finalists.count)) · \(finalist.name)\(rateSuffix)"
                            }
                        }

                        let postSpeedSelection = try await client.currentSelection(group: driverGroupName, settings: settings)
                        guard postSpeedSelection == finalist.name else {
                            stopRequested = true
                            stopMessage = "测速期间检测到外部切换节点，已丢弃当前污染样本并保留你的选择"
                            updateGroupSelection(postSpeedSelection, in: driverGroupName)
                            updateNode(finalist.name) {
                                $0.speedSamples = []
                                $0.parallelSpeed = nil
                                $0.pilotSpeed = nil
                                $0.errorMessage = "测速期间检测到外部切节点，已放弃记录"
                            }
                            pendingRestorations.removeAll { $0.group == driverGroupName }
                            break
                        }

                        updateNode(finalist.name) {
                            if !speed.sampleSpeeds.isEmpty {
                                $0.speedSamples = speed.sampleSpeeds
                            }
                            $0.parallelSpeed = speed.parallelSpeed
                            $0.loadedDelayMs = speed.loadedDelayMs
                            $0.adaptiveBytes = speed.adaptiveBytes
                            $0.bytesDownloaded += speed.totalBytes
                            if !speed.sparklineMBps.isEmpty {
                                $0.throughputSparkline = speed.sparklineMBps
                            }
                            $0.funnelStageReached = 2
                            if let pErr = speed.parallelError, $0.warningMessage == nil {
                                $0.warningMessage = pErr
                            }
                            $0.lastTestedAt = Date()
                        }
                    } catch is CancellationError {
                        stopRequested = true
                        stopMessage = stopMessage ?? "已手动停止测速，正在恢复原节点"
                        break
                    } catch {
                        updateNode(finalist.name) {
                            if $0.warningMessage == nil {
                                $0.warningMessage = "并发附加压测未完成：\(error.localizedDescription)"
                            }
                            $0.lastTestedAt = Date()
                        }
                    }
                    liveSpeedMBps = nil
                }
            }

            for candidate in downloadCandidates {
                updateNode(candidate.name) { node in
                    if node.hasVerifiedThroughput, let sc = node.score(for: profile) {
                        node.recordHistoricalScore(sc)
                    }
                }
            }

            if !pendingRestorations.isEmpty {
                let restoreOutcome = await restorePendingGroupsCheckingExternalChange(
                    driverGroup: driverGroupName,
                    expectedDriverCurrent: expectedDriverSelection
                )
                pendingRestorations = []
                switch restoreOutcome {
                case .restored:
                    break
                case .externalChange:
                    stopRequested = true
                    stopMessage = stopMessage ?? "检测到外部节点切换，已保留当前选择"
                case .failed(let message):
                    stopRequested = true
                    stopMessage = message
                }
            }

            progress = 1.0
            let now = Date()
            lastTestedAt = now
            saveResultsCache(for: group.name, testedAt: now)

            if stopRequested || Task.isCancelled {
                statusText = stopMessage ?? "测速已停止 · 已恢复原节点"
            } else if stage1Survivors.isEmpty {
                let reason = firstStage1Error ?? "测速流量未经过目标节点，请检查左上角所选分组是否为当前生效的出站组"
                statusText = "未能获取真实下载速度：\(reason)"
                errorMessage = "未能测出真实下载速度（已恢复原节点）。\n\n原因：\(reason)"
                showError = true
            } else if let singleTargetNode {
                let measured = nodes.first(where: { $0.name == singleTargetNode })?.sustainedSpeed.map { String(format: " · 稳态 %.1f MB/s", $0) } ?? ""
                statusText = "单节点实测完成 · \(singleTargetNode)\(measured) · 已恢复原节点"
            } else {
                let bestSummary = bestNode.flatMap { b in
                    let sp = b.sustainedSpeed.map { String(format: "%.1f MB/s", $0) } ?? ""
                    return b.score(for: profile).map { "推荐 \(b.name) (\($0)分 · \(sp))" }
                } ?? "实测通过 \(stage1Survivors.count) 个"
                let failNote = failedCandidateCount > 0 ? "（\(failedCandidateCount) 个异常已标出）" : ""
                statusText = "「\(profile.shortTitle)」实测完成 · \(bestSummary)\(failNote) · 已恢复原节点"
            }
        } catch is CancellationError {
            await restoreAllPendingGroupsAsync()
            statusText = stopMessage ?? "测速已取消 · 已恢复原节点"
        } catch {
            await restoreAllPendingGroupsAsync()
            errorMessage = error.localizedDescription
            showError = true
            statusText = "测速未完成：\(error.localizedDescription)"
        }
    }

    public func requestStop() {
        stopRequested = true
        statusText = "正在停止：立即中断传输并恢复原节点…"
        activeTask?.cancel()
    }

    public func makeTerminationRestorer() -> (@Sendable () -> Void)? {
        stopRequested = true
        activeTask?.cancel()
        guard !pendingRestorations.isEmpty else { return nil }
        let items = pendingRestorations.reversed()
        pendingRestorations = []
        let client = self.client
        let settings = self.settings
        return {
            for item in items {
                try? client.restoreNodeSync(item.originalNode, in: item.group, settings: settings)
            }
        }
    }

    @discardableResult
    public func switchNode(_ name: String) async -> Bool {
        guard let group = activeGroup else { return false }
        do {
            try await client.selectNode(name, in: group.name, settings: settings)
            updateGroupSelection(name, in: group.name)
            statusText = "已切换到 \(name)"
            return true
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
    }

    public func exportMarkdownReport() -> String {
        ReportExporter.makeMarkdownReport(
            activeGroupName: activeGroupName,
            currentNodeName: currentNodeName,
            coreVersion: coreVersion,
            coreMode: coreMode,
            profile: scenarioProfile,
            bestNode: bestNode,
            nodes: filteredNodes
        )
    }

    public func exportCSVReport() -> String {
        ReportExporter.makeCSVReport(
            profile: scenarioProfile,
            nodes: filteredNodes
        )
    }

    // MARK: - Pre-Flight Routing & Sub-Group Carrier Alignment

    private struct PreflightPlan {
        let target: SpeedTarget
        let driverGroupName: String
        let initialDriverSelection: String
        let parentBridge: (parentGroup: String, targetSubGroup: String)?
        let allowedDriverMembers: Set<String>?
        let restorations: [(group: String, originalNode: String)]
    }

    private func prepareEffectiveTargetAndCarrier(
        requestedTarget: SpeedTarget,
        selectedGroup: ProxyGroup,
        originalInSelectedGroup: String
    ) async throws -> PreflightPlan {
        var workingTarget = requestedTarget
        var observation = try await client.observeCurrentRoute(
            through: proxyAddress,
            target: workingTarget,
            settings: settings
        )

        // 1. Auto-fallback if current speed target is intercepted by a `DIRECT` or `REJECT` rule in RULE mode.
        if let obs = observation, obs.isDirectOrReject {
            var foundProxyTarget: (SpeedTarget, ActiveRouteObservation)?
            for candidateTarget in requestedTarget.fallbackCandidates {
                if let altObs = try await client.observeCurrentRoute(
                    through: proxyAddress,
                    target: candidateTarget,
                    settings: settings
                ), !altObs.isDirectOrReject {
                    foundProxyTarget = (candidateTarget, altObs)
                    break
                }
            }

            if let (altTarget, altObs) = foundProxyTarget {
                workingTarget = altTarget
                observation = altObs
                directRuleWarning = "当前规则（\(obs.rule)）将 \(requestedTarget.preset.rawValue) 直连，已自动切换至 \(altTarget.preset.rawValue) 测量真实代理速度。"
            } else {
                throw MihomoError.commandFailed(
                    "当前 Clash 分流规则（\(obs.rule)）将测速域名直接导向了 DIRECT/REJECT，未经过代理节点。请检查规则集或临时切换至 Global 模式。"
                )
            }
        }

        // 2. If route observation wasn't supported/needed or already passes through `selectedGroup`, drive `selectedGroup` directly.
        guard let obs = observation, !obs.chains.contains(selectedGroup.name) else {
            return PreflightPlan(
                target: workingTarget,
                driverGroupName: selectedGroup.name,
                initialDriverSelection: originalInSelectedGroup,
                parentBridge: nil,
                allowedDriverMembers: nil,
                restorations: [(group: selectedGroup.name, originalNode: originalInSelectedGroup)]
            )
        }

        // 3. `selectedGroup` is currently shadowed (e.g. outer group points to `自动选择`, or user selected a dedicated sub-group like `OpenAI`).
        // Find the outermost controllable `Selector` group on `workingTarget`'s active chain.
        let carrierGroup = obs.chains.reversed().compactMap { chainItem in
            groups.first(where: { $0.name == chainItem })
        }.first

        guard let carrier = carrierGroup else {
            throw MihomoError.commandFailed(
                "测速流量当前命中规则「\(obs.rule) → \(obs.chains.joined(separator: " → "))」，不受可手动切换的 Selector 策略组控制。"
            )
        }

        let carrierOriginal = try await client.currentSelection(group: carrier.name, settings: settings)
        updateGroupSelection(carrierOriginal, in: carrier.name)

        // Case 3A: Outer carrier group contains `selectedGroup` as a sub-group (e.g. `节点选择` -> `香港节点`).
        if carrier.members.contains(selectedGroup.name) {
            return PreflightPlan(
                target: workingTarget,
                driverGroupName: selectedGroup.name,
                initialDriverSelection: originalInSelectedGroup,
                parentBridge: (parentGroup: carrier.name, targetSubGroup: selectedGroup.name),
                allowedDriverMembers: nil,
                restorations: [
                    (group: carrier.name, originalNode: carrierOriginal),
                    (group: selectedGroup.name, originalNode: originalInSelectedGroup)
                ]
            )
        }

        // Case 3B: Dedicated sub-group (e.g. `OpenAI` / `流媒体`) whose leaf nodes also exist in `carrier` (`节点选择`).
        let carrierMemberSet = Set(carrier.members)
        let sharedLeaves = nodes.filter { carrierMemberSet.contains($0.name) }
        if !sharedLeaves.isEmpty {
            return PreflightPlan(
                target: workingTarget,
                driverGroupName: carrier.name,
                initialDriverSelection: carrierOriginal,
                parentBridge: nil,
                allowedDriverMembers: carrierMemberSet,
                restorations: [(group: carrier.name, originalNode: carrierOriginal)]
            )
        }

        throw MihomoError.commandFailed(
            "当前测速流量固定经过「\(carrier.name)」，与所选分组「\(selectedGroup.name)」无共同节点；请先切换到「\(carrier.name)」测速。"
        )
    }

    // MARK: - Stratified Funnel Selection Helpers

    private func applyStage0Outcome(_ outcome: Stage0NodeOutcome) {
        updateNode(outcome.nodeName) { node in
            if !outcome.latencySamples.isEmpty, let medianMs = outcome.medianDelayMs {
                node.latencySamples = outcome.latencySamples
                node.latencyStatus = .measured(medianMs)
            }
            node.probeLossRate = outcome.lossRate
            for (k, v) in outcome.serviceProbes {
                node.serviceProbes[k] = v
            }
            for (k, v) in outcome.serviceProbeDelays {
                node.serviceProbeDelays[k] = v
            }
        }
    }

    private func selectPreStage0Pool(
        originalNode: String,
        allowedNames: Set<String>?
    ) -> [NodeResult] {
        let available = nodes.filter {
            $0.isAvailable && (allowedNames?.contains($0.name) ?? true)
        }
        switch testScope {
        case .allAvailable:
            return available
        case .filteredTop:
            return available.filter { matchesSearch($0) }
        case .topByLatency:
            // Screen a broad stratified multi-region pool (2x candidateLimit, min 18) with zero switching!
            let stage0Cap = min(available.count, max(18, candidateLimit * 2))
            var pool = BenchmarkRunner.stratifiedSample(from: available, limit: stage0Cap) { node in
                let multBonus = settings.multiplierThreshold.shouldSkipAutoDownload(for: node.metadata.multiplier) ? -5000.0 : 0.0
                return multBonus - (node.delayMs ?? 9999.0)
            }
            if includeCurrentNodeBaseline,
               !originalNode.isEmpty,
               !pool.contains(where: { $0.name == originalNode }),
               let current = available.first(where: { $0.name == originalNode }) {
                pool.append(current)
            }
            return pool
        }
    }

    private func selectDownloadCandidates(
        originalNode: String,
        allowedNames: Set<String>?
    ) -> [NodeResult] {
        var eligible: [NodeResult] = []
        for idx in nodes.indices where nodes[idx].isAvailable {
            if let allowedNames, !allowedNames.contains(nodes[idx].name) {
                continue
            }
            let mult = nodes[idx].metadata.multiplier
            if settings.multiplierThreshold.shouldSkipAutoDownload(for: mult) {
                nodes[idx].skippedDownloadDueToMultiplier = true
            } else {
                nodes[idx].skippedDownloadDueToMultiplier = false
                eligible.append(nodes[idx])
            }
        }

        let profile = scenarioProfile
        var selected: [NodeResult]
        switch testScope {
        case .topByLatency:
            // Stratified region-bucket sampling ranked by real service unlock & service probe RTT!
            selected = BenchmarkRunner.stratifiedSample(from: eligible, limit: candidateLimit) { node in
                ScenarioScorer.stage0TriagePriority(node, profile: profile)
            }
        case .filteredTop:
            let filtered = eligible.filter { matchesSearch($0) }
            selected = filtered.sorted {
                ScenarioScorer.stage0TriagePriority($0, profile: profile) > ScenarioScorer.stage0TriagePriority($1, profile: profile)
            }
        case .allAvailable:
            selected = eligible.sorted {
                ScenarioScorer.stage0TriagePriority($0, profile: profile) > ScenarioScorer.stage0TriagePriority($1, profile: profile)
            }
        }

        if includeCurrentNodeBaseline,
           !originalNode.isEmpty,
           !selected.contains(where: { $0.name == originalNode }),
           let current = eligible.first(where: { $0.name == originalNode }) {
            selected.append(current)
        }
        return selected
    }

    private func pickStage2Finalists(
        survivors: [(name: String, sample: DownloadSample)],
        originalNode: String,
        isSingleTarget: Bool
    ) -> [(name: String, sample: DownloadSample)] {
        let cap = 4
        if isSingleTarget || survivors.count <= cap {
            return survivors
        }

        let sorted = survivors.sorted { lhs, rhs in
            let lNode = nodes.first(where: { $0.name == lhs.name })
            let rNode = nodes.first(where: { $0.name == rhs.name })
            let lScore = lNode?.score(for: scenarioProfile) ?? 0
            let rScore = rNode?.score(for: scenarioProfile) ?? 0
            if abs(lScore - rScore) >= 2 {
                return lScore > rScore
            }
            return lhs.sample.bytesPerSecond > rhs.sample.bytesPerSecond
        }

        var finalists = Array(sorted.prefix(cap))
        if includeCurrentNodeBaseline,
           !originalNode.isEmpty,
           !finalists.contains(where: { $0.name == originalNode }),
           let baseline = survivors.first(where: { $0.name == originalNode }) {
            finalists.append(baseline)
        }
        return finalists
    }

    // MARK: - Restoration Helpers

    private enum RestoreOutcome {
        case restored
        case externalChange
        case failed(String)
    }

    private func restorePendingGroupsCheckingExternalChange(
        driverGroup: String,
        expectedDriverCurrent: String
    ) async -> RestoreOutcome {
        let itemsToRestore = Array(pendingRestorations.reversed())
        let client = self.client
        let settings = self.settings

        do {
            let liveDriverCurrent = try await client.currentSelection(group: driverGroup, settings: settings)
            if liveDriverCurrent != expectedDriverCurrent {
                updateGroupSelection(liveDriverCurrent, in: driverGroup)
                // Restore any outer parent group that wasn't the manually changed group
                for item in itemsToRestore where item.group != driverGroup {
                    try? await client.selectNode(item.originalNode, in: item.group, settings: settings)
                    updateGroupSelection(item.originalNode, in: item.group)
                }
                return .externalChange
            }

            for item in itemsToRestore {
                let current = try await client.currentSelection(group: item.group, settings: settings)
                if current != item.originalNode {
                    try await client.selectNode(item.originalNode, in: item.group, settings: settings)
                }
                updateGroupSelection(item.originalNode, in: item.group)
            }

            try? await Task.sleep(nanoseconds: 140_000_000)
            for item in itemsToRestore {
                let verified = try await client.currentSelection(group: item.group, settings: settings)
                updateGroupSelection(verified, in: item.group)
                if verified != item.originalNode {
                    return .failed("无法确认分组「\(item.group)」已恢复为原节点，请在 Clash Verge 中检查")
                }
            }
            return .restored
        } catch {
            for item in itemsToRestore {
                try? await client.selectNode(item.originalNode, in: item.group, settings: settings)
                updateGroupSelection(item.originalNode, in: item.group)
            }
            return .failed("测速结束恢复原节点时出现异常，请在 Clash Verge 中核对当前选择")
        }
    }

    private func restoreAllPendingGroupsAsync() async {
        guard !pendingRestorations.isEmpty else { return }
        let items = Array(pendingRestorations.reversed())
        pendingRestorations = []
        for item in items {
            try? await client.selectNode(item.originalNode, in: item.group, settings: settings)
            updateGroupSelection(item.originalNode, in: item.group)
        }
    }

    private func applyGroupSelection(_ groupName: String, from snapshot: CoreSnapshot) {
        let isSameGroup = (activeGroupName == groupName)
        activeGroupName = groupName
        defaults.set(groupName, forKey: Keys.activeGroupName)

        let descriptors = snapshot.nodesByGroup[groupName] ?? []
        let cached = loadResultsCache(for: groupName)
        let currentByName = isSameGroup
            ? Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })
            : [:]

        nodes = descriptors.map { descriptor in
            var result = currentByName[descriptor.name]
                ?? cached.results[descriptor.name]
                ?? NodeResult(name: descriptor.name, type: descriptor.type)
            result.type = descriptor.type
            result.metadata = NodeMetadataParser.parse(name: descriptor.name)
            return result
        }
        lastTestedAt = cached.testedAt
    }

    private func applyAllDelays(_ delays: [String: Double], resetSpeedFields: Bool = false) {
        for index in nodes.indices {
            let name = nodes[index].name
            if let delay = delays[name], delay > 0 {
                nodes[index].latencyStatus = .measured(delay)
                nodes[index].latencySamples = [delay]
                nodes[index].probeLossRate = 0
            } else {
                nodes[index].latencyStatus = .timeout
                nodes[index].latencySamples = []
                nodes[index].probeLossRate = 1.0
            }
            if resetSpeedFields {
                nodes[index].pilotSpeed = nil
                nodes[index].speedSamples = []
                nodes[index].parallelSpeed = nil
                nodes[index].peakBurstSpeed = nil
                nodes[index].tailSteadySpeed = nil
                nodes[index].isBurstThrottled = false
                nodes[index].loadedDelayMs = nil
                nodes[index].ttfbMs = nil
                nodes[index].throughputSparkline = []
                nodes[index].serviceProbes = [:]
                nodes[index].serviceProbeDelays = [:]
                nodes[index].adaptiveBytes = nil
                nodes[index].bytesDownloaded = 0
                nodes[index].skippedDownloadDueToMultiplier = false
                nodes[index].funnelStageReached = 0
                nodes[index].routeVerified = nil
                nodes[index].routeDescription = nil
                nodes[index].routeRule = nil
                nodes[index].errorMessage = nil
                nodes[index].warningMessage = nil
            }
        }
    }

    private func resetSpeedFields(for nodeName: String) {
        updateNode(nodeName) {
            $0.pilotSpeed = nil
            $0.speedSamples = []
            $0.parallelSpeed = nil
            $0.peakBurstSpeed = nil
            $0.tailSteadySpeed = nil
            $0.isBurstThrottled = false
            $0.loadedDelayMs = nil
            $0.ttfbMs = nil
            $0.throughputSparkline = []
            $0.adaptiveBytes = nil
            $0.bytesDownloaded = 0
            $0.skippedDownloadDueToMultiplier = false
            $0.funnelStageReached = 0
            $0.routeVerified = nil
            $0.routeDescription = nil
            $0.routeRule = nil
            $0.errorMessage = nil
            $0.warningMessage = nil
        }
    }

    private func updateGroupSelection(_ name: String, in groupName: String? = nil) {
        let target = groupName ?? activeGroupName
        guard let index = groups.firstIndex(where: { $0.name == target }) else { return }
        groups[index].current = name
    }

    private func updateNode(_ name: String, change: (inout NodeResult) -> Void) {
        guard let index = nodes.firstIndex(where: { $0.name == name }) else { return }
        change(&nodes[index])
    }

    // MARK: - Persistence

    private struct CachedGroupResults: Codable {
        let testedAt: Date?
        let results: [String: NodeResult]
    }

    private func loadPreferences() {
        let schema = defaults.string(forKey: Keys.prefSchemaVersion)
        if let rawProfile = defaults.string(forKey: Keys.scenarioProfile),
           let profile = ScenarioProfile(rawValue: rawProfile) {
            scenarioProfile = profile
        }
        let limit = defaults.integer(forKey: Keys.candidateLimit)
        if [8, 12, 20, 35].contains(limit) {
            candidateLimit = (schema == "0.5") ? limit : max(12, limit)
        } else {
            candidateLimit = 12
        }
        if let rawScope = defaults.string(forKey: Keys.testScope) {
            switch rawScope {
            case "分区均衡优选", "优选前 N 个": testScope = .topByLatency
            case "当前筛选列表", "筛选前 N 个": testScope = .filteredTop
            case "全部可用节点", "全部可用": testScope = .allAvailable
            default: break
            }
        }
        if defaults.object(forKey: Keys.includeBaseline) != nil {
            includeCurrentNodeBaseline = defaults.bool(forKey: Keys.includeBaseline)
        }
        if let rawSort = defaults.string(forKey: Keys.sortMode) {
            switch rawSort {
            case "场景推荐": sortMode = .scenarioScore
            case "稳态速度", "下载速度": sortMode = .speed
            case "首包响应", "低延迟": sortMode = .latency
            case "稳定性": sortMode = .stability
            default: break
            }
        }
        if let data = defaults.data(forKey: Keys.settings),
           let decoded = try? JSONDecoder().decode(ControllerSettings.self, from: data) {
            settings = decoded
        }
        if schema != "0.5" {
            defaults.set("0.5", forKey: Keys.prefSchemaVersion)
            savePreferences()
        }
    }

    private func savePreferences() {
        defaults.set("0.5", forKey: Keys.prefSchemaVersion)
        defaults.set(scenarioProfile.rawValue, forKey: Keys.scenarioProfile)
        defaults.set(candidateLimit, forKey: Keys.candidateLimit)
        defaults.set(testScope.rawValue, forKey: Keys.testScope)
        defaults.set(includeCurrentNodeBaseline, forKey: Keys.includeBaseline)
        defaults.set(sortMode.rawValue, forKey: Keys.sortMode)
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Keys.settings)
        }
    }

    private func saveResultsCache(for groupName: String, testedAt: Date = Date()) {
        let map = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })
        let payload = CachedGroupResults(testedAt: testedAt, results: map)
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: Keys.cachedResultsPrefix + groupName)
        }
    }

    private func loadResultsCache(for groupName: String) -> CachedGroupResults {
        guard let data = defaults.data(forKey: Keys.cachedResultsPrefix + groupName),
              let payload = try? JSONDecoder().decode(CachedGroupResults.self, from: data) else {
            return CachedGroupResults(testedAt: nil, results: [:])
        }
        return payload
    }
}
