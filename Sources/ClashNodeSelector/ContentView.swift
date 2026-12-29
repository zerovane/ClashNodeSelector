import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ClashNodeSelectorCore

@MainActor
private final class ContentViewUIState: ObservableObject {
    @Published var showSettings = false
    @Published var showOptionsPopover = false
    @Published var selectedNodeForDetail: NodeResult?
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @StateObject private var uiState = ContentViewUIState()

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().opacity(0.55)

            VStack(spacing: 12) {
                if let undo = model.undoSwitchState {
                    undoSwitchBanner(undo)
                }
                if let warning = model.directRuleWarning {
                    warningBanner(warning)
                }

                summaryStrip
                nodeListSection
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if !model.isConnected && !model.isLoading {
                await model.refresh()
            }
        }
        .sheet(isPresented: $uiState.showSettings) {
            SettingsView(model: model)
        }
        .sheet(item: $uiState.selectedNodeForDetail) { detailNode in
            let latest = model.nodes.first(where: { $0.id == detailNode.id }) ?? detailNode
            NodeDetailSheet(
                node: latest,
                profile: model.scenarioProfile,
                currentNodeName: model.currentNodeName,
                isBusy: model.isLoading || model.isTesting,
                onTestSingle: { model.triggerSingleNodeTest(latest.name) },
                onSwitch: { model.switchNodeInstant(latest.name) }
            )
        }
        .confirmationDialog(
            model.confirmationTitle,
            isPresented: $model.showConfirmation,
            titleVisibility: .visible
        ) {
            Button(model.confirmationButtonTitle) {
                model.confirmAction()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(model.confirmationMessage)
        }
        .alert("操作未完成", isPresented: $model.showError) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(model.errorMessage)
        }
    }

    // MARK: - 1. Single-Row Top Bar

    private var scopeQuickLabel: String {
        switch model.testScope {
        case .topByLatency:
            return "均衡测 \(model.candidateLimit) 个"
        case .filteredTop:
            return "测筛选 (\(model.previewCandidateCount))"
        case .allAvailable:
            return "测全部 (\(model.previewCandidateCount))"
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isConnected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                    .help(model.isConnected ? "已连接 Mihomo \(model.coreVersion) (\(model.coreMode.uppercased()))" : "未连接 Mihomo")

                if !model.groups.isEmpty {
                    Picker("分组", selection: Binding(
                        get: { model.activeGroupName },
                        set: { model.selectGroup($0) }
                    )) {
                        ForEach(model.groups) { group in
                            Text("\(group.name) (\(group.leafCount))").tag(group.name)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 165)
                    .disabled(model.isLoading || model.isTesting)
                } else {
                    Text("Clash 测速助手")
                        .font(.system(size: 13, weight: .semibold))
                }
            }

            Picker("场景", selection: Binding(
                get: { model.scenarioProfile },
                set: { newProfile in
                    model.scenarioProfile = newProfile
                    if model.sortMode != .scenarioScore {
                        model.sortMode = .scenarioScore
                    }
                }
            )) {
                ForEach(ScenarioProfile.allCases) { profile in
                    Text(profile.shortTitle).tag(profile)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 206)
            .help("切换评估场景：流媒体重稳态带宽与防掉速、AI 办公重真解锁与真实首包 TTFB、会议游戏重平稳与抗满载膨胀")

            Spacer(minLength: 6)

            // Direct visible scope selector so users always see why N vs All nodes are speed-tested!
            Menu {
                Section("跨地区均衡抽样实测（推荐）") {
                    ForEach([8, 12, 20, 35], id: \.self) { count in
                        Button {
                            model.testScope = .topByLatency
                            model.candidateLimit = count
                        } label: {
                            if model.testScope == .topByLatency && model.candidateLimit == count {
                                Label("各地区均衡优选 \(count) 个", systemImage: "checkmark")
                            } else {
                                Text("各地区均衡优选 \(count) 个")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    model.testScope = .filteredTop
                } label: {
                    if model.testScope == .filteredTop {
                        Label("实测当前搜索筛选列表", systemImage: "checkmark")
                    } else {
                        Text("实测当前搜索筛选列表")
                    }
                }
                Button {
                    model.testScope = .allAvailable
                } label: {
                    if model.testScope == .allAvailable {
                        Label("实测全部可用节点（较耗流量）", systemImage: "checkmark")
                    } else {
                        Text("实测全部可用节点（较耗流量）")
                    }
                }
            } label: {
                Text(scopeQuickLabel)
                    .font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .fixedSize()
            .disabled(model.isLoading || model.isTesting)
            .help("选择参与真实下载带宽与首包 TTFB 实测的节点范围")

            if model.isTesting || model.isLoading {
                Button(role: .destructive) {
                    model.requestStop()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Button {
                    model.triggerSmartTest()
                } label: {
                    Label("开始测速", systemImage: "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isConnected || model.nodes.isEmpty)
                .help("执行跨地区真解锁筛查、3.3s 稳态带宽、真实 HTTPS 首包 TTFB 与防掉速实测")
            }

            Button {
                uiState.showOptionsPopover.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
            .help("测速源切换、仅测连通与报告导出")
            .popover(isPresented: $uiState.showOptionsPopover, arrowEdge: .bottom) {
                optionsPopoverContent
            }

            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(model.isLoading || model.isTesting)
            .help("刷新节点列表")

            Button {
                uiState.showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.bordered)
            .disabled(model.isTesting)
            .help("连接与高倍率护栏设置")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Options Popover

    private var optionsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("测速源与高级选项")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("下载测速源（若命中直连规则会自动兜底切换）")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: {
                        switch model.settings.speedPreset {
                        case .appleCDN: return SpeedTargetPreset.appleCDN
                        case .cachefly: return SpeedTargetPreset.cachefly
                        default: return SpeedTargetPreset.cloudflare
                        }
                    },
                    set: { model.settings.speedPreset = $0 }
                )) {
                    Text("Cloudflare").tag(SpeedTargetPreset.cloudflare)
                    Text("Apple CDN").tag(SpeedTargetPreset.appleCDN)
                    Text("CacheFly").tag(SpeedTargetPreset.cachefly)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(model.isTesting)
            }

            Toggle("包含当前节点作为对比基准", isOn: $model.includeCurrentNodeBaseline)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .disabled(model.isTesting || model.testScope == .allAvailable)

            Text("本轮预计实测 \(model.previewCandidateCount) 个候选，物理下载最多约 \(model.estimatedMaxTrafficMB) MB（折算倍率约 \(model.estimatedBilledTrafficMB) MB）\(model.protectedHighMultiplierCount > 0 ? "；自动跳过 \(model.protectedHighMultiplierCount) 个高倍率节点下载" : "")。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack(spacing: 8) {
                Button {
                    uiState.showOptionsPopover = false
                    model.startLatencyOnlyTask()
                } label: {
                    Label("仅测连通与解锁", systemImage: "checkmark.shield")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isLoading || model.isTesting || !model.isConnected || model.nodes.isEmpty)

                Spacer()

                Menu {
                    Button("复制 Markdown 报告") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.exportMarkdownReport(), forType: .string)
                        model.statusText = "已复制 Markdown 测速报告到剪贴板"
                        uiState.showOptionsPopover = false
                    }
                    Button("导出 CSV 文件…") {
                        uiState.showOptionsPopover = false
                        saveCSVReport()
                    }
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.nodes.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 315)
    }

    // MARK: - Banners

    private func undoSwitchBanner(_ undo: UndoSwitchState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("已切换至 **\(undo.activeNode)**（原节点：\(undo.previousNode)）")
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("撤销") {
                model.undoLastSwitch()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                model.dismissUndoBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.25))
        }
    }

    private func warningBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11, weight: .medium))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.3))
        }
    }

    // MARK: - 2. Current vs Verified Recommended Summary Strip

    private var summaryStrip: some View {
        Group {
            if model.isTesting || model.isLoading {
                testingProgressStrip
            } else {
                idleComparisonStrip
            }
        }
        .padding(13)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        }
    }

    private var testingProgressStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(model.statusText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let live = model.liveSpeedMBps {
                    Text(String(format: "%.1f MB/s", live))
                        .font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            if model.isTesting {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
            }
        }
    }

    private var idleComparisonStrip: some View {
        HStack(spacing: 14) {
            // Left: Current Active Node
            let currentNode = model.nodes.first(where: { $0.name == model.currentNodeName })
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("当前节点")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    if currentNode?.isBurstThrottled == true {
                        Text("突发掉速")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 4)
                    if !model.currentNodeName.isEmpty {
                        Button("测当前") {
                            model.triggerSingleNodeTest(model.currentNodeName)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(!model.isConnected || model.isTesting || model.isLoading)
                        .help("单独实测当前节点的稳态下载带宽与真实 HTTPS 首包时间")
                    }
                }

                Text(model.currentNodeName.isEmpty ? "未连接节点" : model.currentNodeName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 8) {
                    if let speed = currentNode?.sustainedSpeed {
                        Text(String(format: "稳态 %.1f MB/s", speed))
                            .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                    } else {
                        Text("未测真实带宽")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Text("·")
                        .foregroundStyle(.tertiary)
                    if let resp = currentNode?.effectiveResponseMs {
                        Text(String(format: "首包 %.0f ms", resp))
                            .font(.system(size: 11, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if let ping = currentNode?.delayMs {
                        Text(String(format: "空包 %.0f ms", ping))
                            .font(.system(size: 11, design: .rounded).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(currentNode?.isTimedOut == true ? "超时" : "待检测")
                            .font(.system(size: 11))
                            .foregroundStyle(currentNode?.isTimedOut == true ? Color.orange : Color.secondary)
                    }
                    if let currentNode, !currentNode.serviceProbes.isEmpty {
                        ServiceBadgesRow(node: currentNode, profile: model.scenarioProfile)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 46)

            // Right: Verified Data-Plane Recommended Node (NEVER recommends unverified ping-only nodes!)
            if let best = model.bestNode, let score = best.score(for: model.scenarioProfile) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("「\(model.scenarioProfile.shortTitle)」实测推荐")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("\(score)分")
                                .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.green)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.13), in: Capsule())
                            if let delta = baselineComparisonText(best: best) {
                                Text(delta)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.green)
                                    .lineLimit(1)
                            }
                        }

                        Text(best.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 8) {
                            if let speed = best.sustainedSpeed {
                                Text(String(format: "稳态 %.1f MB/s", speed))
                                    .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.green)
                            }
                            if let resp = best.effectiveResponseMs {
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text(String(format: "首包 %.0f ms", resp))
                                    .font(.system(size: 11, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if !best.serviceProbes.isEmpty {
                                ServiceBadgesRow(node: best, profile: model.scenarioProfile)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if best.name == model.currentNodeName {
                        Text("已是最优")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    } else {
                        Button("一键切换") {
                            model.switchNodeInstant(best.name)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(model.isTesting)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.latencyTested ? "仅完成连通初筛（未测真实带宽）" : "尚未实测真实带宽与首包响应")
                            .font(.system(size: 12, weight: .semibold))
                        Text(model.latencyTested
                             ? "空包延迟不代表真实体验，点击右上角「开始测速」测量稳态吞吐与真实首包 TTFB。"
                             : "点击右上角「开始测速」跨地区优选真实稳态速度与服务真解锁。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if !model.latencyTested {
                        Button("仅测连通") {
                            model.startLatencyOnlyTask()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.isConnected || model.nodes.isEmpty)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func baselineComparisonText(best: NodeResult) -> String? {
        if best.name == model.currentNodeName {
            return "当前即最优"
        }
        guard let baseline = model.currentBaselineNode else { return nil }
        if let bestSpeed = best.sustainedSpeed, let baseSpeed = baseline.sustainedSpeed, bestSpeed - baseSpeed > 0.3, baseSpeed > 0.05 {
            return String(format: "稳态快 %.1fx", bestSpeed / baseSpeed)
        }
        if let bs = best.score(for: model.scenarioProfile),
           let cs = baseline.score(for: model.scenarioProfile),
           bs > cs {
            return "+\(bs - cs) 分"
        }
        return nil
    }

    // MARK: - 3. High-Signal 5-Column Node List (Strictly Apples-to-Apples Metrics)

    private var nodeListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("节点列表")
                    .font(.system(size: 14, weight: .semibold))

                if model.testedSpeedCount > 0 {
                    Text("已实测带宽 \(model.testedSpeedCount) 个 · 可用 \(model.availableCount)/\(model.nodes.count)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text(model.latencyTested ? "连通 \(model.availableCount)/\(model.nodes.count)（待测带宽）" : "\(model.nodes.count) 个节点")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if model.protectedHighMultiplierCount > 0 {
                    Text("高倍保护 \(model.protectedHighMultiplierCount)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .help("批量测速自动跳过 \(model.settings.multiplierThreshold.rawValue) 节点下载，点击行右侧测速图标可单独轻测")
                }

                Spacer()

                Picker("排序", selection: $model.sortMode) {
                    Text("推荐").tag(SortMode.scenarioScore)
                    Text("稳态速度").tag(SortMode.speed)
                    Text("首包响应").tag(SortMode.latency)
                    Text("平稳度").tag(SortMode.stability)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)

                TextField("搜索节点 / 地区", text: $model.searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
            }

            // 5-column apples-to-apples header
            HStack(spacing: 10) {
                Text("节点").frame(maxWidth: .infinity, alignment: .leading)
                Text("实测分 / 解锁").frame(width: 126, alignment: .leading)
                Text("单流稳态速度").frame(width: 98, alignment: .trailing)
                Text("首包响应 (TTFB)").frame(width: 94, alignment: .trailing)
                Text("操作").frame(width: 92, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)

            Divider().opacity(0.5)

            if model.filteredNodes.isEmpty {
                ContentUnavailableView(
                    model.nodes.isEmpty ? "当前分组没有可测速节点" : "没有匹配的节点",
                    systemImage: "network.slash",
                    description: Text(model.nodes.isEmpty ? "请确认 Clash Verge 已运行，或在左上角切换包含具体节点的分组。" : "试试其他关键词或地区代码（如 HK、JP、SG、US）。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.filteredNodes.enumerated()), id: \.element.id) { index, node in
                            CompactNodeRow(
                                rank: index + 1,
                                node: node,
                                profile: model.scenarioProfile,
                                currentNode: model.currentNodeName,
                                isBusy: model.isLoading || model.isTesting,
                                onInspect: { uiState.selectedNodeForDetail = node },
                                onTestSingle: { model.triggerSingleNodeTest(node.name) },
                                onSwitch: { model.switchNodeInstant(node.name) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Text(model.statusText)
                .lineLimit(1)
                .truncationMode(.tail)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer()
            Text("点击节点查看 14 段吞吐掉速曲线与路由链 · 测速源：\(model.settings.speedPreset.rawValue) · v\(appVersion)")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.0"
    }

    private func saveCSVReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "clash-node-advisor-\(Int(Date().timeIntervalSince1970)).csv"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try model.exportCSVReport().write(to: url, atomically: true, encoding: .utf8)
                model.statusText = "已导出 CSV：\(url.lastPathComponent)"
            } catch {
                model.errorMessage = "保存文件失败：\(error.localizedDescription)"
                model.showError = true
            }
        }
    }
}

struct ServiceBadgesRow: View {
    let node: NodeResult
    let profile: ScenarioProfile

    var body: some View {
        let items = ServiceProbeID.weightedProbes(for: profile).map(\.probe)
        HStack(spacing: 3) {
            ForEach(items) { probe in
                if let passed = node.serviceProbes[probe] {
                    let msHint = node.serviceProbeDelays[probe].map { String(format: " (%.0fms)", $0) } ?? ""
                    Text(probe.shortBadge)
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(passed ? Color.green : Color.red)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(
                            (passed ? Color.green : Color.red).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .help("\(probe.rawValue): \(passed ? "真解锁可达\(msHint)" : "受限或超时")")
                }
            }
        }
    }
}

private struct CompactNodeRow: View {
    let rank: Int
    let node: NodeResult
    let profile: ScenarioProfile
    let currentNode: String
    let isBusy: Bool
    let onInspect: () -> Void
    let onTestSingle: () -> Void
    let onSwitch: () -> Void

    private var scoreBreakdown: ScenarioScoreBreakdown? {
        node.scoreBreakdown(for: profile)
    }

    private var scoreColor: Color {
        guard let score = scoreBreakdown?.totalScore else { return .secondary }
        if score >= 78 { return .green }
        if score >= 52 { return .accentColor }
        if score > 0 { return .orange }
        return .red
    }

    private var primarySpeedText: String {
        if let speed = node.sustainedSpeed {
            return String(format: "%.1f MB/s", speed)
        }
        return "—"
    }

    private var speedSubLabel: String? {
        if node.isBurstThrottled, let peak = node.peakBurstSpeed, let tail = node.tailSteadySpeed {
            return String(format: "突发%.0f→%.1fM", peak, tail)
        }
        if let p4 = node.parallelSpeed {
            return String(format: "4路 %.1fM", p4)
        }
        if node.skippedDownloadDueToMultiplier {
            return "高倍跳过"
        }
        if node.routeVerified == false {
            return "路由未通过"
        }
        if node.errorMessage != nil {
            return "请求失败"
        }
        if node.sustainedSpeed != nil {
            return "3.3s 稳态"
        }
        return nil
    }

    private var primaryResponseText: String {
        if let ttfb = node.ttfbMs {
            return String(format: "%.0f ms", ttfb)
        }
        if let svcMs = node.scenarioServiceMedianDelayMs(for: profile) {
            return String(format: "%.0f ms", svcMs)
        }
        if node.isTimedOut {
            return "超时"
        }
        return "—"
    }

    private var responseSubLabel: String? {
        if let bloat = node.bufferbloatDeltaMs {
            return String(format: "满载+%.0fms", bloat)
        }
        if node.ttfbMs != nil, let ping = node.delayMs {
            return String(format: "空包 %.0fms", ping)
        }
        if node.ttfbMs == nil, node.scenarioServiceMedianDelayMs(for: profile) != nil {
            return "服务探针"
        }
        if let ping = node.delayMs {
            return String(format: "空包 %.0fms", ping)
        }
        return nil
    }

    private var hasIssue: Bool {
        node.isBurstThrottled || node.routeVerified == false || node.errorMessage != nil || node.warningMessage != nil || scoreBreakdown?.gateReason != nil
    }

    var body: some View {
        HStack(spacing: 10) {
            // 1. Node Name + Rank + Tags
            HStack(spacing: 7) {
                Text(String(format: "%02d", rank))
                    .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(rank <= 4 && node.hasVerifiedThroughput ? Color.accentColor : Color.secondary)
                    .frame(width: 20, alignment: .leading)

                Text(node.name)
                    .font(.system(size: 12, weight: node.name == currentNode ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if node.name == currentNode {
                    Text("当前")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }

                if node.isBurstThrottled {
                    Text("掉速")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .help(node.warningMessage ?? "前段突发高速，后段严重限速掉速")
                }

                if node.metadata.isHighMultiplier || node.metadata.isLowMultiplier,
                   let badge = node.metadata.badgeLabel {
                    Text(badge)
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(node.metadata.isLowMultiplier ? Color.green : Color.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (node.metadata.isLowMultiplier ? Color.green : Color.orange).opacity(0.12),
                            in: Capsule()
                        )
                }

                if hasIssue && !node.isBurstThrottled {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .help([scoreBreakdown?.gateReason, node.errorMessage, node.warningMessage].compactMap { $0 }.joined(separator: "\n"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 2. Verified Score (or Honest "待测" tag) & Service Unlock Badges
            HStack(spacing: 6) {
                if let bd = scoreBreakdown {
                    Text("\(bd.totalScore)")
                        .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(scoreColor)
                        .frame(minWidth: 34)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(scoreColor.opacity(0.13), in: Capsule())
                        .help(bd.gateReason ?? "基于真实稳态带宽、首包 TTFB 与服务解锁的实测评分")
                } else if node.isAvailable {
                    Text("待测")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 34)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.10), in: Capsule())
                        .help("仅完成基础连通，点击右侧测速表盘图标或扩大测速范围可测真实带宽")
                } else {
                    Text("—")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .frame(width: 34, alignment: .center)
                }

                ServiceBadgesRow(node: node, profile: profile)
            }
            .frame(width: 126, alignment: .leading)

            // 3. Same-Unit Sustained Single-Stream Speed
            VStack(alignment: .trailing, spacing: 1) {
                Text(primarySpeedText)
                    .font(.system(size: 12, weight: node.sustainedSpeed != nil ? .semibold : .regular, design: .rounded).monospacedDigit())
                    .foregroundStyle(node.isBurstThrottled ? Color.orange : (node.sustainedSpeed != nil ? Color.primary : Color.secondary))
                if let sub = speedSubLabel {
                    Text(sub)
                        .font(.system(size: 9, design: .rounded).monospacedDigit())
                        .foregroundStyle(
                            (node.isBurstThrottled || node.routeVerified == false || node.errorMessage != nil || node.skippedDownloadDueToMultiplier)
                                ? Color.orange
                                : Color.secondary
                        )
                }
            }
            .frame(width: 98, alignment: .trailing)

            // 4. Real HTTPS First-Byte Response (TTFB) vs Empty Ping Sub-label
            VStack(alignment: .trailing, spacing: 1) {
                Text(primaryResponseText)
                    .font(.system(size: 11, weight: node.ttfbMs != nil ? .medium : .regular, design: .rounded).monospacedDigit())
                    .foregroundStyle(node.isTimedOut ? Color.orange : (node.ttfbMs != nil ? Color.primary : Color.secondary))
                if let sub = responseSubLabel {
                    Text(sub)
                        .font(.system(size: 9, design: .rounded).monospacedDigit())
                        .foregroundStyle((node.bufferbloatDeltaMs ?? 0) >= 180 ? Color.orange : Color.secondary)
                }
            }
            .frame(width: 94, alignment: .trailing)

            // 5. Actions (Single-test icon + Switch)
            HStack(spacing: 6) {
                Button {
                    onTestSingle()
                } label: {
                    Image(systemName: "speedometer")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(node.hasVerifiedThroughput ? Color.secondary : Color.accentColor)
                .disabled(isBusy)
                .help("单独实测此节点的稳态下载速度与真实首包 TTFB")

                if node.name == currentNode {
                    Text("使用中")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .center)
                } else {
                    Button("切换", action: onSwitch)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(width: 52)
                        .disabled(isBusy || node.isTimedOut)
                }
            }
            .frame(width: 92, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            onInspect()
        }
        .contextMenu {
            Button("查看评分拆解、TTFB 与掉速曲线") { onInspect() }
            Button("单独实测此节点") { onTestSingle() }
                .disabled(isBusy)
            if node.name != currentNode {
                Button("立即切换到此节点") { onSwitch() }
                    .disabled(isBusy || node.isTimedOut)
            }
            Divider()
            Button("复制节点名称") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.name, forType: .string)
            }
        }
        .background(
            node.name == currentNode ? Color.accentColor.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }
}
