import Foundation
#if canImport(CFNetwork)
import CFNetwork
#endif

public struct ProxyConfiguration: Equatable, Sendable {
    public enum Scheme: String, Equatable, Sendable {
        case http
        case socks5
    }

    public let scheme: Scheme
    public let host: String
    public let port: Int
    public let username: String?
    public let password: String?

    public var connectionProxyDictionary: [AnyHashable: Any] {
        #if canImport(CFNetwork)
        switch scheme {
        case .http:
            return [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: host,
                kCFNetworkProxiesHTTPPort as String: port,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: host,
                kCFNetworkProxiesHTTPSPort as String: port
            ]
        case .socks5:
            return [
                kCFNetworkProxiesSOCKSEnable as String: true,
                kCFNetworkProxiesSOCKSProxy as String: host,
                kCFNetworkProxiesSOCKSPort as String: port
            ]
        }
        #else
        switch scheme {
        case .http:
            return [
                "HTTPEnable": 1,
                "HTTPProxy": host,
                "HTTPPort": port,
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": port
            ]
        case .socks5:
            return [
                "SOCKSEnable": 1,
                "SOCKSProxy": host,
                "SOCKSPort": port
            ]
        }
        #endif
    }

    public var basicProxyAuthorizationHeader: String? {
        guard scheme == .http, let username, !username.isEmpty else { return nil }
        let raw = "\(username):\(password ?? "")"
        return "Basic \(Data(raw.utf8).base64EncodedString())"
    }

    public static func parse(_ proxyAddress: String) throws -> ProxyConfiguration {
        let trimmed = proxyAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty,
              let port = components.port,
              port > 0 else {
            throw MihomoError.invalidResponse("本地代理地址格式无效：\(proxyAddress)")
        }

        let scheme: Scheme
        switch rawScheme {
        case "http", "https":
            scheme = .http
        case "socks5", "socks5h", "socks":
            scheme = .socks5
        default:
            throw MihomoError.invalidResponse("不支持的本地代理协议：\(rawScheme)")
        }

        let user = components.percentEncodedUser.flatMap { $0.removingPercentEncoding ?? $0 }
        let pass = components.percentEncodedPassword.flatMap { $0.removingPercentEncoding ?? $0 }
        return ProxyConfiguration(
            scheme: scheme,
            host: host,
            port: port,
            username: (user?.isEmpty == true) ? nil : user,
            password: pass
        )
    }
}

/// Synchronizes high-speed stream termination with `/connections` route verification so fast nodes never close before snapshot capture.
public final class RouteCaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var waiters: [@Sendable () -> Void] = []

    public init() {}

    public var isResolved: Bool {
        lock.withLock { resolved }
    }

    public func resolve() {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            guard !resolved else { return [] }
            resolved = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        for cb in callbacks {
            cb()
        }
    }

    public func waitOrTimeout(maxWaitMs: Int = 360, action: @escaping @Sendable () -> Void) {
        let runImmediately: Bool = lock.withLock {
            if resolved {
                return true
            }
            waiters.append(action)
            return false
        }
        if runImmediately {
            action()
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(maxWaitMs)) { [weak self] in
            self?.resolve()
        }
    }
}

public final class HoldProbeHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var errorText: String?
    private var finished = false

    fileprivate init() {}

    fileprivate func attach(session: URLSession, task: URLSessionDataTask) {
        lock.withLock {
            self.session = session
            self.task = task
        }
    }

    fileprivate func markCompleted(error: Error?) {
        lock.withLock {
            finished = true
            if let error, (error as NSError).code != NSURLErrorCancelled {
                errorText = error.localizedDescription
            }
        }
    }

    public var isRunning: Bool {
        lock.withLock { !finished }
    }

    public func latestErrorDescription() -> String {
        lock.withLock { errorText ?? "" }
    }

    public func cancel() {
        let (activeTask, activeSession) = lock.withLock { () -> (URLSessionDataTask?, URLSession?) in
            finished = true
            let t = task
            let s = session
            task = nil
            session = nil
            return (t, s)
        }
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }
}

public struct DownloadRunner: Sendable {
    public init() {}

    public func streamDownload(
        url: String,
        proxyAddress: String,
        targetActiveDuration: Double,
        maxBytes: Double,
        maxWallTime: Int = 25,
        earlyAbortBelowBytesPerSec: Double? = nil,
        routeCaptureGate: RouteCaptureGate? = nil,
        onConnectionActive: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (_ bytes: Double, _ instantBytesPerSec: Double?) -> Void)? = nil
    ) async throws -> StreamTrace {
        guard let targetURL = URL(string: url) else {
            throw MihomoError.invalidResponse("无效测速 URL：\(url)")
        }
        let proxyConfig = try ProxyConfiguration.parse(proxyAddress)
        let launchTime = ProcessInfo.processInfo.systemUptime

        let delegate = StreamingSessionDelegate(
            proxyConfig: proxyConfig,
            launchTime: launchTime,
            targetActiveDuration: targetActiveDuration,
            maxBytes: maxBytes,
            earlyAbortBelowBytesPerSec: earlyAbortBelowBytesPerSec,
            routeCaptureGate: routeCaptureGate,
            onConnectionActive: onConnectionActive,
            onProgress: onProgress
        )

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.connectionProxyDictionary = proxyConfig.connectionProxyDictionary
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.urlCache = nil
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = 8
        sessionConfig.timeoutIntervalForResource = TimeInterval(maxWallTime)

        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: TimeInterval(maxWallTime))
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let proxyAuth = proxyConfig.basicProxyAuthorizationHeader {
            request.setValue(proxyAuth, forHTTPHeaderField: "Proxy-Authorization")
        }

        let task = session.dataTask(with: request)
        delegate.bind(task: task, session: session, maxWallTime: TimeInterval(maxWallTime))

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation)
            }
        } onCancel: {
            delegate.cancelExternally()
        }
    }

    public func startRouteProbeStream(
        url: String,
        proxyAddress: String
    ) throws -> HoldProbeHandle {
        guard let targetURL = URL(string: url) else {
            throw MihomoError.invalidResponse("无效探测 URL：\(url)")
        }
        let proxyConfig = try ProxyConfiguration.parse(proxyAddress)
        let handle = HoldProbeHandle()
        let delegate = ProbeHoldDelegate(proxyConfig: proxyConfig, handle: handle)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.connectionProxyDictionary = proxyConfig.connectionProxyDictionary
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.urlCache = nil
        sessionConfig.httpCookieStorage = nil
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = 6
        sessionConfig.timeoutIntervalForResource = 9

        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 9)
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let proxyAuth = proxyConfig.basicProxyAuthorizationHeader {
            request.setValue(proxyAuth, forHTTPHeaderField: "Proxy-Authorization")
        }

        let task = session.dataTask(with: request)
        handle.attach(session: session, task: task)
        task.resume()
        return handle
    }
}

private final class ProbeHoldDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let proxyConfig: ProxyConfiguration
    private weak var handle: HoldProbeHandle?
    private var suspendedOnFirstChunk = false

    init(proxyConfig: ProxyConfiguration, handle: HoldProbeHandle) {
        self.proxyConfig = proxyConfig
        self.handle = handle
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.isProxy(),
           let user = proxyConfig.username {
            if challenge.previousFailureCount == 0 {
                completionHandler(.useCredential, URLCredential(user: user, password: proxyConfig.password ?? "", persistence: .forSession))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        // Freeze the TCP stream immediately after the first data chunk (~1-16 KB) so the connection
        // stays alive in Mihomo `/connections` for route inspection without downloading a full megabyte!
        let shouldSuspend = lock.withLock { () -> Bool in
            guard !suspendedOnFirstChunk else { return false }
            suspendedOnFirstChunk = true
            return true
        }
        if shouldSuspend {
            dataTask.suspend()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handle?.markCompleted(error: error)
        session.finishTasksAndInvalidate()
    }
}

private final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private enum StopReason: Equatable {
        case completed
        case timeWindowReached
        case byteBudgetReached
        case httpError(Int)
        case cancelled
    }

    private let lock = NSLock()
    private let proxyConfig: ProxyConfiguration
    private let launchTime: Double
    private let targetActiveDuration: Double
    private let maxBytes: Double
    private let earlyAbortBelowBytesPerSec: Double?
    private let routeCaptureGate: RouteCaptureGate?
    private let onConnectionActive: (@Sendable () -> Void)?
    private let onProgress: (@Sendable (_ bytes: Double, _ instantBytesPerSec: Double?) -> Void)?

    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var timer: DispatchSourceTimer?
    private var continuation: CheckedContinuation<StreamTrace, Error>?

    private var firstByteTime: Double?
    private var endTime: Double
    private var frozenMetrics: (totalBytes: Double, firstByte: Double, endTime: Double, ticks: [ThroughputTick])?
    private var totalBytes: Double = 0
    private var ticks: [ThroughputTick] = []
    private var lastReportTime: Double = 0
    private var notifiedActive = false
    private var stopReason: StopReason = .completed
    private var stopIssued = false
    private var resumed = false

    init(
        proxyConfig: ProxyConfiguration,
        launchTime: Double,
        targetActiveDuration: Double,
        maxBytes: Double,
        earlyAbortBelowBytesPerSec: Double?,
        routeCaptureGate: RouteCaptureGate?,
        onConnectionActive: (@Sendable () -> Void)?,
        onProgress: (@Sendable (_ bytes: Double, _ instantBytesPerSec: Double?) -> Void)?
    ) {
        self.proxyConfig = proxyConfig
        self.launchTime = launchTime
        self.endTime = launchTime
        self.targetActiveDuration = targetActiveDuration
        self.maxBytes = maxBytes
        self.earlyAbortBelowBytesPerSec = earlyAbortBelowBytesPerSec
        self.routeCaptureGate = routeCaptureGate
        self.onConnectionActive = onConnectionActive
        self.onProgress = onProgress
    }

    func bind(task: URLSessionDataTask, session: URLSession, maxWallTime: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(80))
        timer.setEventHandler { [weak self] in
            self?.checkTimeouts(maxWallTime: maxWallTime)
        }

        lock.withLock {
            self.task = task
            self.session = session
            self.timer = timer
        }
    }

    func start(continuation: CheckedContinuation<StreamTrace, Error>) {
        let (shouldCancelImmediately, activeTask, activeTimer) = lock.withLock { () -> (Bool, URLSessionDataTask?, DispatchSourceTimer?) in
            self.continuation = continuation
            return (self.stopReason == .cancelled, self.task, self.timer)
        }

        if shouldCancelImmediately {
            finishOnce(with: .failure(CancellationError()))
            return
        }

        activeTimer?.resume()
        activeTask?.resume()
    }

    func cancelExternally() {
        requestStop(reason: .cancelled)
    }

    private func checkTimeouts(maxWallTime: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        let (fb, bytes, elapsedWall) = lock.withLock { (firstByteTime, totalBytes, now - launchTime) }
        if let fb {
            let activeDt = now - fb
            if activeDt >= targetActiveDuration {
                requestStop(reason: .timeWindowReached, freezeAt: now)
                return
            }
            if let floorRate = earlyAbortBelowBytesPerSec,
               activeDt >= 1.85,
               (bytes / activeDt) < floorRate {
                requestStop(reason: .timeWindowReached, freezeAt: now)
                return
            }
        }
        if elapsedWall >= maxWallTime {
            requestStop(reason: fb != nil ? .timeWindowReached : .completed, freezeAt: now)
        }
    }

    private func requestStop(reason: StopReason, freezeAt: Double? = nil) {
        let action: (task: URLSessionDataTask?, waitForGate: Bool) = lock.withLock {
            if case .completed = stopReason {
                stopReason = reason
            } else if case .cancelled = reason {
                stopReason = .cancelled
            }
            guard !stopIssued else {
                // If externally cancelled while suspended waiting for RouteCaptureGate, force cancel right away.
                if case .cancelled = reason {
                    return (task, false)
                }
                return (nil, false)
            }
            stopIssued = true

            if frozenMetrics == nil, totalBytes > 0 {
                let effectiveEnd = max(endTime, freezeAt ?? endTime)
                let fb = firstByteTime ?? effectiveEnd
                var finalTicks = ticks
                if (finalTicks.last?.bytes ?? 0) < totalBytes {
                    finalTicks.append(ThroughputTick(time: effectiveEnd, bytes: totalBytes))
                }
                frozenMetrics = (totalBytes, fb, effectiveEnd, finalTicks)
            }

            let needsGateWait: Bool
            switch reason {
            case .timeWindowReached, .byteBudgetReached:
                needsGateWait = (routeCaptureGate != nil && routeCaptureGate?.isResolved == false)
            case .completed, .httpError, .cancelled:
                needsGateWait = false
            }
            return (task, needsGateWait)
        }

        guard let taskToControl = action.task else { return }
        if action.waitForGate, let gate = routeCaptureGate {
            // Pause receiving bytes immediately so fast nodes stay visible in Mihomo `/connections`
            // for up to 360ms without distorting throughput timestamps or consuming extra quota.
            taskToControl.suspend()
            gate.waitOrTimeout(maxWaitMs: 360) {
                taskToControl.cancel()
            }
        } else {
            taskToControl.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.isProxy(),
           let user = proxyConfig.username {
            if challenge.previousFailureCount == 0 {
                let cred = URLCredential(user: user, password: proxyConfig.password ?? "", persistence: .forSession)
                completionHandler(.useCredential, cred)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            requestStop(reason: .httpError(http.statusCode))
            completionHandler(.cancel)
            return
        }

        let fireActive: Bool = lock.withLock {
            guard !notifiedActive else { return false }
            notifiedActive = true
            return true
        }
        if fireActive {
            onConnectionActive?()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var stopTrigger: StopReason?
        var progressSnapshot: (Double, Double?)?
        var fireActive = false

        lock.withLock {
            guard !stopIssued else { return }
            if !notifiedActive {
                notifiedActive = true
                fireActive = true
            }
            totalBytes += Double(data.count)
            endTime = now
            if firstByteTime == nil {
                firstByteTime = now
            }
            if ticks.isEmpty || (now - (ticks.last?.time ?? 0)) >= 0.04 {
                ticks.append(ThroughputTick(time: now, bytes: totalBytes))
            }
            if let fb = firstByteTime {
                let activeDt = now - fb
                if totalBytes >= maxBytes {
                    stopTrigger = .byteBudgetReached
                } else if activeDt >= targetActiveDuration {
                    stopTrigger = .timeWindowReached
                } else if let floorRate = earlyAbortBelowBytesPerSec,
                          activeDt >= 1.85,
                          (totalBytes / activeDt) < floorRate {
                    stopTrigger = .timeWindowReached
                }
                if now - lastReportTime >= 0.16 {
                    lastReportTime = now
                    if activeDt >= 0.20 {
                        progressSnapshot = (totalBytes, totalBytes / activeDt)
                    }
                }
            }
        }

        if fireActive {
            onConnectionActive?()
        }
        if let progressSnapshot {
            onProgress?(progressSnapshot.0, progressSnapshot.1)
        }
        if let stopTrigger {
            requestStop(reason: stopTrigger, freezeAt: now)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let snapshot: (StopReason, Double, Double, Double, [ThroughputTick]) = lock.withLock {
            if let frozen = frozenMetrics {
                return (stopReason, frozen.totalBytes, frozen.firstByte, frozen.endTime, frozen.ticks)
            }
            let fb = firstByteTime ?? endTime
            var finalTicks = ticks
            if totalBytes > 0, (finalTicks.last?.bytes ?? 0) < totalBytes {
                finalTicks.append(ThroughputTick(time: endTime, bytes: totalBytes))
            }
            return (stopReason, totalBytes, fb, endTime, finalTicks)
        }

        let (reason, bytes, firstByte, finalEnd, finalTicks) = snapshot

        switch reason {
        case .cancelled:
            finishOnce(with: .failure(CancellationError()))
        case .httpError(let code):
            finishOnce(with: .failure(MihomoError.commandFailed("测速源返回 HTTP \(code)")))
        case .timeWindowReached, .byteBudgetReached:
            if bytes > 0 {
                finishOnce(with: .success(StreamTrace(
                    launchTime: launchTime,
                    firstByteTime: firstByte,
                    endTime: finalEnd,
                    totalBytes: bytes,
                    ticks: finalTicks
                )))
            } else {
                finishOnce(with: .failure(MihomoError.invalidDownloadResponse))
            }
        case .completed:
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    finishOnce(with: .failure(CancellationError()))
                } else if bytes > 0 && nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                    finishOnce(with: .success(StreamTrace(
                        launchTime: launchTime,
                        firstByteTime: firstByte,
                        endTime: finalEnd,
                        totalBytes: bytes,
                        ticks: finalTicks
                    )))
                } else {
                    finishOnce(with: .failure(MihomoError.commandFailed(error.localizedDescription)))
                }
            } else if bytes > 0 {
                finishOnce(with: .success(StreamTrace(
                    launchTime: launchTime,
                    firstByteTime: firstByte,
                    endTime: finalEnd,
                    totalBytes: bytes,
                    ticks: finalTicks
                )))
            } else {
                finishOnce(with: .failure(MihomoError.invalidDownloadResponse))
            }
        }
    }

    private func finishOnce(with result: Result<StreamTrace, Error>) {
        let (cont, activeTimer, activeSession) = lock.withLock { () -> (CheckedContinuation<StreamTrace, Error>?, DispatchSourceTimer?, URLSession?) in
            guard !resumed else { return (nil, nil, nil) }
            resumed = true
            let c = continuation
            let t = timer
            let s = session
            continuation = nil
            timer = nil
            session = nil
            task = nil
            return (c, t, s)
        }
        activeTimer?.cancel()
        activeSession?.finishTasksAndInvalidate()
        guard let cont else { return }
        switch result {
        case .success(let trace):
            cont.resume(returning: trace)
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }
}
