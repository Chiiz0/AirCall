import Foundation
import Network

/// TLS 1.3 WebSocket client with Ed25519 JWT auth, exponential backoff reconnect,
/// NWPathMonitor instant recovery, and automatic offline catch-up (`sync.pull`).
public final class BridgeWebSocketClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {

    public var onEnvelope: (@Sendable (BridgeEnvelope) -> Void)?
    public var onConnectionStateChanged: (@Sendable (Bool) -> Void)?

    private let lock = NSLock()
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var isStarted: Bool = false
    private var isConnected: Bool = false
    private var retryAttempt: Int = 0
    private var nextSeq: UInt64 = 0
    private var lastServerSeq: UInt64 = 0
    private var pendingQueue: [BridgeEnvelope] = []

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
            self.ensureConnectedNow()
        }
        monitor.start(queue: workerQueue)
        self.pathMonitor = monitor

        connectInternal()
    }

    public func ensureConnectedNow() {
        lock.lock()
        let connected = isConnected
        let started = isStarted
        if !connected {
            retryAttempt = 0
        }
        lock.unlock()
        if started && !connected {
            connectInternal()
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
        lock.lock()
        var outgoing = envelope
        nextSeq += 1
        outgoing.seq = ProtoUInt64(nextSeq)
        outgoing.ack = ProtoUInt64(lastServerSeq)
        outgoing.device_id = SharedKeychain.deviceID

        guard isConnected, let task = wsTask else {
            if queueIfOffline {
                pendingQueue.append(outgoing)
            }
            lock.unlock()
            ensureConnectedNow()
            return
        }
        lock.unlock()

        guard let rawData = try? JSONEncoder().encode(outgoing),
              let jsonText = String(data: rawData, encoding: .utf8) else {
            return
        }
        task.send(.string(jsonText)) { [weak self] error in
            if error != nil {
                self?.handleSocketDisconnect()
            }
        }
    }

    private func connectInternal() {
        lock.lock()
        guard isStarted, wsTask == nil else {
            lock.unlock()
            return
        }

        var urlString = SharedKeychain.serverWSSURL
        if !urlString.contains("role=ios") {
            let sep = urlString.contains("?") ? "&" : "?"
            urlString += "\(sep)role=ios&format=json&device_id=\(SharedKeychain.deviceID)"
        }
        guard let url = URL(string: urlString) else {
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

        task?.resume()
        listenNextMessage(from: task)
    }

    private func listenNextMessage(from task: URLSessionWebSocketTask?) {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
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
                    self.onEnvelope?(env)
                }
                self.listenNextMessage(from: task)

            case .failure:
                self.handleSocketDisconnect()
            }
        }
    }

    private func handleSocketDisconnect() {
        lock.lock()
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
        isConnected = true
        retryAttempt = 0
        let queued = pendingQueue
        pendingQueue.removeAll()
        lock.unlock()

        startPingLoop()
        onConnectionStateChanged?(true)

        // Request incremental catch-up since latest stored SMS timestamp
        var pull = BridgeEnvelope(type: "sync.pull")
        pull.sync_pull = SyncPullWire(
            since_timestamp_ms: LocalBridgeStore.shared.latestMessageTimestampMs(),
            last_seq: lastServerSeq
        )
        send(pull)

        for item in queued {
            send(item)
        }
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        handleSocketDisconnect()
    }
}
