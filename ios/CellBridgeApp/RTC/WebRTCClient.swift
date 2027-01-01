import Foundation
import Network
#if canImport(WebRTC)
import WebRTC
#endif

/// A quiet Opus stream can still be healthy. Require two consecutive 2s intervals of
/// increasing loss concealment without a single new RTP packet on an established stream.
struct InboundAudioWatchdog {
    private var last: (packets: UInt64, concealed: UInt64, time: TimeInterval)?
    private var stalledSince: TimeInterval?
    private var lastRestart: TimeInterval?
    var onHold = false {
        didSet { if onHold { resetSamples() } }
    }

    mutating func resetSamples() {
        last = nil
        stalledSince = nil
    }

    mutating func observe(packets: UInt64?, concealed: UInt64?, playing: Bool, now: TimeInterval) -> Bool {
        guard playing, !onHold, let packets, packets > 0, let concealed else {
            resetSamples()
            return false
        }
        defer { last = (packets, concealed, now) }
        guard let last, last.packets == packets, concealed > last.concealed,
              now - last.time < 3.5 else {
            stalledSince = nil
            return false
        }
        if let stalledSince { return now - stalledSince >= 4 }
        stalledSince = last.time
        return false
    }

    mutating func beginRestart(negotiated: Bool, now: TimeInterval) -> Bool {
        guard negotiated, !onHold, lastRestart.map({ now - $0 >= 8 }) ?? true else { return false }
        lastRestart = now
        resetSamples()
        return true
    }
}

public protocol WebRTCClientDelegate: AnyObject {
    func webRTCClient(_ client: WebRTCClient, didGenerateLocalCandidate candidate: RtcIceWire)
    func webRTCClient(_ client: WebRTCClient, didGenerateLocalSDP sdp: RtcSdpWire)
    func webRTCClient(_ client: WebRTCClient, didChangeConnectionState state: String)
}

/// Manages WebRTC Opus audio sessions on iOS, including PushKit SDP pre-negotiation,
/// Trickle ICE buffering, dynamic TURN credentials, and NWPathMonitor-driven ICE Restart.
public final class WebRTCClient: NSObject, @unchecked Sendable {
    public weak var delegate: (any WebRTCClientDelegate)?

    private let lock = NSLock()
    private var activeCallID: String?
    private var sessionGeneration: UInt64 = 0
    private var turnCredentials: TurnCredentialsWire?
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.cellbridge.ios.rtc.path")
    private let teardownQueue = DispatchQueue(label: "com.cellbridge.ios.rtc.teardown", qos: .userInitiated)
    private var lastNetworkSignature: String = ""
    private var disconnectedIceWorkItem: DispatchWorkItem?
    private var watchdog = InboundAudioWatchdog()

    #if canImport(WebRTC)
    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var localAudioTrack: RTCAudioTrack?
    private var remoteDescriptionReady: Bool = false
    private var queuedRemoteCandidates: [RTCIceCandidate] = []
    private var preSessionCandidates: [String: [RTCIceCandidate]] = [:]
    #endif

    public override init() {
        #if canImport(WebRTC)
        ManualAudioSessionController.shared.configureManualLockAtLaunch()
        RTCInitializeSSL()
        self.factory = RTCPeerConnectionFactory()
        #endif
        super.init()
        startNetworkHandoffMonitor()
    }

    deinit {
        pathMonitor?.cancel()
    }

    public func updateTurnCredentials(_ creds: TurnCredentialsWire?) {
        lock.lock()
        self.turnCredentials = creds
        #if canImport(WebRTC)
        let pc = self.peerConnection
        #endif
        lock.unlock()

        #if canImport(WebRTC)
        // Never invoke libwebrtc C++ methods while holding `self.lock` (prevents AB-BA deadlock with signaling_thread_).
        if let pc, let creds, let urls = creds.urls, !urls.isEmpty {
            let config = RTCConfiguration()
            config.sdpSemantics = .unifiedPlan
            config.continualGatheringPolicy = .gatherContinually
            config.iceServers = [
                RTCIceServer(
                    urlStrings: urls,
                    username: creds.username ?? "",
                    credential: creds.credential ?? ""
                )
            ]
            _ = pc.setConfiguration(config)
        }
        #endif
    }

    public func setMuted(_ muted: Bool, onHold: Bool, callID: String) {
        #if canImport(WebRTC)
        lock.lock()
        guard activeCallID == callID else { lock.unlock(); return }
        watchdog.onHold = onHold
        let track = localAudioTrack
        lock.unlock()
        track?.isEnabled = !muted && !onHold
        #endif
    }

    public func createOffer(callID: String, completion: @escaping @Sendable (String?) -> Void) {
        #if canImport(WebRTC)
        guard let pc = prepareOrReusePeerConnection(callID: callID, resetRemoteReady: false) else {
            completion(nil)
            return
        }
        makeOffer(on: pc, callID: callID, iceRestart: false, completion: completion)
        #else
        completion(nil)
        #endif
    }

    #if canImport(WebRTC)
    private func isCurrentPeer(_ pc: RTCPeerConnection) -> Bool {
        lock.withLock { peerConnection === pc }
    }

    private func makeOffer(on pc: RTCPeerConnection, callID: String, iceRestart: Bool,
                           completion: @escaping (String?) -> Void) {
        var mandatory: [String: String] = [
            kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
            kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse
        ]
        if iceRestart {
            mandatory[kRTCMediaConstraintsIceRestart] = kRTCMediaConstraintsValueTrue
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: mandatory, optionalConstraints: nil)
        pc.offer(for: constraints) { [weak self] sdp, error in
            guard let self, self.isCurrentPeer(pc) else { return }
            guard let sdp, error == nil else {
                completion(nil)
                return
            }
            let tuned = RTCSessionDescription(type: .offer, sdp: Self.tuneOpusSDP(sdp.sdp))
            pc.setLocalDescription(tuned) { err in
                guard self.isCurrentPeer(pc) else { return }
                if err != nil {
                    completion(nil)
                    return
                }
                if iceRestart {
                    self.delegate?.webRTCClient(
                        self,
                        didGenerateLocalSDP: RtcSdpWire(
                            call_id: callID,
                            sdp_type: .offer,
                            sdp: tuned.sdp,
                            ice_restart: true
                        )
                    )
                }
                completion(tuned.sdp)
            }
        }
    }
    #endif

    /// Applies a Server SDP Offer (e.g. embedded in PushKit VoIP wake payload) and produces an SDP Answer.
    public func acceptRemoteOfferAndCreateAnswer(callID: String, offerSDP: String, completion: @escaping @Sendable (String?) -> Void) {
        #if canImport(WebRTC)
        guard let pc = prepareOrReusePeerConnection(callID: callID, resetRemoteReady: true) else {
            completion(nil)
            return
        }

        let remoteDesc = RTCSessionDescription(type: .offer, sdp: offerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self, self.isCurrentPeer(pc) else { return }
            guard error == nil else {
                completion(nil)
                return
            }
            guard self.markRemoteReadyAndFlushCandidates(for: pc) else { return }
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: [
                    kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                    kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse
                ],
                optionalConstraints: nil
            )
            pc.answer(for: constraints) { ans, ansErr in
                guard self.isCurrentPeer(pc) else { return }
                guard let ans, ansErr == nil else {
                    completion(nil)
                    return
                }
                let tuned = RTCSessionDescription(type: .answer, sdp: Self.tuneOpusSDP(ans.sdp))
                pc.setLocalDescription(tuned) { setErr in
                    guard self.isCurrentPeer(pc) else { return }
                    guard setErr == nil else {
                        completion(nil)
                        return
                    }
                    completion(tuned.sdp)
                }
            }
        }
        #else
        lock.lock()
        activeCallID = callID
        lock.unlock()
        completion("v=0\r\no=- 2 2 IN IP4 127.0.0.1\r\ns=CellBridgeAnswerStub\r\nt=0 0\r\n")
        #endif
    }

    public func acceptRemoteAnswer(callID: String, answerSDP: String) {
        #if canImport(WebRTC)
        lock.lock()
        guard activeCallID == callID, let pc = peerConnection else {
            lock.unlock()
            NSLog("AirCallAudio remoteAnswer=ignored")
            return
        }
        lock.unlock()

        let remoteDesc = RTCSessionDescription(type: .answer, sdp: answerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self, self.isCurrentPeer(pc) else { return }
            if let error {
                NSLog("AirCallAudio remoteAnswer=failed code=%ld", (error as NSError).code)
                return
            }
            NSLog("AirCallAudio remoteAnswer=accepted")
            _ = self.markRemoteReadyAndFlushCandidates(for: pc)
        }
        #endif
    }

    public func addRemoteCandidate(_ ice: RtcIceWire) {
        #if canImport(WebRTC)
        guard !ice.call_id.isEmpty, !ice.candidate.isEmpty else { return }
        let candidate = RTCIceCandidate(
            sdp: ice.candidate,
            sdpMLineIndex: ice.sdp_mline_index ?? 0,
            sdpMid: ice.sdp_mid ?? "0"
        )
        lock.lock()
        // Buffer server Trickle ICE candidates arriving while phone is still ringing (before user taps Answer)!
        guard activeCallID == ice.call_id, let pc = peerConnection else {
            if preSessionCandidates.count > 8 {
                preSessionCandidates.removeAll()
            }
            preSessionCandidates[ice.call_id, default: []].append(candidate)
            lock.unlock()
            return
        }
        if !remoteDescriptionReady {
            queuedRemoteCandidates.append(candidate)
            lock.unlock()
            return
        }
        lock.unlock()
        pc.add(candidate) { _ in }
        #endif
    }

    #if canImport(WebRTC)
    /// Only renegotiate the existing peer. A delayed restart must never create a new session.
    private func restartICE(generation: UInt64, reason: String) {
        guard let pc = lock.withLock({ sessionGeneration == generation ? peerConnection : nil }),
              pc.signalingState == .stable else { return }
        lock.lock()
        guard peerConnection === pc, let callID = activeCallID,
              watchdog.beginRestart(negotiated: remoteDescriptionReady, now: ProcessInfo.processInfo.systemUptime) else {
            lock.unlock()
            return
        }
        // Gate other restart sources until the answer arrives and buffer trickled ICE in the meantime.
        remoteDescriptionReady = false
        lock.unlock()
        NSLog("AirCallAudio ICE restart reason=%@", reason)
        makeOffer(on: pc, callID: callID, iceRestart: true) { [weak self] sdp in
            if sdp == nil {
                NSLog("AirCallAudio ICE restart offer failed")
                _ = self?.markRemoteReadyAndFlushCandidates(for: pc)
            }
        }
    }
    #endif

    public func isCurrentCall(_ callID: String) -> Bool {
        lock.withLock { activeCallID == callID }
    }

    public func close(callID: String) {
        lock.lock()
        #if canImport(WebRTC)
        preSessionCandidates.removeValue(forKey: callID)
        #endif
        guard activeCallID == callID else {
            lock.unlock()
            return
        }
        sessionGeneration &+= 1
        activeCallID = nil
        disconnectedIceWorkItem?.cancel()
        disconnectedIceWorkItem = nil
        watchdog = InboundAudioWatchdog()
        #if canImport(WebRTC)
        remoteDescriptionReady = false
        queuedRemoteCandidates.removeAll()
        let oldTrack = localAudioTrack
        let oldPC = peerConnection
        localAudioTrack = nil
        peerConnection = nil
        #endif
        lock.unlock()

        #if canImport(WebRTC)
        disposePeerConnectionAsync(pc: oldPC, track: oldTrack)
        #endif
    }

    #if canImport(WebRTC)
    /// Detaches delegate immediately and closes `RTCPeerConnection` off-lock on a dedicated background queue
    /// so `PeerConnection::Close()` NEVER deadlocks `@MainActor` against `libwebrtc` `signaling_thread_`!
    private func disposePeerConnectionAsync(pc: RTCPeerConnection?, track: RTCAudioTrack?) {
        guard pc != nil || track != nil else { return }
        nonisolated(unsafe) let capturedPC = pc
        nonisolated(unsafe) let capturedTrack = track
        capturedPC?.delegate = nil
        teardownQueue.async {
            capturedTrack?.isEnabled = false
            capturedPC?.close()
        }
    }

    private func prepareOrReusePeerConnection(callID: String, resetRemoteReady: Bool) -> RTCPeerConnection? {
        lock.lock()
        if activeCallID == callID, let existing = peerConnection {
            if resetRemoteReady {
                remoteDescriptionReady = false
            }
            lock.unlock()
            return existing
        }

        sessionGeneration &+= 1
        let expectedGen = sessionGeneration
        activeCallID = callID
        disconnectedIceWorkItem?.cancel()
        disconnectedIceWorkItem = nil
        watchdog = InboundAudioWatchdog()
        remoteDescriptionReady = false
        queuedRemoteCandidates.removeAll()
        if let buffered = preSessionCandidates.removeValue(forKey: callID), !buffered.isEmpty {
            queuedRemoteCandidates.append(contentsOf: buffered)
        }
        let creds = turnCredentials
        let oldTrack = localAudioTrack
        let oldPC = peerConnection
        localAudioTrack = nil
        peerConnection = nil
        lock.unlock()

        disposePeerConnectionAsync(pc: oldPC, track: oldTrack)

        // Create RTCPeerConnection & RTCAudioTrack completely outside `self.lock`!
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        if let creds, let urls = creds.urls, !urls.isEmpty {
            config.iceServers = [
                RTCIceServer(
                    urlStrings: urls,
                    username: creds.username ?? "",
                    credential: creds.credential ?? ""
                )
            ]
        }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue]
        )
        guard let newPC = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            return nil
        }
        let audioConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let audioSource = factory.audioSource(with: audioConstraints)
        let newTrack = factory.audioTrack(with: audioSource, trackId: "ios-mic-\(callID)")
        newTrack.isEnabled = true
        newPC.add(newTrack, streamIds: ["cellbridge-ios-stream"])

        lock.lock()
        guard sessionGeneration == expectedGen, activeCallID == callID else {
            lock.unlock()
            disposePeerConnectionAsync(pc: newPC, track: newTrack)
            return nil
        }
        peerConnection = newPC
        localAudioTrack = newTrack
        lock.unlock()
        sampleInboundAudio(generation: expectedGen, initialLogs: 12)
        return newPC
    }

    // Keep sampling while the call is active, logging only startup and stalls.
    private func sampleInboundAudio(generation: UInt64, initialLogs: Int) {
        pathQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let pc = self.lock.withLock {
                self.sessionGeneration == generation ? self.peerConnection : nil
            }
            guard let pc else { return }
            pc.statistics { [weak self] report in
                guard let self, self.isCurrentPeer(pc) else { return }
                let audio = report.statistics.values.first {
                    $0.type == "inbound-rtp" && ($0.values["kind"] as? String) == "audio"
                }
                let session = RTCAudioSession.sharedInstance()
                let ice = pc.iceConnectionState
                let playing = session.isActive && session.isAudioEnabled && (ice == .connected || ice == .completed)
                let packets = (audio?.values["packetsReceived"] as? NSNumber)?.uint64Value
                let concealed = (audio?.values["concealedSamples"] as? NSNumber)?.uint64Value
                self.lock.lock()
                guard self.peerConnection === pc else { self.lock.unlock(); return }
                let stalled = self.watchdog.observe(
                    packets: packets, concealed: concealed, playing: playing && self.remoteDescriptionReady,
                    now: ProcessInfo.processInfo.systemUptime
                )
                self.lock.unlock()
                self.sampleInboundAudio(generation: generation, initialLogs: max(0, initialLogs - 1))
                if stalled { self.restartICE(generation: generation, reason: "rtp-stalled") }
                guard initialLogs > 0 || stalled else { return }
                let state = "active=\(session.isActive) enabled=\(session.isAudioEnabled) pair=\(Self.selectedPair(report))"
                let keys = ["packetsReceived", "bytesReceived", "totalSamplesReceived",
                            "concealedSamples", "totalAudioEnergy", "audioLevel"]
                let counters = keys.map { key in
                    let value = (audio?.values[key] as? NSNumber)?.stringValue ?? "n/a"
                    return "\(key)=\(value)"
                }
                NSLog("AirCallAudio inbound %@ %@", state, audio == nil ? "no audio RTP stats" : counters.joined(separator: " "))
            }
        }
    }

    private static func selectedPair(_ report: RTCStatisticsReport) -> String {
        let stats = report.statistics
        guard let transport = stats.values.first(where: { $0.type == "transport" }),
              let pairID = transport.values["selectedCandidatePairId"] as? String,
              let pair = stats[pairID] else { return "unknown" }
        func describe(_ key: String) -> String {
            guard let id = pair.values[key] as? String, let candidate = stats[id],
                  let kind = candidate.values["candidateType"] as? String,
                  let proto = candidate.values["protocol"] as? String else { return "unknown" }
            return "\(kind)/\(proto)"
        }
        return describe("localCandidateId") + "->" + describe("remoteCandidateId")
    }
    #endif

    private func startNetworkHandoffMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            // Preserve Network.framework's preference order across primary cellular/Wi-Fi/Ethernet routes
            let orderedPrimary = path.availableInterfaces
                .filter { path.usesInterfaceType($0.type) && ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet) }
                .map { "\($0.type):\($0.name)" }
                .joined(separator: ">")
            guard !orderedPrimary.isEmpty else { return }

            self.lock.lock()
            let prev = self.lastNetworkSignature
            self.lastNetworkSignature = orderedPrimary
            let generation = self.sessionGeneration
            self.lock.unlock()

            if !prev.isEmpty && prev != orderedPrimary {
                // Seamless Wi-Fi <-> 5G handoff: perform ICE Restart without dropping active voice call!
                #if canImport(WebRTC)
                self.restartICE(generation: generation, reason: "network-change")
                #endif
            }
        }
        monitor.start(queue: pathQueue)
        self.pathMonitor = monitor
    }

    private static func tuneOpusSDP(_ sdp: String) -> String {
        sdp.components(separatedBy: "\r\n").map { line in
            if line.hasPrefix("a=fmtp:") && line.contains("minptime=") {
                let prefix = line.components(separatedBy: " ").first ?? line
                return "\(prefix) minptime=10;ptime=20;useinbandfec=1;usedtx=0;maxaveragebitrate=48000"
            }
            return line
        }.joined(separator: "\r\n")
    }

    #if canImport(WebRTC)
    private func markRemoteReadyAndFlushCandidates(for pc: RTCPeerConnection) -> Bool {
        lock.lock()
        guard peerConnection === pc else {
            lock.unlock()
            return false
        }
        remoteDescriptionReady = true
        let pending = queuedRemoteCandidates
        queuedRemoteCandidates.removeAll()
        lock.unlock()

        for cand in pending {
            pc.add(cand) { _ in }
        }
        return true
    }
    #endif
}

#if canImport(WebRTC)
extension WebRTCClient: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let label: String = switch newState {
        case .checking: "checking"
        case .connected: "connected"
        case .completed: "completed"
        case .disconnected: "disconnected"
        case .failed: "failed"
        case .closed: "closed"
        default: "new"
        }
        lock.lock()
        guard self.peerConnection === peerConnection else {
            lock.unlock()
            return
        }
        let generation = sessionGeneration
        if newState != .connected && newState != .completed {
            watchdog.resetSamples()
        }
        switch newState {
        case .connected, .completed, .closed, .failed:
            disconnectedIceWorkItem?.cancel()
            disconnectedIceWorkItem = nil
        case .disconnected:
            disconnectedIceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let curPC = self.lock.withLock { self.sessionGeneration == generation ? self.peerConnection : nil }
                if curPC?.iceConnectionState == .disconnected {
                    self.restartICE(generation: generation, reason: "disconnected")
                }
            }
            disconnectedIceWorkItem = item
            pathQueue.asyncAfter(deadline: .now() + 3.5, execute: item)
        default:
            break
        }
        lock.unlock()
        NSLog("AirCallAudio ICE=%@", label)
        delegate?.webRTCClient(self, didChangeConnectionState: label)
        if newState == .failed {
            restartICE(generation: generation, reason: "failed")
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        lock.lock()
        let callID = self.peerConnection === peerConnection ? activeCallID : nil
        lock.unlock()
        guard let callID else { return }
        delegate?.webRTCClient(
            self,
            didGenerateLocalCandidate: RtcIceWire(
                call_id: callID,
                candidate: candidate.sdp,
                sdp_mid: candidate.sdpMid ?? "0",
                sdp_mline_index: candidate.sdpMLineIndex
            )
        )
    }
}
#endif
