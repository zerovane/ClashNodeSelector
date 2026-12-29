import SwiftUI
import AppKit
import ClashNodeSelectorCore

struct NodeDetailSheet: View {
    let node: NodeResult
    let profile: ScenarioProfile
    let currentNodeName: String
    let isBusy: Bool
    let onTestSingle: () -> Void
    let onSwitch: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var breakdown: ScenarioScoreBreakdown? {
        node.scoreBreakdown(for: profile)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            Divider()

            if let bd = breakdown {
                scoreBreakdownSection(bd)
            } else if node.isAvailable {
                messageBox(
                    title: "尚未进行真实数据面带宽实测",
                    text: "该节点目前仅完成了零切流连通探测。空包延迟无法反映真实带宽与大包传输质量，请点击右下角「单独实测」测量稳态吞吐与真实 HTTPS 首包时间。",
                    color: .accentColor
                )
            }

            metricsGrid

            if !node.serviceProbes.isEmpty {
                serviceMatrixSection
            }

            if !node.throughputSparkline.isEmpty {
                sparklineSection
            }

            if let route = node.routeDescription {
                VStack(alignment: .leading, spacing: 3) {
                    Text("已验证真实出站路由链\(node.routeRule.map { $0.isEmpty ? "" : "（命中规则：\($0)）" } ?? "")")
                        .font(.system(size: 11, weight: .semibold))
                    Text(route)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            if let gateReason = breakdown?.gateReason, breakdown?.gateMultiplier ?? 1 < 1 {
                messageBox(title: "场景短板门控触发", text: gateReason, color: .orange)
            } else if let warning = node.warningMessage {
                messageBox(title: "实测诊断提示", text: warning, color: .orange)
            }

            if let error = node.errorMessage {
                messageBox(title: "错误详情", text: error, color: .red)
            }

            Spacer(minLength: 0)

            footerButtons
        }
        .padding(20)
        .frame(width: 620, height: 580)
    }

    private var headerSection: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(node.name)
                        .font(.system(size: 17, weight: .semibold))
                        .textSelection(.enabled)
                    Text(node.type)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                    Text("倍率 \(node.metadata.formattedMultiplierText)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(node.metadata.isHighMultiplier ? .orange : (node.metadata.isLowMultiplier ? .green : .secondary))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((node.metadata.isHighMultiplier ? Color.orange : Color.secondary).opacity(0.12), in: Capsule())
                    if node.isBurstThrottled {
                        Text("突发限速掉速")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    if node.name == currentNodeName {
                        Text("当前节点")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: 12) {
                    if let testedAt = node.lastTestedAt {
                        Text("最近实测：\(testedAt.formatted(date: .abbreviated, time: .standard))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if node.recentScores.count >= 2 {
                        let trend = node.recentScores.map(String.init).joined(separator: " → ")
                        Text("近期实测分轨迹：\(trend)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button("关闭") { dismiss() }
        }
    }

    private func scoreBreakdownSection(_ bd: ScenarioScoreBreakdown) -> some View {
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Text("\(bd.totalScore)")
                    .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(bd.totalScore >= 78 ? .green : (bd.totalScore >= 52 ? Color.accentColor : .orange))
                Text(profile.shortTitle)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 58, height: 50)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 10) {
                subScorePill("单流稳态", bd.singleScore)
                subScorePill("并发扩展", bd.parallelScore)
                subScorePill("首包响应", bd.latencyScore)
                subScorePill("传输平稳", bd.jitterScore)
                subScorePill("抗满载膨胀", bd.bloatScore)
                subScorePill("服务真解锁", bd.reachabilityScore)
            }
        }
    }

    private func subScorePill(_ label: String, _ val: Int) -> some View {
        VStack(spacing: 2) {
            Text("\(val)")
                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private var metricsGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
            GridRow {
                detailItem("真实 HTTPS 首包 (TTFB)", value: node.ttfbMs.map { String(format: "%.0f ms", $0) } ?? "—")
                detailItem("目标服务探针耗时", value: node.serviceProbeMedianDelayMs.map { String(format: "%.0f ms", $0) } ?? "—")
                detailItem("空包延迟 (generate_204)", value: pingAndLossText)
            }
            GridRow {
                detailItem("单流持续稳态", value: node.sustainedSpeed.map { String(format: "%.2f MB/s", $0) } ?? "—")
                detailItem("前段峰值 → 后段稳态", value: burstVsTailText)
                detailItem("4 路并发吞吐", value: node.parallelSpeed.map { String(format: "%.2f MB/s", $0) } ?? "—")
            }
            GridRow {
                detailItem("满载延迟 / 队列增量", value: loadedAndBloatText)
                detailItem("物理 / 折算计费流量", value: trafficText)
                detailItem("评测阶段状态", value: stageLabel)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private var serviceMatrixSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("目标服务状态码真解锁探测（如 OpenAI 401 vs 403 / Gemini 200 vs 302）")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(ServiceProbeID.allCases) { probe in
                    if let passed = node.serviceProbes[probe] {
                        let msText = node.serviceProbeDelays[probe].map { String(format: " %.0fms", $0) } ?? ""
                        Text("\(probe.rawValue) \(passed ? "✓\(msText)" : "✕")")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(passed ? Color.green : Color.red)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background((passed ? Color.green : Color.red).opacity(0.11), in: Capsule())
                    }
                }
            }
        }
    }

    private var sparklineSection: some View {
        let maxRate = max(node.throughputSparkline.max() ?? 1.0, 1.0)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("3.3s 单流吞吐曲线（灰色为慢启动预热剔除段 · 峰值 \(String(format: "%.1f MB/s", maxRate))）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(Array(node.throughputSparkline.enumerated()), id: \.offset) { idx, rate in
                    let heightRatio = max(0.10, rate / maxRate)
                    let barColor: Color = idx < 3
                        ? Color.secondary.opacity(0.35)
                        : (node.isBurstThrottled && idx >= 8 ? Color.orange.opacity(0.85) : Color.accentColor.opacity(0.82))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(barColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: CGFloat(38.0 * heightRatio))
                        .help(String(format: "第 %d 段：%.2f MB/s", idx + 1, rate))
                }
            }
            .frame(height: 40, alignment: .bottom)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private var footerButtons: some View {
        HStack {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.name, forType: .string)
            } label: {
                Label("复制节点名", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)

            Spacer()

            Button {
                dismiss()
                onTestSingle()
            } label: {
                Label("单独实测", systemImage: "speedometer")
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)

            Button {
                dismiss()
                onSwitch()
            } label: {
                Label("立即切换到此节点", systemImage: "arrow.left.arrow.right")
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy || node.name == currentNodeName)
        }
    }

    private var pingAndLossText: String {
        guard let delay = node.delayMs else {
            return node.isTimedOut ? "超时" : "待检测"
        }
        if node.probeLossRate > 0 {
            return String(format: "%.0f ms (丢包 %d%%)", delay, Int((node.probeLossRate * 100).rounded()))
        }
        return String(format: "%.0f ms", delay)
    }

    private var burstVsTailText: String {
        if let peak = node.peakBurstSpeed, let tail = node.tailSteadySpeed {
            return String(format: "%.1f → %.1f MB/s", peak, tail)
        }
        return "平稳无断崖"
    }

    private var trafficText: String {
        guard node.bytesDownloaded > 0 else { return "—" }
        return String(format: "%.1f / %.1f MB", node.bytesDownloaded / 1_000_000, node.billedBytesDownloaded / 1_000_000)
    }

    private var loadedAndBloatText: String {
        guard let loaded = node.loadedDelayMs else { return "—" }
        if let delta = node.bufferbloatDeltaMs {
            return String(format: "%.0f ms (+%.0f)", loaded, delta)
        }
        return String(format: "%.0f ms", loaded)
    }

    private var stageLabel: String {
        if node.skippedDownloadDueToMultiplier { return "高倍率保护跳过下载" }
        switch node.funnelStageReached {
        case 2: return "稳态 + 4路并发抗膨胀实测"
        case 1: return "3.3s 稳态 + 路由验真实测"
        default: return node.isAvailable ? "仅连通初筛（未测带宽）" : "未完成"
        }
    }

    private func detailItem(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func messageBox(title: String, text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}
