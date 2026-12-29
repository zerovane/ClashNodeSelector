import Foundation

public struct ScenarioScoreBreakdown: Equatable, Sendable {
    public let profile: ScenarioProfile
    public let totalScore: Int
    public let singleScore: Int
    public let parallelScore: Int
    public let latencyScore: Int
    public let jitterScore: Int
    public let bloatScore: Int
    public let reachabilityScore: Int
    public let gateMultiplier: Double
    public let gateReason: String?
    public let isStage0Estimate: Bool

    public init(
        profile: ScenarioProfile,
        totalScore: Int,
        singleScore: Int,
        parallelScore: Int,
        latencyScore: Int,
        jitterScore: Int,
        bloatScore: Int,
        reachabilityScore: Int,
        gateMultiplier: Double,
        gateReason: String?,
        isStage0Estimate: Bool = false
    ) {
        self.profile = profile
        self.totalScore = totalScore
        self.singleScore = singleScore
        self.parallelScore = parallelScore
        self.latencyScore = latencyScore
        self.jitterScore = jitterScore
        self.bloatScore = bloatScore
        self.reachabilityScore = reachabilityScore
        self.gateMultiplier = gateMultiplier
        self.gateReason = gateReason
        self.isStage0Estimate = isStage0Estimate
    }
}

public enum ScenarioScorer {
    /// Evaluates a node ONLY when verified data-plane throughput is present (or explicitly failed).
    /// Latency-only nodes return `nil` so unverified empty-packet `generate_204` delays never produce misleading high scores.
    public static func evaluate(_ node: NodeResult, profile: ScenarioProfile) -> ScenarioScoreBreakdown? {
        if node.routeVerified == false {
            return zeroBreakdown(profile: profile, reason: "路由校验未通过（流量未经过该节点）")
        }
        if node.isTimedOut {
            return zeroBreakdown(profile: profile, reason: "节点连接超时不可用")
        }
        if node.errorMessage != nil && node.sustainedSpeed == nil {
            return zeroBreakdown(profile: profile, reason: "数据面测速请求失败")
        }

        // Strict truthfulness rule: do NOT assign an overall score if real data-plane speed hasn't been verified!
        guard node.routeVerified == true, let vSustained = node.sustainedSpeed else {
            return nil
        }

        // 1. Sustained Single-Stream Score (uses post-throttle sustained speed, defeating burst-bucket cheats)
        let sSingle = 100.0 * (1.0 - exp(-max(0.0, vSustained) / 9.5))

        // 2. Parallel Headroom Score
        let sParallel: Double
        if let v4 = node.parallelSpeed, v4 > 0 {
            sParallel = 100.0 * (1.0 - exp(-v4 / 20.0))
        } else {
            sParallel = sSingle * 0.94
        }

        // 3. Real User-Perceived Responsiveness Score (HTTPS TTFB + Target Service RTT, NOT gstatic 204!)
        let sResponse = computeResponsivenessScore(for: node, profile: profile)

        // 4. Data-Plane Stability & Packet-Loss Score (stream CV + burst drop + probe loss)
        let sStability = computeStabilityScore(for: node)

        // 5. Anti-Bufferbloat Score under 4-connection load
        let sBloat: Double
        if let delta = node.bufferbloatDeltaMs {
            sBloat = 100.0 * exp(-max(0.0, delta - 25.0) / 140.0)
        } else {
            sBloat = 72.0
        }

        // 6. Scenario Service Unlock Score
        let sReach = computeReachabilityScore(for: node, profile: profile)

        let (gate, gateReason) = computeGate(
            for: node,
            profile: profile,
            sustainedSpeed: vSustained
        )

        let rawComposite: Double
        switch profile {
        case .streaming:
            rawComposite = 0.38 * sSingle
                + 0.22 * sParallel
                + 0.12 * sResponse
                + 0.10 * sStability
                + 0.03 * sBloat
                + 0.15 * sReach

        case .aiProductivity:
            rawComposite = 0.16 * sSingle
                + 0.06 * sParallel
                + 0.28 * sResponse
                + 0.10 * sStability
                + 0.05 * sBloat
                + 0.35 * sReach

        case .realtime:
            rawComposite = 0.10 * sSingle
                + 0.05 * sParallel
                + 0.30 * sResponse
                + 0.28 * sStability
                + 0.22 * sBloat
                + 0.05 * sReach
        }

        let gated = max(0.0, min(100.0, gate * rawComposite))
        return ScenarioScoreBreakdown(
            profile: profile,
            totalScore: Int(gated.rounded()),
            singleScore: Int(sSingle.rounded()),
            parallelScore: Int(sParallel.rounded()),
            latencyScore: Int(sResponse.rounded()),
            jitterScore: Int(sStability.rounded()),
            bloatScore: Int(sBloat.rounded()),
            reachabilityScore: Int(sReach.rounded()),
            gateMultiplier: gate,
            gateReason: gateReason,
            isStage0Estimate: false
        )
    }

    /// Internal Stage-0 triage priority used ONLY to rank candidates within each region bucket before download testing.
    /// Prioritizes real target service unlock & service probe RTT rather than raw `gstatic` 204 delay.
    public static func stage0TriagePriority(_ node: NodeResult, profile: ScenarioProfile) -> Double {
        guard !node.isTimedOut, node.isAvailable else { return -1.0 }
        let reach = computeReachabilityScore(for: node, profile: profile)
        let serviceMs = node.scenarioServiceMedianDelayMs(for: profile)
        let responsePart: Double
        if let serviceMs {
            responsePart = 100.0 * exp(-max(0.0, serviceMs - 85.0) / 300.0)
        } else if let ping = node.delayMs {
            // Discount raw empty-packet delay heavily when service probes haven't run.
            responsePart = 65.0 * exp(-max(0.0, ping - 40.0) / 220.0)
        } else {
            responsePart = 30.0
        }
        let lossPenalty = 1.0 - 0.65 * min(1.0, max(0.0, node.probeLossRate))
        return (0.62 * reach + 0.38 * responsePart) * lossPenalty
    }

    private static func computeResponsivenessScore(for node: NodeResult, profile: ScenarioProfile) -> Double {
        let ttfbScore: Double? = node.ttfbMs.map { ttfb in
            // Full proxy + TLS + HTTP first payload byte: <=210ms is instant (100), 450ms is snappy (~61), >1400ms is sluggish (<10).
            100.0 * exp(-max(0.0, ttfb - 210.0) / 480.0)
        }
        let serviceScore: Double? = node.scenarioServiceMedianDelayMs(for: profile).map { svcMs in
            100.0 * exp(-max(0.0, svcMs - 85.0) / 280.0)
        }

        switch (ttfbScore, serviceScore) {
        case let (t?, s?):
            return profile == .aiProductivity ? (0.55 * t + 0.45 * s) : (0.68 * t + 0.32 * s)
        case let (t?, nil):
            return t
        case let (nil, s?):
            return s
        case (nil, nil):
            // Fallback only when unit tests construct NodeResult without ttfbMs or serviceProbeDelays.
            let ping = node.delayMs ?? 200.0
            return 90.0 * exp(-max(0.0, ping - 35.0) / 160.0)
        }
    }

    private static func computeStabilityScore(for node: NodeResult) -> Double {
        let loss = min(1.0, max(0.0, node.probeLossRate))
        let lossFactor = 1.0 - 0.75 * loss

        let cv = node.sparklineCV ?? ((node.spreadPercent ?? 12.0) / 100.0)
        let streamSmoothness = exp(-max(0.0, cv - 0.16) / 0.55)

        let jitter = node.jitterMs ?? 6.0
        let jitterFactor = exp(-max(0.0, jitter - 4.0) / 35.0)

        let throttleFactor: Double
        if node.isBurstThrottled {
            throttleFactor = max(0.38, node.burstDropRatio ?? 0.42)
        } else {
            throttleFactor = 1.0
        }

        return 100.0 * lossFactor * streamSmoothness * jitterFactor * throttleFactor
    }

    private static func computeReachabilityScore(for node: NodeResult, profile: ScenarioProfile) -> Double {
        let targets = ServiceProbeID.weightedProbes(for: profile)
        var measuredWeight = 0.0
        var passedWeight = 0.0

        for item in targets {
            if let ok = node.serviceProbes[item.probe] {
                measuredWeight += item.weight
                if ok {
                    passedWeight += item.weight
                }
            }
        }

        guard measuredWeight > 0 else {
            return node.isAvailable ? 72.0 : 0.0
        }
        return 100.0 * (passedWeight / measuredWeight)
    }

    private static func computeGate(
        for node: NodeResult,
        profile: ScenarioProfile,
        sustainedSpeed: Double
    ) -> (Double, String?) {
        switch profile {
        case .streaming:
            if sustainedSpeed < 0.8 {
                return (0.38, "稳态吞吐不足 0.8 MB/s，高清流媒体无法流畅播放")
            }
            if sustainedSpeed <= 1.8 {
                return (0.60, "稳态吞吐低于 1.8 MB/s，4K 视频易卡顿缓冲")
            }
            if node.isBurstThrottled && sustainedSpeed < 3.5 {
                return (0.65, "检测到机场突发限速（前快后慢），持续播放易掉速")
            }
            return (1.0, nil)

        case .aiProductivity:
            let openaiKnown = node.serviceProbes[.openai]
            let geminiKnown = node.serviceProbes[.gemini]
            if openaiKnown == false && geminiKnown == false {
                return (0.40, "OpenAI 与 Gemini 均不可达，触发 AI 受限门控")
            }
            if let ttfb = node.ttfbMs, ttfb > 1800 {
                return (0.55, "真实 HTTPS 首包超过 1.8s，对话与接口请求严重卡顿")
            }
            if sustainedSpeed < 0.4 {
                return (0.55, "真实数据面带宽不足 0.4 MB/s，代码拉取与长输出受限")
            }
            return (1.0, nil)

        case .realtime:
            if node.probeLossRate >= 0.35 {
                return (0.40, "连续探测丢包率 ≥ 35%，实时通话与游戏易断流")
            }
            if let bloat = node.bufferbloatDeltaMs, bloat >= 280 {
                return (0.55, "满载延迟暴涨 +\(Int(bloat))ms，后台有流量时严重卡顿")
            }
            if let ttfb = node.ttfbMs, ttfb > 1500 {
                return (0.55, "真实连接首包耗时过长 (> 1.5s)")
            }
            return (1.0, nil)
        }
    }

    private static func zeroBreakdown(profile: ScenarioProfile, reason: String) -> ScenarioScoreBreakdown {
        ScenarioScoreBreakdown(
            profile: profile,
            totalScore: 0,
            singleScore: 0,
            parallelScore: 0,
            latencyScore: 0,
            jitterScore: 0,
            bloatScore: 0,
            reachabilityScore: 0,
            gateMultiplier: 0,
            gateReason: reason,
            isStage0Estimate: false
        )
    }
}
