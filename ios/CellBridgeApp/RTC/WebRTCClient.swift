import Foundation
import Network
#if canImport(WebRTC)
import WebRTC
#endif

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
    private var turnCredentials: TurnCredentialsWire?
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.cellbridge.ios.rtc.path")
    private var lastNetworkSignature: String = ""

    #if canImport(WebRTC)
    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var localAudioTrack: RTCAudioTrack?
    private var remoteDescriptionReady: Bool = false
    private var queuedRemoteCandidates: [RTCIceCandidate] = []
    #endif

    public override init() {
        ManualAudioSessionController.shared.configureManualLockAtLaunch()
        #if canImport(WebRTC)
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
        lock.unlock()
    }

    public func setMuted(_ muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        #if canImport(WebRTC)
        localAudioTrack?.isEnabled = !muted
        #endif
    }

    /// Creates an outgoing SDP Offer (used for `call.dial` or Phase 3 `ICE Restart`).
    public func createOffer(callID: String, iceRestart: Bool = false, completion: @escaping @Sendable (String?) -> Void) {
        #if canImport(WebRTC)
        lock.lock()
        if activeCallID != callID || peerConnection == nil {
            closeLocked()
            activeCallID = callID
            peerConnection = makePeerConnectionLocked(callID: callID)
        }
        guard let pc = peerConnection else {
            lock.unlock()
            completion(nil)
            return
        }
        lock.unlock()

        var mandatory: [String: String] = [
            kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
            kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse
        ]
        if iceRestart {
            mandatory[kRTCMediaConstraintsIceRestart] = kRTCMediaConstraintsValueTrue
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: mandatory, optionalConstraints: nil)
        pc.offer(for: constraints) { [weak self] sdp, error in
            guard let self, let sdp, error == nil else {
                completion(nil)
                return
            }
            let tuned = RTCSessionDescription(type: .offer, sdp: Self.tuneOpusSDP(sdp.sdp))
            pc.setLocalDescription(tuned) { err in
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
        #else
        lock.lock()
        activeCallID = callID
        lock.unlock()
        completion("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=CellBridgeStub\r\nt=0 0\r\n")
        #endif
    }

    /// Applies a Server SDP Offer (e.g. embedded in PushKit VoIP wake payload) and produces an SDP Answer.
    public func acceptRemoteOfferAndCreateAnswer(callID: String, offerSDP: String, completion: @escaping @Sendable (String?) -> Void) {
        #if canImport(WebRTC)
        lock.lock()
        if activeCallID != callID || peerConnection == nil {
            closeLocked()
            activeCallID = callID
            peerConnection = makePeerConnectionLocked(callID: callID)
        }
        guard let pc = peerConnection else {
            lock.unlock()
            completion(nil)
            return
        }
        lock.unlock()

        let remoteDesc = RTCSessionDescription(type: .offer, sdp: offerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self, error == nil else {
                completion(nil)
                return
            }
            self.markRemoteReadyAndFlushCandidates()
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: [
                    kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                    kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse
                ],
                optionalConstraints: nil
            )
            pc.answer(for: constraints) { ans, ansErr in
                guard let ans, ansErr == nil else {
                    completion(nil)
                    return
                }
                let tuned = RTCSessionDescription(type: .answer, sdp: Self.tuneOpusSDP(ans.sdp))
                pc.setLocalDescription(tuned) { setErr in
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
            return
        }
        lock.unlock()

        let remoteDesc = RTCSessionDescription(type: .answer, sdp: answerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            if error == nil {
                self?.markRemoteReadyAndFlushCandidates()
            }
        }
        #endif
    }

    public func addRemoteCandidate(_ ice: RtcIceWire) {
        #if canImport(WebRTC)
        lock.lock()
        guard activeCallID == ice.call_id, let pc = peerConnection else {
            lock.unlock()
            return
        }
        let candidate = RTCIceCandidate(
            sdp: ice.candidate,
            sdpMLineIndex: ice.sdp_mline_index ?? 0,
            sdpMid: ice.sdp_mid ?? "0"
        )
        if !remoteDescriptionReady {
            queuedRemoteCandidates.append(candidate)
            lock.unlock()
            return
        }
        lock.unlock()
        pc.add(candidate) { _ in }
        #endif
    }

    public func triggerIceRestartIfActive() {
        lock.lock()
        let callID = activeCallID
        lock.unlock()
        guard let callID else { return }
        createOffer(callID: callID, iceRestart: true) { _ in }
    }

    public func close() {
        lock.lock()
        closeLocked()
        lock.unlock()
    }

    private func closeLocked() {
        activeCallID = nil
        #if canImport(WebRTC)
        remoteDescriptionReady = false
        queuedRemoteCandidates.removeAll()
        localAudioTrack?.isEnabled = false
        localAudioTrack = nil
        peerConnection?.close()
        peerConnection = nil
        #endif
    }

    private func startNetworkHandoffMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            let interfaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            if !self.lastNetworkSignature.isEmpty && self.lastNetworkSignature != interfaces {
                // Seamless Wi-Fi <-> 5G handoff: perform ICE Restart without dropping active voice call!
                self.triggerIceRestartIfActive()
            }
            self.lastNetworkSignature = interfaces
        }
        monitor.start(queue: pathQueue)
        self.pathMonitor = monitor
    }

    private static func tuneOpusSDP(_ sdp: String) -> String {
        sdp.components(separatedBy: "\r\n").map { line in
            if line.hasPrefix("a=fmtp:") && line.contains("minptime=") {
                let prefix = line.components(separatedBy: " ").first ?? line
                return "\(prefix) minptime=10;ptime=20;useinbandfec=1;usedtx=1;maxaveragebitrate=32000"
            }
            return line
        }.joined(separator: "\r\n")
    }

    #if canImport(WebRTC)
    private func markRemoteReadyAndFlushCandidates() {
        lock.lock()
        remoteDescriptionReady = true
        let pc = peerConnection
        let pending = queuedRemoteCandidates
        queuedRemoteCandidates.removeAll()
        lock.unlock()

        guard let pc else { return }
        for cand in pending {
            pc.add(cand) { _ in }
        }
    }

    private func makePeerConnectionLocked(callID: String) -> RTCPeerConnection? {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        if let creds = turnCredentials, let urls = creds.urls, !urls.isEmpty {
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
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            return nil
        }

        let audioConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let audioSource = factory.audioSource(with: audioConstraints)
        let track = factory.audioTrack(with: audioSource, trackId: "ios-mic-\(callID)")
        track.isEnabled = true
        localAudioTrack = track
        pc.add(track, streamIds: ["cellbridge-ios-stream"])
        return pc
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
        delegate?.webRTCClient(self, didChangeConnectionState: label)
        if newState == .failed {
            triggerIceRestartIfActive()
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        lock.lock()
        let callID = activeCallID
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
