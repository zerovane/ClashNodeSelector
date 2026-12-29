import Foundation
import Testing
@testable import ClashNodeSelectorCore

@Suite("Mihomo Topology & Snapshot Parser Tests")
struct MihomoClientTests {
    @Test func nestedSelectorResolvesChainAndDedicatedSubGroupFlag() throws {
        let versionObj: [String: Any] = ["version": "v1.18.9"]
        let configObj: [String: Any] = [
            "mixed-port": 7897,
            "mode": "rule",
            "authentication": ["alice:p@ss"]
        ]
        let proxiesObj: [String: Any] = [
            "proxies": [
                "PROXY": [
                    "type": "Selector",
                    "now": "HK-Group",
                    "all": ["HK-Group", "Auto", "DIRECT"]
                ],
                "HK-Group": [
                    "type": "Selector",
                    "now": "HK-01",
                    "all": ["HK-01", "HK-02"]
                ],
                "OpenAI": [
                    "type": "Selector",
                    "now": "SG-01",
                    "all": ["SG-01", "HK-01"]
                ],
                "Auto": [
                    "type": "URLTest",
                    "now": "HK-01",
                    "all": ["HK-01", "HK-02"]
                ],
                "HK-01": ["type": "Shadowsocks"],
                "HK-02": ["type": "VLESS"],
                "SG-01": ["type": "Trojan"],
                "DIRECT": ["type": "Direct"]
            ]
        ]
        let rulesObj: [String: Any] = [
            "rules": [
                ["type": "DOMAIN-SUFFIX", "payload": "openai.com", "proxy": "OpenAI"],
                ["type": "MATCH", "payload": "", "proxy": "PROXY"]
            ]
        ]

        let snapshot = try SnapshotParser.buildSnapshot(
            versionObject: versionObj,
            configObject: configObj,
            proxiesObject: proxiesObj,
            rulesObject: rulesObj,
            speedHost: "speed.cloudflare.com",
            controllerDescription: "Unix Socket"
        )

        #expect(snapshot.activeGroupName == "HK-Group")
        #expect(snapshot.nodes.map(\.name) == ["HK-01", "HK-02"])
        #expect(snapshot.proxyAddress == "http://alice:p%40ss@127.0.0.1:7897")
        #expect(snapshot.directRuleWarning == nil)

        let proxyTop = snapshot.groups.first(where: { $0.name == "PROXY" })
        #expect(proxyTop?.resolvedChain == ["PROXY", "HK-Group", "HK-01"])
        #expect(proxyTop?.isDedicatedSubGroup == false)

        let aiGroup = snapshot.groups.first(where: { $0.name == "OpenAI" })
        #expect(aiGroup?.isDedicatedSubGroup == true)
    }

    @Test func directModeAndRuleSetAppleDirectGenerateWarnings() throws {
        let proxiesObj: [String: Any] = [
            "proxies": [
                "GLOBAL": [
                    "type": "Selector",
                    "now": "US-01",
                    "all": ["US-01"]
                ],
                "节点选择": [
                    "type": "Selector",
                    "now": "US-01",
                    "all": ["US-01"]
                ],
                "US-01": ["type": "Trojan"]
            ]
        ]

        let directModeSnapshot = try SnapshotParser.buildSnapshot(
            versionObject: ["version": "v1.18"],
            configObject: ["socks-port": 7898, "mode": "direct"],
            proxiesObject: proxiesObj,
            rulesObject: nil,
            speedHost: "speed.cloudflare.com",
            controllerDescription: "HTTP"
        )
        #expect(directModeSnapshot.directRuleWarning != nil)
        #expect(directModeSnapshot.proxyAddress == "socks5h://127.0.0.1:7898")

        // Verify RULE mode deprioritizes GLOBAL and detects RULE-SET apple -> DIRECT!
        let appleRuleSetSnapshot = try SnapshotParser.buildSnapshot(
            versionObject: ["version": "v1.19"],
            configObject: ["mixed-port": 7897, "mode": "rule"],
            proxiesObject: proxiesObj,
            rulesObject: [
                "rules": [
                    ["type": "RULE-SET", "payload": "apple", "proxy": "DIRECT"],
                    ["type": "MATCH", "payload": "", "proxy": "节点选择"]
                ]
            ],
            speedHost: "mensura.cdn-apple.com",
            controllerDescription: "Unix Socket"
        )
        #expect(appleRuleSetSnapshot.activeGroupName == "节点选择")
        #expect(appleRuleSetSnapshot.directRuleWarning?.contains("DIRECT") == true)
    }
}
