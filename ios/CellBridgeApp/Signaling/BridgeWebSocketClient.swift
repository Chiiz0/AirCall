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

    private let lock = NSLock()
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var isStarted: Bool = false
    private var isConnected: Bool = false
    private var isRacingEndpoints: Bool = false
    private var rrFallbackIndex: Int = 0
    private var lastInboundAt: Date = .distantPast
    private var retryAttempt: Int = 0
    private var nextSeq: UInt64 = 0
    private var lastServerSeq: UInt64 = 0
    private var lastPathSignature: String = ""
    private var pendingQueue: [BridgeEnvelope] = []
    private var pendingSendCompletions: [@Sendable (Bool) -> Void] = []
    private let maxPendingQueueSize: Int = 64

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

    public func reconnectWithUpdatedCredentials() {
        lock.lock()
        retryAttempt = 0
        let oldTask = wsTask
        wsTask = nil
        isConnected = false
        lock.unlock()

        oldTask?.cancel(with: .goingAway, reason: nil)
        onConnectionStateChanged?(false)
        connectInternal()
    }

    public func stop() {
        lock.lock()
        isStarted = false
        isConnected = false
        isRacingEndpoints = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        pingTimer?.cancel()
        pingTimer = nil
        let task = wsTask
        wsTask = nil
        lock.unlock()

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
        lock.lock()
        var outgoing = envelope
        nextSeq += 1
        outgoing.seq = ProtoUInt64(nextSeq)
        outgoing.ack = ProtoUInt64(lastServerSeq)
        outgoing.device_id = SharedKeychain.deviceID

        guard isConnected, let task = wsTask else {
            if queueIfOffline {
                if pendingQueue.count >= maxPendingQueueSize {
                    pendingQueue.removeFirst()
                }
                pendingQueue.append(outgoing)
                if let completion {
                    pendingSendCompletions.append(completion)
                }
            } else {
                completion?(false)
            }
            lock.unlock()
            ensureConnectedNow()
            return
        }
        lock.unlock()

        guard let rawData = try? JSONEncoder().encode(outgoing),
              let jsonText = String(data: rawData, encoding: .utf8) else {
            completion?(false)
            return
        }
        let snapshotFrame = outgoing
        task.send(.string(jsonText)) { [weak self] error in
            if error != nil {
                if queueIfOffline, let self {
                    self.lock.lock()
                    if self.pendingQueue.count >= self.maxPendingQueueSize {
                        self.pendingQueue.removeFirst()
                    }
                    self.pendingQueue.append(snapshotFrame)
                    self.lock.unlock()
                }
                completion?(false)
                self?.handleSocketDisconnect(for: task)
            } else {
                completion?(true)
            }
        }
    }

    private func connectInternal() {
        lock.lock()
        guard isStarted, wsTask == nil, !isRacingEndpoints else {
            lock.unlock()
            return
        }
        let endpoints = SharedKeychain.configuredWSSURLs()
        guard !endpoints.isEmpty else {
            lock.unlock()
            return
        }

        if endpoints.count == 1 {
            let raw = endpoints[0]
            lock.unlock()
            let hostLabel = SharedKeychain.normalizeEnrollServerBaseURL(raw)
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            openWebSocket(rawEndpoint: raw, nodeSummary: hostLabel)
            return
        }

        isRacingEndpoints = true
        lock.unlock()

        Task { [weak self] in
            guard let self else { return }
            await self.raceAndConnect(endpoints: endpoints)
        }
    }

    private func raceAndConnect(endpoints: [String]) async {
        guard let probeSession = self.session else {
            finishRaceWithNoSession()
            return
        }

        let winner: (wss: String, rttMs: Int, label: String)? = await withTaskGroup(
            of: (String, Int, String)?.self
        ) { group in
            for ep in endpoints {
                group.addTask {
                    let base = SharedKeychain.normalizeEnrollServerBaseURL(ep)
                    guard !base.isEmpty, let url = URL(string: base + "/healthz") else { return nil }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 1.8
                    let t0 = ContinuousClock.now
                    do {
                        let (data, resp) = try await probeSession.data(for: req)
                        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            return nil
                        }
                        let elapsed = t0.duration(to: ContinuousClock.now)
                        let rtt = max(1, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                        let hostPort = base
                            .replacingOccurrences(of: "https://", with: "")
                            .replacingOccurrences(of: "http://", with: "")
                        var nodeID = ""
                        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                           let nid = obj["node_id"] as? String {
                            nodeID = nid
                        }
                        let label = nodeID.isEmpty ? "\(hostPort) (\(rtt)ms)" : "\(nodeID)@\(hostPort) (\(rtt)ms)"
                        return (ep, rtt, label)
                    } catch {
                        return nil
                    }
                }
            }

            for await result in group {
                if let res = result {
                    // Happy-Eyeballs: cancel slower cross-border probe immediately once fastest regional node wins!
                    group.cancelAll()
                    return (res.0, res.1, res.2)
                }
            }
            return nil
        }

        completeEndpointRace(winner: winner, endpoints: endpoints)
    }

    private func finishRaceWithNoSession() {
        lock.lock()
        isRacingEndpoints = false
        lock.unlock()
    }

    private func completeEndpointRace(
        winner: (wss: String, rttMs: Int, label: String)?,
        endpoints: [String]
    ) {
        lock.lock()
        isRacingEndpoints = false
        guard isStarted, wsTask == nil else {
            lock.unlock()
            return
        }
        let chosenRaw: String
        let chosenSummary: String
        if let winner {
            chosenRaw = winner.wss
            chosenSummary = winner.label
        } else {
            let idx = rrFallbackIndex % endpoints.count
            rrFallbackIndex += 1
            chosenRaw = endpoints[idx]
            let hostPort = SharedKeychain.normalizeEnrollServerBaseURL(chosenRaw)
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            chosenSummary = "\(hostPort) (故障切换)"
        }
        lock.unlock()

        openWebSocket(rawEndpoint: chosenRaw, nodeSummary: chosenSummary)
    }

    private func openWebSocket(rawEndpoint: String, nodeSummary: String) {
        lock.lock()
        guard isStarted, wsTask == nil,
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
        if let failedTask, let current = wsTask, failedTask !== current {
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
        let queued = pendingQueue
        pendingQueue.removeAll()
        let completions = pendingSendCompletions
        pendingSendCompletions.removeAll()
        lock.unlock()

        startPingLoop()
        onConnectionStateChanged?(true)

        // Note: Server automatically pushes an authoritative `sync.snapshot` on `onPeerConnected`.
        if queued.isEmpty {
            for cb in completions { cb(true) }
            return
        }

        let remaining = AtomicCounter(queued.count)
        for item in queued {
            sendWithCallback(item, queueIfOffline: true) { ok in
                if remaining.decrement() == 0 {
                    for cb in completions { cb(ok) }
                }
            }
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
        // 1. First evaluate standard SSL policy (honors both pinned Root CA and public Let's Encrypt CAs when SAN matches).
        SecTrustSetAnchorCertificatesOnly(serverTrust, false)
        if SecTrustEvaluateWithError(serverTrust, nil) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        // 2. Self-hosted private PKI (including multi-year auto-bootstrapped leaf certs > 825 days, home NAS NAT IPs,
        // or DDNS/Tailscale endpoints): evaluate BasicX509 directly on `serverTrust` anchored strictly to the user's
        // pinned Root CA (`AnchorCertificatesOnly = true`) so Network.framework / BoringSSL accepts `URLCredential(trust: serverTrust)`.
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

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ initial: Int) { self.value = initial }
    func decrement() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value -= 1
        return value
    }
}
