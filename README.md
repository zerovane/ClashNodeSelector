# Clash Node Selector (Clash 节点测速顾问)

A native macOS workbench and Menu Bar assistant for evaluating the real-world responsiveness (HTTPS TTFB), sustained throughput, burst-throttle stability, and service unlock status of proxy nodes exposed by a local Clash Verge / Mihomo core.

## Core Capabilities (v0.5)

1. **Real User-Experience Benchmark Engine (Zero Fake-Ping Bias)**
   - **Real HTTPS TTFB & Target Service RTT**: Replaces empty-packet `gstatic.com/generate_204` delay dominance with real end-to-end HTTPS Time-To-First-Byte (`ttfbMs`) and target service probe RTT (`OpenAI`, `Gemini`, `GitHub API`, `YouTube`, `TikTok`, `Disney+`, `Telegram`).
   - **Honest Data-Plane Scoring**: Unverified ping-only nodes never receive inflated estimate scores or top recommendations (`待测` until verified data-plane throughput passes).
   - **3.3s Sustained Single-Stream & Burst-Throttle Detection**: Trims TCP slow-start warmup, compares early peak vs tail sustained throughput to expose airport token-bucket speed drops (`突发掉速`), and keeps primary speed columns strictly apples-to-apples across all tested nodes.
2. **Zero-Race Route Verification & Pre-Flight Self-Check**
   - **`RouteCaptureGate` & `< 16 KB` Probe Suspend**: Freezes stream termination briefly until `/connections` verifies the exact proxy chain so ultra-fast nodes (`50+ MB/s`) never fail route checks due to fast completion.
   - **Automatic `DIRECT` Fallback & Sub-Group Carrier Bridging**: Pre-flight route check detects `RULE-SET` / `GEOSITE` `DIRECT` hijacks (e.g., `Apple CDN` in domestic rule sets) and automatically falls back across **Cloudflare**, **Apple CDN**, and **CacheFly**, while temporarily bridging outer Selector groups when benchmarking sub-groups and restoring all touched groups atomically.
3. **Stratified Multi-Region Sampling & High-Multiplier Guard**
   - Round-robin samples candidates across region buckets (`HK`, `TW`, `JP`, `SG`, `US`, `KR`, `EU`, etc.) so nearby low-ping congested clusters never crowd out high-bandwidth overseas routes.
   - Noise-sanitized multiplier parser automatically skips batch downloads on `> 1.5x` nodes and caps manual single-node high-multiplier tests at `8 MB`.
4. **Streamlined Workbench + Menu Bar Assistant**
   - Compact 3-section workbench (`minWidth: 760pt`) with explicit scope selector (`均衡测 8/12/20/35 个`, `测筛选`, `测全部`), instant switching with one-click **Undo**, and persistent Menu Bar popover.

## Build, Test & Package

```sh
swift test
swift build -c release
./scripts/package_app.sh --install
```

`./scripts/package_app.sh --install` builds `Clash测速助手.app`, signs it ad-hoc, and installs it to `~/Applications/Clash测速助手.app`.
