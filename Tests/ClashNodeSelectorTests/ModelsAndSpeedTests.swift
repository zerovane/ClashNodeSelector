import Foundation
import Testing
@testable import ClashNodeSelectorCore

@Suite("Models, Metadata Parser, Scorer & Throughput Tests")
struct ModelsAndSpeedTests {
    @Test func speedTargetResolutionIncludingAppleCDNAndCacheFly() throws {
        let cf = try SpeedTarget.resolve(preset: .cloudflare, customURL: "")
        #expect(cf.host == "speed.cloudflare.com")
        #expect(cf.makeDownloadURL(bytes: 5_000_000, nonce: "abc").contains("bytes=5000000"))

        let apple = try SpeedTarget.resolve(preset: .appleCDN, customURL: "")
        #expect(apple.host == "mensura.cdn-apple.com")
        #expect(apple.isAppleCDNEndpoint)
        #expect(apple.fallbackCandidates.first == .cloudflare)

        let cachefly = try SpeedTarget.resolve(preset: .cachefly, customURL: "")
        #expect(cachefly.host == "cachefly.cachefly.net")
        #expect(cachefly.isCacheFlyEndpoint)
        #expect(cachefly.makeDownloadURL(bytes: 5_000_000, nonce: "xyz").contains("nonce=xyz"))

        let custom = try SpeedTarget.resolve(preset: .custom, customURL: "https://cdn.example.com/100mb.bin?sig=abc")
        #expect(custom.host == "cdn.example.com")
        #expect(!custom.isCloudflareEndpoint)
        #expect(custom.makeDownloadURL(bytes: 5_000_000, nonce: "n1") == "https://cdn.example.com/100mb.bin?sig=abc")

        #expect(throws: (any Error).self) {
            try SpeedTarget.resolve(preset: .custom, customURL: "ftp://bad.example.com/file")
        }
    }

    @Test func proxyConfigurationParsingHTTPAndSOCKS5() throws {
        let httpAuth = try ProxyConfiguration.parse("http://alice:p%40ss@127.0.0.1:7897")
        #expect(httpAuth.scheme == .http)
        #expect(httpAuth.host == "127.0.0.1")
        #expect(httpAuth.port == 7897)
        #expect(httpAuth.username == "alice")
        #expect(httpAuth.password == "p@ss")
        #expect(httpAuth.basicProxyAuthorizationHeader != nil)
        #expect(httpAuth.connectionProxyDictionary["HTTPPort"] as? Int == 7897)
        #expect(httpAuth.connectionProxyDictionary["HTTPSPort"] as? Int == 7897)

        let socks = try ProxyConfiguration.parse("socks5h://127.0.0.1:7898")
        #expect(socks.scheme == .socks5)
        #expect(socks.port == 7898)
        #expect(socks.basicProxyAuthorizationHeader == nil)
        #expect(socks.connectionProxyDictionary["SOCKSPort"] as? Int == 7898)
    }

    @Test func multiplierAndRegionParserStripsProtocolNoise() {
        let noisyNormal = NodeMetadataParser.parse(name: "🇭🇰 香港 Hysteria2 IPv6 HTTP/2 10Gbps #02")
        #expect(abs(noisyNormal.multiplier - 1.0) < 0.001)
        #expect(!noisyNormal.hasExplicitMultiplier)
        #expect(noisyNormal.regionCode == "HK")

        let serial01x = NodeMetadataParser.parse(name: "SG-01x Hy2")
        #expect(abs(serial01x.multiplier - 1.0) < 0.001)
        #expect(serial01x.regionCode == "SG")

        let economy = NodeMetadataParser.parse(name: "🇯🇵 日本下载节点 | 0.2x")
        #expect(abs(economy.multiplier - 0.2) < 0.001)
        #expect(economy.isLowMultiplier)
        #expect(economy.regionCode == "JP")

        let highChinese = NodeMetadataParser.parse(name: "🇺🇸 美国 IPLC 专线 [倍率:2.5]")
        #expect(abs(highChinese.multiplier - 2.5) < 0.001)
        #expect(highChinese.isHighMultiplier)
        #expect(highChinese.hasPremiumLineHint)
        #expect(highChinese.regionCode == "US")

        let highPrefix = NodeMetadataParser.parse(name: "TW 家宽原生 [×3]")
        #expect(abs(highPrefix.multiplier - 3.0) < 0.001)
        #expect(highPrefix.hasPremiumLineHint)
        #expect(highPrefix.regionCode == "TW")
    }

    @Test func honestScoringRejectsLatencyOnlyAndDefeatsFakeLowPingRelay() {
        // 1. Latency-only node (never ran data-plane test) MUST return nil score, never a misleading 80* score!
        let pingOnlyNode = NodeResult(
            name: "HK-PingOnly",
            type: "VLESS",
            latencyStatus: .measured(28),
            latencySamples: [27, 28, 29],
            serviceProbes: [.youtube: true, .openai: true],
            serviceProbeDelays: [.youtube: 45, .openai: 120]
        )
        #expect(pingOnlyNode.score(for: .streaming) == nil)
        #expect(pingOnlyNode.score(for: .aiProductivity) == nil)
        #expect(!pingOnlyNode.hasVerifiedThroughput)

        // 2. Fake-low-ping (32ms gstatic) relay node that has sluggish 1900ms real HTTPS TTFB and burst-throttles to 1.1 MB/s
        let fakeLowPingRelay = NodeResult(
            name: "HK-FakeFastPing",
            type: "SS",
            latencyStatus: .measured(32),
            latencySamples: [31, 33],
            ttfbMs: 1900,
            speedSamples: [1.1],
            peakBurstSpeed: 22.0,
            tailSteadySpeed: 1.1,
            isBurstThrottled: true,
            serviceProbes: [.youtube: true, .tiktok: true, .disneyPlus: true, .openai: true, .gemini: true],
            serviceProbeDelays: [.youtube: 60, .openai: 950, .gemini: 880],
            routeVerified: true
        )

        // 3. Higher-ping (128ms gstatic) US/JP quality node with snappy 245ms real HTTPS TTFB and steady 24 MB/s throughput
        let solidTransOceanNode = NodeResult(
            name: "JP-SolidBGP",
            type: "VLESS",
            latencyStatus: .measured(128),
            latencySamples: [126, 128, 130],
            ttfbMs: 245,
            loadedDelayMs: 155,
            speedSamples: [24.0],
            parallelSpeed: 48.0,
            throughputSparkline: Array(repeating: 24.0, count: 14),
            serviceProbes: [
                .youtube: true, .tiktok: true, .disneyPlus: true,
                .openai: true, .gemini: true, .github: true, .telegram: true
            ],
            serviceProbeDelays: [.youtube: 135, .openai: 150, .gemini: 140, .github: 130, .telegram: 140],
            routeVerified: true
        )

        #expect((fakeLowPingRelay.score(for: .streaming) ?? 100) < 35)
        #expect((fakeLowPingRelay.score(for: .aiProductivity) ?? 100) < 45)
        #expect((solidTransOceanNode.score(for: .streaming) ?? 0) >= 88)
        #expect((solidTransOceanNode.score(for: .aiProductivity) ?? 0) >= 88)
        #expect((solidTransOceanNode.score(for: .realtime) ?? 0) >= 85)

        // 4. Same-column speed consistency: medianSpeed equals single-stream sustainedSpeed, NOT 4-stream parallelSpeed
        #expect(solidTransOceanNode.medianSpeed == 24.0)
        #expect(solidTransOceanNode.parallelSpeed == 48.0)
    }

    @Test func scenarioScorerPenalizesBlockedAIAndBufferbloat() {
        let balanced = NodeResult(
            name: "SG-Pro",
            type: "VLESS",
            latencyStatus: .measured(45),
            latencySamples: [43, 45, 47],
            ttfbMs: 220,
            loadedDelayMs: 70,
            speedSamples: [22.0, 22.0],
            parallelSpeed: 52.0,
            serviceProbes: [
                .youtube: true, .tiktok: true, .disneyPlus: true,
                .openai: true, .gemini: true, .github: true, .telegram: true
            ],
            serviceProbeDelays: [.openai: 110, .gemini: 95, .github: 90, .telegram: 80, .youtube: 65],
            routeVerified: true
        )

        let cfBoostAIBlocked = NodeResult(
            name: "HK-CF-Boost",
            type: "SS",
            latencyStatus: .measured(50),
            latencySamples: [44, 56],
            ttfbMs: 280,
            loadedDelayMs: 145,
            speedSamples: [38.0],
            parallelSpeed: 78.0,
            serviceProbes: [
                .youtube: true, .tiktok: false, .disneyPlus: true,
                .openai: false, .gemini: false, .github: true, .telegram: true
            ],
            routeVerified: true
        )
        let streamScore = cfBoostAIBlocked.score(for: .streaming) ?? 0
        let aiBreakdown = cfBoostAIBlocked.scoreBreakdown(for: .aiProductivity)
        #expect(streamScore > 78)
        #expect(abs((aiBreakdown?.gateMultiplier ?? 1.0) - 0.40) < 0.01)
        #expect((aiBreakdown?.totalScore ?? 100) < 40)

        let bloated = NodeResult(
            name: "JP-Bloated",
            type: "Trojan",
            latencyStatus: .measured(40),
            latencySamples: [35, 65],
            ttfbMs: 320,
            loadedDelayMs: 380,
            speedSamples: [20.0],
            parallelSpeed: 45.0,
            serviceProbes: [.telegram: true, .github: true],
            routeVerified: true
        )
        #expect((bloated.score(for: .realtime) ?? 100) < (balanced.score(for: .realtime) ?? 0))
    }

    @Test func singleStreamWarmupTrimmingAndBurstThrottleDetection() {
        // Case 1: Normal TCP slow-start followed by steady 10 MB/s transfer
        let steadyTrace = StreamTrace(
            launchTime: 0.0,
            firstByteTime: 0.50,
            endTime: 3.50,
            totalBytes: 26_500_000,
            ticks: [
                ThroughputTick(time: 0.50, bytes: 100_000),
                ThroughputTick(time: 0.90, bytes: 1_500_000),
                ThroughputTick(time: 1.25, bytes: 4_000_000),
                ThroughputTick(time: 2.00, bytes: 11_500_000),
                ThroughputTick(time: 3.50, bytes: 26_500_000)
            ]
        )

        let steadySample = ThroughputCalculator.calculateSingleStream(trace: steadyTrace)
        #expect(!steadySample.isBurstThrottled)
        #expect(abs(steadySample.steadyDuration - 2.25) < 0.001)
        #expect(abs(steadySample.megabytesPerSecond - 10.0) < 0.05)
        #expect(abs((steadySample.ttfbMs ?? 0) - 500.0) < 1.0)
        #expect(steadySample.sparklineMBps.count == 14)

        // Case 2: Airport token-bucket burst (20 MB in first 1.0s = 20 MB/s, then throttled to 1.2 MB/s over next 2.5s)
        let throttledTrace = StreamTrace(
            launchTime: 0.0,
            firstByteTime: 0.30,
            endTime: 3.80,
            totalBytes: 23_000_000,
            ticks: [
                ThroughputTick(time: 0.30, bytes: 100_000),
                ThroughputTick(time: 0.80, bytes: 10_100_000),
                ThroughputTick(time: 1.30, bytes: 20_000_000),
                ThroughputTick(time: 2.50, bytes: 21_440_000),
                ThroughputTick(time: 3.80, bytes: 23_000_000)
            ]
        )

        let throttledSample = ThroughputCalculator.calculateSingleStream(trace: throttledTrace)
        #expect(throttledSample.isBurstThrottled)
        #expect((throttledSample.peakEarlyMBps ?? 0) > 12.0)
        #expect((throttledSample.tailSteadyMBps ?? 99) < 2.0)
        #expect(throttledSample.megabytesPerSecond < 2.0)
    }

    @Test func parallelStreamsExcludeHandshakeOverhead() {
        let traces = (0..<4).map { idx in
            let fb = 0.80 + Double(idx) * 0.02
            return StreamTrace(
                launchTime: 0.0,
                firstByteTime: fb,
                endTime: 3.80,
                totalBytes: 15_000_000,
                ticks: [
                    ThroughputTick(time: fb, bytes: 100_000),
                    ThroughputTick(time: 1.55, bytes: 3_750_000),
                    ThroughputTick(time: 2.55, bytes: 8_750_000),
                    ThroughputTick(time: 3.80, bytes: 15_000_000)
                ]
            )
        }

        let result = ThroughputCalculator.calculateParallelStreams(traces: traces, expectedStreams: 4)
        #expect(result.successfulStreams == 4)
        #expect(abs(result.megabytesPerSecond - 20.0) < 0.2)
    }

    @Test func routeCaptureGateResolvesWithoutDeadlock() async {
        let gate = RouteCaptureGate()
        #expect(!gate.isResolved)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gate.waitOrTimeout(maxWaitMs: 300) {
                cont.resume()
            }
            gate.resolve()
        }
        #expect(gate.isResolved)
    }
}
