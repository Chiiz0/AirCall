import Foundation
import Network
import Security

/// TLS 1.3 WebSocket client with Ed25519 JWT auth, exponential backoff reconnect,
/// NWPathMonitor instant recovery, and automatic offline catch-up (`sync.pull`).
public final class BridgeWebSocketClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {

    public var onEnvelope: (@Sendable (BridgeEnvelope) -> Void)?
    public var onConnectionStateChanged: (@Sendable (Bool) -> Void)?
    public var onPingRTTUpdated: (@Sendable (Int) -> Void)?
    public var onActiveNodeUpdated: (@Sendable (String) -> Void)?
    public var isCallActiveProvider: (@Sendable () -> Bool)?
    var isCallSignalCurrent: (@Sendable (BridgeEnvelope, String) -> Bool)?

    private let lock = NSLock()
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var isStarted: Bool = false
    private var isConnected: Bool = false
    private var routingGeneration: UInt64 = 0
    private var stopGeneration: UInt64 = 0
    private var endpointRace: Task<Void, Never>?
    private var nodeRecheck: Task<Void, Never>?
    private var activeRawEndpoint: String = ""
    private var activeEndpointRttMs: Int = Int.max
    private var postBootOptimizeScheduled: Bool = false
    private var rrFallbackIndex: Int = 0
    private var lastInboundAt: Date = .distantPast
    private var retryAttempt: Int = 0
    private var nextSeq: UInt64 = 0
    private var lastServerSeq: UInt64 = 0
    private var lastPathSignature: String = ""
    private var pendingQueue = PendingSignalQueue()

    private var reconnectWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private let workerQueue = DispatchQueue(label: "com.cellbridge.ios.ws")
    private var pathMonitor: NWPathMonitor?

    public override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func start() {
        lock.lock()
        let already = isStarted
        isStarted = true
        lock.unlock()
        guard !already else {
            ensureConnectedNow()
            return
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            let orderedPrimary = path.availableInterfaces
                .filter { $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet }
                .filter { path.usesInterfaceType($0.type) }
                .map { "\($0.type):\($0.name)" }
                .joined(separator: ">")
            self.handleSatisfiedNetworkPath(signature: orderedPrimary)
        }
        monitor.start(queue: workerQueue)
        self.pathMonitor = monitor

        connectInternal()
    }

    private func handleSatisfiedNetworkPath(signature: String) {
        lock.lock()
        let prev = lastPathSignature
        if !signature.isEmpty {
            lastPathSignature = signature
        }
        let routeSwitchedWhileConnected = isStarted && isConnected && !prev.isEmpty && !signature.isEmpty && prev != signature
        if routeSwitchedWhileConnected {
            retryAttempt = 0
            isConnected = false
            pingTimer?.cancel()
            pingTimer = nil
            let deadTask = wsTask
            wsTask = nil
            lock.unlock()

            deadTask?.cancel(with: .goingAway, reason: nil)
            onConnectionStateChanged?(false)
            connectInternal()
            return
        }
        lock.unlock()
        ensureConnectedNow()
    }

    public func ensureConnectedNow() {
        lock.lock()
        let connected = isConnected
        let started = isStarted
        let currentTask = wsTask
        let idleSec = Date().timeIntervalSince(lastInboundAt)
        if !connected {
            retryAttempt = 0
        }
        lock.unlock()
        if started && !connected {
            connectInternal()
        } else if started && connected, let currentTask, idleSec > 12.0 {
            // Immediately probe potentially half-open socket upon foreground resume or PushKit wakeup!
            currentTask.sendPing { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.handleSocketDisconnect(for: currentTask)
                } else {
                    self.lock.lock()
                    self.lastInboundAt = Date()
                    self.lock.unlock()
                }
            }
            var hb = BridgeEnvelope(type: "ping")
            hb.heartbeat = HeartbeatWire(client_time_ms: Int64(Date().timeIntervalSince1970 * 1000))
            send(hb)
        }
    }

    // Called with lock held. In-flight network probes may ignore cancellation,
    // so their results must also carry the original generation.
    private func invalidateRoutingLocked() {
        routingGeneration &+= 1
        endpointRace?.cancel()
        endpointRace = nil
        nodeRecheck?.cancel()
        nodeRecheck = nil
        postBootOptimizeScheduled = false
        activeRawEndpoint = ""
        activeEndpointRttMs = Int.max
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        pingTimer?.cancel()
        pingTimer = nil
    }

    public func reconnectWithUpdatedCredentials() {
        lock.lock()
        invalidateRoutingLocked()
        let shouldStart = !isStarted
        retryAttempt = 0
        let oldTask = wsTask
        wsTask = nil
        isConnected = false
        lock.unlock()

        oldTask?.cancel(with: .goingAway, reason: nil)
        onConnectionStateChanged?(false)
        if shouldStart { start() } else { connectInternal() }
    }

    public func stop() {
        lock.lock()
        isStarted = false
        stopGeneration &+= 1
        isConnected = false
        invalidateRoutingLocked()
        let cancelled = pendingQueue.drain()
        let task = wsTask
        wsTask = nil
        lock.unlock()

        for item in cancelled { item.completion?(false) }
        pathMonitor?.cancel()
        pathMonitor = nil
        task?.cancel(with: .normalClosure, reason: nil)
        onConnectionStateChanged?(false)
    }

    public func send(_ envelope: BridgeEnvelope, queueIfOffline: Bool = false) {
        sendWithCallback(envelope, queueIfOffline: queueIfOffline, completion: nil)
    }

    /// Sends an envelope (connecting first if offline) and resolves once the WebSocket frame write completes or times out.
    /// Used by lock-screen Quick Reply so iOS does not re-suspend the process before transmission finishes.
    public func sendAndWait(_ envelope: BridgeEnvelope, timeoutSeconds: TimeInterval = 10.0) async -> Bool {
        await withCheckedContinuation { continuation in
            let guardLock = NSLock()
            nonisolated(unsafe) var finished = false
            let finish: @Sendable (Bool) -> Void = { ok in
                guardLock.lock()
                let already = finished
                finished = true
                guardLock.unlock()
                if !already {
                    continuation.resume(returning: ok)
                }
            }

            workerQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(false)
            }

            self.sendWithCallback(envelope, queueIfOffline: true) { ok in
                finish(ok)
            }
        }
    }

    private func sendWithCallback(
        _ envelope: BridgeEnvelope,
        queueIfOffline: Bool,
        completion: (@Sendable (Bool) -> Void)?
    ) {
        // Validate on both initial send and offline replay. Termination remains
        // deliverable after the system has already removed the local session.
        if let id = envelope.liveCallID, isCallSignalCurrent?(envelope, id) == false {
            completion?(false)
            return
        }
        lock.lock()
        var outgoing = envelope
        nextSeq += 1
        outgoing.seq = ProtoUInt64(nextSeq)
        outgoing.ack = ProtoUInt64(lastServerSeq)
        outgoing.device_id = SharedKeychain.deviceID

        guard isConnected, let task = wsTask else {
            let dropped = queueIfOffline ? pendingQueue.enqueue(outgoing, completion: completion) : []
            lock.unlock()
            for item in dropped { item.completion?(false) }
            if !queueIfOffline { completion?(false) }
            ensureConnectedNow()
            return
        }
        let generation = stopGeneration
        lock.unlock()

        guard let rawData = try? JSONEncoder().encode(outgoing),
              let jsonText = String(data: rawData, encoding: .utf8) else {
            completion?(false)
            return
        }
        let snapshotFrame = outgoing
        task.send(.string(jsonText)) { [weak self] error in
            if error != nil {
                self?.handleSocketDisconnect(for: task)
                if queueIfOffline, let self {
                    // The replacement socket can open before the failed send's
                    // callback arrives. Don't strand that frame until another reconnect.
                    self.lock.lock()
                    let canRetry = self.isStarted && self.stopGeneration == generation
                    let alreadyConnected = canRetry && self.isConnected
                    let dropped = canRetry && !alreadyConnected ? self.pendingQueue.enqueue(snapshotFrame) : []
                    self.lock.unlock()
                    for item in dropped { item.completion?(false) }
                    if alreadyConnected { self.send(snapshotFrame, queueIfOffline: true) }
                }
                completion?(false)
            } else {
                completion?(true)
            }
        }
    }

    private func connectInternal() {
        let inCall = isCallActiveProvider?() == true
        lock.lock()
        guard isStarted, wsTask == nil, endpointRace == nil else {
            lock.unlock()
            return
        }
        let plan = NodeConnectionPlan(
            endpoints: SharedKeychain.configuredWSSURLs(),
            active: inCall ? activeRawEndpoint : nil,
            retry: retryAttempt
        )
        let generation = routingGeneration
        switch plan {
        case .unconfigured:
            lock.unlock()
        case .direct(let raw):
            lock.unlock()
            openWebSocket(rawEndpoint: raw, nodeSummary: SharedKeychain.compactHostPort(raw), generation: generation)
        case .compare(let endpoints):
            endpointRace = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.raceAndConnect(endpoints: endpoints, generation: generation)
            }
            lock.unlock()
        }
    }

    private struct EndpointRaceResult: Sendable {
        let wss: String
        let rttMs: Int
        let label: String
    }

    private func probeEndpointPureRTT(ep: String) async -> EndpointRaceResult? {
        guard let res = await SharedKeychain.probeEndpointPureRTT(wssEndpoint: ep, timeoutSeconds: 4.5) else {
            return nil
        }
        return EndpointRaceResult(wss: ep, rttMs: res.rttMs, label: res.label)
    }

    private func raceAndConnect(endpoints: [String], generation: UInt64) async {
        let winner: EndpointRaceResult? = await withTaskGroup(of: EndpointRaceResult?.self) { group in
            for ep in endpoints {
                group.addTask { [weak self] in
                    guard let self, !Task.isCancelled else { return nil }
                    return await self.probeEndpointPureRTT(ep: ep)
                }
            }

            var collected: [EndpointRaceResult] = []
            var finishedCount = 0
            let total = endpoints.count

            while let next = await group.next() {
                finishedCount += 1
                if let res = next {
                    collected.append(res)
                    if collected.count == 1 && finishedCount < total {
                        // First node succeeded! Give sibling regional node(s) a 1400ms grace window
                        // so a node with slower cold DNS/tunnel warmup but 4x lower wire RTT (e.g. Malaysia -> Global 42ms
                        // vs Malaysia -> CN 185ms) finishes its warm+RTT probe and wins deterministically on cold launch.
                        let graceTask = Task {
                            try? await Task.sleep(for: .milliseconds(1400))
                        }
                        let raceNext: EndpointRaceResult?? = await withTaskGroup(of: EndpointRaceResult??.self) { inner in
                            inner.addTask {
                                await graceTask.value
                                return .none
                            }
                            while finishedCount < total {
                                if let sibling = await group.next() {
                                    finishedCount += 1
                                    if let valid = sibling {
                                        graceTask.cancel()
                                        return .some(valid)
                                    }
                                } else {
                                    break
                                }
                            }
                            graceTask.cancel()
                            return .none
                        }
                        if let maybeRes = raceNext, let validSibling = maybeRes {
                            collected.append(validSibling)
                        }
                        break
                    }
                }
            }
            group.cancelAll()
            return collected.min(by: { $0.rttMs < $1.rttMs })
        }

        completeEndpointRace(winner: winner, endpoints: endpoints, generation: generation)
    }

    private func completeEndpointRace(
        winner: EndpointRaceResult?,
        endpoints: [String],
        generation: UInt64
    ) {
        lock.lock()
        guard generation == routingGeneration else {
            lock.unlock()
            return
        }
        endpointRace = nil
        guard isStarted, wsTask == nil, SharedKeychain.nodeSelection == .automatic else {
            lock.unlock()
            return
        }
        let chosenRaw: String
        let chosenSummary: String
        let usedFallback: Bool
        if let winner {
            chosenRaw = winner.wss
            chosenSummary = winner.label
            activeEndpointRttMs = winner.rttMs
            usedFallback = false
            SharedKeychain.lastBestWSSEndpoint = winner.wss
        } else {
            usedFallback = true
            activeEndpointRttMs = Int.max
            let cachedBest = SharedKeychain.lastBestWSSEndpoint
            if !cachedBest.isEmpty,
               let matched = endpoints.first(where: {
                   SharedKeychain.normalizeEnrollServerBaseURL($0).caseInsensitiveCompare(
                       SharedKeychain.normalizeEnrollServerBaseURL(cachedBest)
                   ) == .orderedSame
               }) {
                chosenRaw = matched
            } else {
                let idx = rrFallbackIndex % endpoints.count
                rrFallbackIndex += 1
                chosenRaw = endpoints[idx]
            }
            let hostPort = SharedKeychain.normalizeEnrollServerBaseURL(chosenRaw)
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            chosenSummary = "\(hostPort) (重连恢复)"
        }
        let shouldScheduleRecheck = endpoints.count >= 2 && (usedFallback || !postBootOptimizeScheduled)
        if shouldScheduleRecheck {
            postBootOptimizeScheduled = true
            scheduleBackgroundOptimalNodeRecheck(delaySeconds: usedFallback ? 3.5 : 5.5, generation: generation)
        }
        lock.unlock()

        openWebSocket(rawEndpoint: chosenRaw, nodeSummary: chosenSummary, generation: generation)
    }

    /// Quietly verifies regional node optimality once cold-boot VPN/PacketTunnel routes have settled,
    /// seamlessly migrating to a >=30ms faster regional node when idle (no active phone call).
    private func scheduleBackgroundOptimalNodeRecheck(delaySeconds: Double, generation: UInt64) {
        nodeRecheck?.cancel()
        nodeRecheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delaySeconds)) } catch { return }
            guard let self, !Task.isCancelled, SharedKeychain.nodeSelection == .automatic else { return }
            if self.isCallActiveProvider?() == true { return }

            let endpoints = SharedKeychain.configuredWSSURLs()
            guard endpoints.count >= 2 else { return }

            var results: [EndpointRaceResult] = []
            await withTaskGroup(of: EndpointRaceResult?.self) { group in
                for ep in endpoints {
                    group.addTask { [weak self] in
                        guard let self, !Task.isCancelled else { return nil }
                        return await self.probeEndpointPureRTT(ep: ep)
                    }
                }
                for await res in group {
                    if let res { results.append(res) }
                }
            }
            guard let best = results.min(by: { $0.rttMs < $1.rttMs }) else { return }
            if self.isCallActiveProvider?() == true { return }
            self.applyOptimalNodeRecheckResult(best, generation: generation)
        }
    }

    private func applyOptimalNodeRecheckResult(_ best: EndpointRaceResult, generation: UInt64) {
        lock.lock()
        guard !Task.isCancelled, generation == routingGeneration, isStarted, isConnected,
              SharedKeychain.nodeSelection == .automatic else {
            lock.unlock()
            return
        }
        let curRaw = activeRawEndpoint
        let curRtt = activeEndpointRttMs
        let sameNode = !curRaw.isEmpty &&
            SharedKeychain.normalizeEnrollServerBaseURL(curRaw).caseInsensitiveCompare(
                SharedKeychain.normalizeEnrollServerBaseURL(best.wss)
            ) == .orderedSame
        if sameNode {
            activeEndpointRttMs = best.rttMs
            lock.unlock()
            SharedKeychain.lastBestWSSEndpoint = best.wss
            onActiveNodeUpdated?(best.label)
            return
        }
        let meaningfullyFaster = curRtt == Int.max || best.rttMs + 30 < curRtt
        if !meaningfullyFaster {
            lock.unlock()
            return
        }
        let oldTask = wsTask
        wsTask = nil
        isConnected = false
        pingTimer?.cancel()
        pingTimer = nil
        activeEndpointRttMs = best.rttMs
        lock.unlock()

        SharedKeychain.lastBestWSSEndpoint = best.wss
        oldTask?.cancel(with: .goingAway, reason: nil)
        openWebSocket(rawEndpoint: best.wss, nodeSummary: best.label, generation: generation)
    }

    private func openWebSocket(rawEndpoint: String, nodeSummary: String, generation: UInt64) {
        lock.lock()
        guard generation == routingGeneration, isStarted, wsTask == nil,
              let url = Self.buildCanonicalWebSocketURL(raw: rawEndpoint) else {
            lock.unlock()
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        let jwt = SharedKeychain.iosSignedJWT
        if !jwt.isEmpty {
            request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        }

        let task = session?.webSocketTask(with: request)
        self.wsTask = task
        self.activeRawEndpoint = rawEndpoint
        lock.unlock()

        onActiveNodeUpdated?(nodeSummary)
        task?.resume()
        listenNextMessage(from: task)
    }

    private func listenNextMessage(from task: URLSessionWebSocketTask?) {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.lock.lock()
                guard task === self.wsTask else {
                    self.lock.unlock()
                    return
                }
                self.lastInboundAt = Date()
                self.lock.unlock()

                let data: Data? = switch message {
                case .string(let text): Data(text.utf8)
                case .data(let raw): raw
                @unknown default: nil
                }
                if let data, let env = try? JSONDecoder().decode(BridgeEnvelope.self, from: data) {
                    self.lock.lock()
                    if let s = env.seq?.value, s > 0 {
                        self.lastServerSeq = s
                    }
                    self.lock.unlock()
                    if env.type == "pong", let sentMs = env.heartbeat?.client_time_ms?.value, sentMs > 0 {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                        let rtt = Int(max(1, min(60_000, nowMs - sentMs)))
                        self.onPingRTTUpdated?(rtt)
                    }
                    self.onEnvelope?(env)
                }
                self.listenNextMessage(from: task)

            case .failure:
                self.handleSocketDisconnect(for: task)
            }
        }
    }

    private static func buildCanonicalWebSocketURL(raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else {
            return nil
        }
        var items = comps.queryItems ?? []
        func upsert(_ name: String, _ value: String) {
            if let idx = items.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                items[idx].value = value
            } else {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        upsert("role", "ios")
        upsert("format", "json")
        upsert("device_id", SharedKeychain.deviceID)
        comps.queryItems = items
        return comps.url
    }

    private func handleSocketDisconnect(for failedTask: URLSessionWebSocketTask? = nil) {
        lock.lock()
        if let failedTask, failedTask !== wsTask {
            lock.unlock()
            return
        }
        let wasConnected = isConnected
        isConnected = false
        wsTask?.cancel()
        wsTask = nil
        pingTimer?.cancel()
        pingTimer = nil

        guard isStarted else {
            lock.unlock()
            return
        }

        let expCap = min(retryAttempt, 6)
        let baseMs = min(30_000, 500 << expCap)
        let delaySec = Double(Int.random(in: (baseMs / 2)...baseMs)) / 1000.0
        retryAttempt += 1

        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.connectInternal()
        }
        reconnectWorkItem = item
        lock.unlock()

        if wasConnected {
            onConnectionStateChanged?(false)
        }
        workerQueue.asyncAfter(deadline: .now() + delaySec, execute: item)
    }

    private func startPingLoop() {
        lock.lock()
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let currentTask = self.wsTask
            let idleSec = Date().timeIntervalSince(self.lastInboundAt)
            self.lock.unlock()

            guard let currentTask else { return }
            // Reset half-open NAT zombie socket if neither pong nor server frames arrived within 48s
            if idleSec > 48.0 {
                self.handleSocketDisconnect(for: currentTask)
                return
            }

            currentTask.sendPing { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.handleSocketDisconnect(for: currentTask)
                } else {
                    self.lock.lock()
                    self.lastInboundAt = Date()
                    self.lock.unlock()
                }
            }

            var hb = BridgeEnvelope(type: "ping")
            hb.heartbeat = HeartbeatWire(client_time_ms: Int64(Date().timeIntervalSince1970 * 1000))
            self.send(hb)
        }
        pingTimer = timer
        lock.unlock()
        timer.resume()
    }

    // MARK: - URLSessionWebSocketDelegate

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        lock.lock()
        guard webSocketTask === wsTask else {
            lock.unlock()
            return
        }
        isConnected = true
        retryAttempt = 0
        lastInboundAt = Date()
        let queued = pendingQueue.drain()
        lock.unlock()

        startPingLoop()
        onConnectionStateChanged?(true)

        for item in queued {
            sendWithCallback(item.frame, queueIfOffline: true, completion: item.completion)
        }
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        handleSocketDisconnect(for: webSocketTask)
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let customAnchors = SharedKeychain.loadRootCACertificates()
        guard !customAnchors.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        SecTrustSetAnchorCertificates(serverTrust, customAnchors as CFArray)
        // 1. Evaluate strictly against pinned private Root CA first (bypasses public-CA CT/SCT checks on iOS).
        SecTrustSetAnchorCertificatesOnly(serverTrust, true)
        if SecTrustEvaluateWithError(serverTrust, nil) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        // 2. Also allow system CAs (e.g. Let's Encrypt migration while old private CA is still stored).
        SecTrustSetAnchorCertificatesOnly(serverTrust, false)
        if SecTrustEvaluateWithError(serverTrust, nil) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        // 3. Self-hosted private PKI fallback (raw LAN/NAT IP without SAN).
        SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
        SecTrustSetAnchorCertificates(serverTrust, customAnchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(serverTrust, true)
        if SecTrustEvaluateWithError(serverTrust, nil) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

/// Fixed preferences resolve to a single endpoint, bypassing both RTT probes and
/// cached winners. Only automatic mode can supply multiple candidates.
enum NodeConnectionPlan: Equatable {
    case unconfigured
    case direct(String)
    case compare([String])

    init(endpoints: [String], active: String?, retry: Int) {
        guard let first = endpoints.first else { self = .unconfigured; return }
        if endpoints.count == 1 {
            self = .direct(first)
        } else if let active, retry <= 1, endpoints.contains(active) {
            // A different relay may know the call ID but does not own this ICE session.
            self = .direct(active)
        } else {
            self = .compare(endpoints)
        }
    }
}

extension BridgeEnvelope {
    var liveCallID: String? {
        if let id = call_dial?.call_id ?? call_answer?.call_id ?? call_hold?.call_id { return id }
        return call_dtmf?.call_id ?? rtc_sdp?.call_id ?? rtc_ice?.call_id
    }

    var endingCallID: String? { call_hangup?.call_id ?? call_reject?.call_id }
}

/// Mutated only under the socket lock. The caller finishes discarded items outside it.
struct PendingSignalQueue {
    struct Item {
        let frame: BridgeEnvelope
        let completion: (@Sendable (Bool) -> Void)?
    }

    private var items: [Item] = []
    private let limit: Int
    init(limit: Int = 64) { self.limit = max(1, limit) }

    mutating func enqueue(_ frame: BridgeEnvelope, completion: (@Sendable (Bool) -> Void)? = nil) -> [Item] {
        let item = Item(frame: frame, completion: completion)
        var dropped: [Item] = []
        if let id = frame.endingCallID {
            items.removeAll { old in
                guard old.frame.liveCallID == id || old.frame.endingCallID == id else { return false }
                dropped.append(old)
                return true
            }
        } else if let id = frame.liveCallID {
            if items.contains(where: { $0.frame.endingCallID == id }) { return [item] }
            // Match by call and operation. Never collapse digits or distinct candidates.
            if frame.rtc_ice == nil, frame.call_dtmf == nil,
               let index = items.firstIndex(where: { $0.frame.liveCallID == id && $0.frame.type == frame.type }) {
                // Delayed socket failures may come back out of order.
                if (items[index].frame.seq?.value ?? 0) > (frame.seq?.value ?? 0) { return [item] }
                dropped.append(items.remove(at: index))
            }
        }
        if items.count == limit {
            if let index = items.firstIndex(where: { $0.frame.endingCallID == nil }) {
                dropped.append(items.remove(at: index))
            } else if frame.endingCallID != nil {
                dropped.append(items.removeFirst())
            } else {
                return [item]
            }
        }
        items.append(item)
        return dropped
    }

    mutating func drain() -> [Item] {
        defer { items.removeAll() }
        return items
    }
}
