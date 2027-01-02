import Foundation
import Network
#if canImport(WebRTC)
import WebRTC
#endif

/// Trickle ICE changes the candidate lines, but not the session ID and version of a pending offer.
struct SDPRevision: Equatable {
    let session: UInt64
    let version: UInt64

    init?(_ sdp: String) {
        guard let origin = sdp.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("o=") }) else { return nil }
        let fields = origin.split(separator: " ")
        guard fields.count >= 3, let session = UInt64(fields[1]), let version = UInt64(fields[2]) else { return nil }
        self.session = session
        self.version = version
    }
}

/// Retry the *same* pending description without creating a competing offer or redialing.
struct OfferRecovery {
    private var local: SDPRevision?
    private var remote: SDPRevision?
    private var applyingRemote = false
    private var retryAt: TimeInterval = 0
    private var delay: TimeInterval = 0

    mutating func sent(_ sdp: String, now: TimeInterval) {
        local = SDPRevision(sdp)
        retryAt = now + 4
        delay = 8
    }

    func isPending(_ sdp: String) -> Bool {
        !applyingRemote && local != nil && local == SDPRevision(sdp)
    }

    private func acceptsRemote(_ sdp: String) -> Bool {
        guard !applyingRemote, let next = SDPRevision(sdp) else { return false }
        guard let remote else { return true }
        return next.session != remote.session || next.version > remote.version
    }

    // During simultaneous ICE restarts let WebRTC roll back our pending offer in favor of
    // the server. Ignore duplicate offers while its setRemoteDescription is still running.
    mutating func beginRemoteOffer(_ sdp: String, negotiated: Bool) -> Bool {
        guard (negotiated || local != nil), acceptsRemote(sdp) else { return false }
        applyingRemote = true
        return true
    }

    mutating func beginAnswer(_ sdp: String, previous: String?) -> Bool {
        guard local != nil, acceptsRemote(sdp) else { return false }
        if let remote {
            // Pion increments o= even for a second answer to a retransmitted offer. A real
            // ICE restart also changes the remote ICE username fragment. Never log either.
            guard SDPRevision(sdp)?.session == remote.session else { return false }
            if let old = previous?.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("a=ice-ufrag:") }),
               sdp.split(whereSeparator: \.isNewline).contains(old) { return false }
        }
        applyingRemote = true
        return true
    }

    mutating func rejectRemote() { applyingRemote = false }

    mutating func accepted(_ sdp: String) {
        applyingRemote = false
        local = nil
        remote = SDPRevision(sdp)
    }

    mutating func retryDue(now: TimeInterval) -> Bool {
        guard !applyingRemote, local != nil, now >= retryAt else { return false }
        retryAt = now + delay
        delay = min(32, delay * 2)
        return true
    }
}

/// Silence is normal with Opus DTX. Accelerate recovery only if independent
/// connectivity checks on the same path also went unanswered.
struct InboundAudioWatchdog {
    private var last: (packets: UInt64, concealed: UInt64, time: TimeInterval, checks: RTCQualityMeter.Checks?)?
    private var stalledSince: TimeInterval?
    private var unansweredSince: (sent: UInt64, time: TimeInterval)?
    private var lastRestart: TimeInterval?
    var needsHandoff = false
    var disconnectedAt: TimeInterval?
    var offers = OfferRecovery()
    var onHold = false {
        didSet { if onHold { resetSamples() } }
    }

    mutating func resetSamples() {
        last = nil
        stalledSince = nil
        unansweredSince = nil
    }

    mutating func observe(packets: UInt64?, concealed: UInt64?, playing: Bool, now: TimeInterval,
                          checks: RTCQualityMeter.Checks? = nil) -> Bool {
        guard playing, !onHold, let packets, packets > 0, let concealed else {
            resetSamples()
            return false
        }
        defer { last = (packets, concealed, now, checks) }
        guard let last, last.packets == packets, concealed > last.concealed,
              now > last.time, now - last.time < 3.5 else {
            stalledSince = nil
            unansweredSince = nil
            return false
        }
        if let checks, let previous = last.checks, checks.pairID == previous.pairID,
           checks.answered == previous.answered, checks.sent >= previous.sent {
            if unansweredSince == nil { unansweredSince = (previous.sent, last.time) }
            if let start = unansweredSince, now - start.time >= 2, checks.sent - start.sent >= 2 {
                return true
            }
        } else {
            unansweredSince = nil
        }
        if stalledSince == nil { stalledSince = last.time }
        return stalledSince.map { now - $0 >= 4 } ?? false
    }

    mutating func beginRestart(negotiated: Bool, now: TimeInterval) -> Bool {
        guard negotiated, !onHold, lastRestart.map({ now - $0 >= 8 }) ?? true else { return false }
        lastRestart = now
        needsHandoff = false
        resetSamples()
        return true
    }

    // Re-check deferred handoffs and disconnects after hold, negotiation or cooldown ends.
    func needsRestart(failed: Bool, now: TimeInterval) -> Bool {
        !onHold && (needsHandoff || failed || disconnectedAt.map { now - $0 >= 1.25 } == true)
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
    public var onQuality: (@MainActor @Sendable (CallQuality) -> Void)?

    private let lock = NSLock()
    private var activeCallID: String?
    private var sessionGeneration: UInt64 = 0
    private var turnCredentials: TurnCredentialsWire?
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.cellbridge.ios.rtc.path")
    private let teardownQueue = DispatchQueue(label: "com.cellbridge.ios.rtc.teardown", qos: .userInitiated)
    private var lastNetworkSignature: String?
    private var watchdog = InboundAudioWatchdog()

    #if canImport(WebRTC)
    private let factory: RTCPeerConnectionFactory
    private var peerConnection: RTCPeerConnection?
    private var qualityMeter = RTCQualityMeter()
    private var localAudioTrack: RTCAudioTrack?
    private var remoteDescriptionReady: Bool = false
    private var queuedRemoteCandidates: [RTCIceCandidate] = []
    private var preSessionCandidates: [String: [RTCIceCandidate]] = [:]
    #endif

    public override init() {
        #if canImport(WebRTC)
        ManualAudioSessionController.shared.configureManualLockAtLaunch()
        RTCInitializeSSL()
        self.factory = RTCPeerConnectionFactory(
            encoderFactory: nil, decoderFactory: nil,
            audioDevice: ManualAudioSessionController.shared.device
        )
        #endif
        super.init()
        startNetworkHandoffMonitor()
    }

    deinit {
        pathMonitor?.cancel()
    }

    #if canImport(WebRTC)
    // Keep creation and TURN refresh identical. Limit the number of queued
    // packets, not a fixed playout delay. NetEq remains adaptive to real jitter.
    private static func voiceConfiguration(_ creds: TurnCredentialsWire?) -> RTCConfiguration {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.enableImplicitRollback = true
        config.continualGatheringPolicy = .gatherContinually
        // Keep backup pairs reachable during an established call. Preserve TCP
        // fallback and the user's selected signaling node across ICE restarts.
        config.iceCheckIntervalStrongConnectivity = 1000
        config.iceBackupCandidatePairPingInterval = 1500
        config.audioJitterBufferMaxPackets = 20
        config.audioJitterBufferFastAccelerate = true
        if let creds, let urls = creds.urls, !urls.isEmpty {
            config.iceServers = [RTCIceServer(urlStrings: urls, username: creds.username ?? "",
                                             credential: creds.credential ?? "")]
        }
        return config
    }
    #endif

    public func updateTurnCredentials(_ creds: TurnCredentialsWire?) {
        lock.lock()
        self.turnCredentials = creds
        #if canImport(WebRTC)
        let pc = self.peerConnection
        #endif
        lock.unlock()

        #if canImport(WebRTC)
        // Never invoke libwebrtc C++ methods while holding `self.lock` (prevents AB-BA deadlock with signaling_thread_).
        if let pc, creds?.urls?.isEmpty == false {
            _ = pc.setConfiguration(Self.voiceConfiguration(creds))
        }
        #endif
    }

    public func setMuted(_ muted: Bool, onHold: Bool, callID: String) {
        #if canImport(WebRTC)
        lock.lock()
        guard activeCallID == callID else { lock.unlock(); return }
        let device = ManualAudioSessionController.shared.device
        device.muted = muted
        device.held = onHold
        watchdog.onHold = onHold
        if onHold { qualityMeter.pause() }
        let track = localAudioTrack
        lock.unlock()
        track?.isEnabled = !muted && !onHold
        #endif
    }

    public func createOffer(callID: String, completion: @escaping @Sendable (String?) -> Void) {
        #if canImport(WebRTC)
        guard let pc = prepareOrReusePeerConnection(callID: callID) else {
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
                self.lock.lock()
                guard self.peerConnection === pc else { self.lock.unlock(); return }
                self.watchdog.offers.sent(tuned.sdp, now: ProcessInfo.processInfo.systemUptime)
                self.lock.unlock()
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
        guard let pc = prepareOrReusePeerConnection(callID: callID, remoteOffer: offerSDP) else {
            completion(nil)
            return
        }

        let remoteDesc = RTCSessionDescription(type: .offer, sdp: offerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self, self.isCurrentPeer(pc) else { return }
            guard error == nil else {
                self.lock.withLock {
                    if self.peerConnection === pc { self.watchdog.offers.rejectRemote() }
                }
                if pc.signalingState == .stable && pc.remoteDescription != nil {
                    _ = self.markRemoteReadyAndFlushCandidates(for: pc)
                }
                completion(nil)
                return
            }
            guard self.markRemoteReadyAndFlushCandidates(for: pc, accepted: offerSDP) else { return }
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
        guard let pc = lock.withLock({ activeCallID == callID ? peerConnection : nil }),
              pc.signalingState == .haveLocalOffer else { return }
        let previous = pc.remoteDescription?.sdp
        guard lock.withLock({
            peerConnection === pc && !remoteDescriptionReady && watchdog.offers.beginAnswer(answerSDP, previous: previous)
        }) else {
            NSLog("AirCallAudio remoteAnswer=ignored")
            return
        }

        let remoteDesc = RTCSessionDescription(type: .answer, sdp: answerSDP)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self, self.isCurrentPeer(pc) else { return }
            if let error {
                self.lock.withLock {
                    if self.peerConnection === pc { self.watchdog.offers.rejectRemote() }
                }
                NSLog("AirCallAudio remoteAnswer=failed code=%ld", (error as NSError).code)
                return
            }
            NSLog("AirCallAudio remoteAnswer=accepted")
            _ = self.markRemoteReadyAndFlushCandidates(for: pc, accepted: answerSDP)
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
        guard peerConnection === pc, let callID = activeCallID, lastNetworkSignature != "",
              watchdog.beginRestart(negotiated: remoteDescriptionReady, now: ProcessInfo.processInfo.systemUptime) else {
            lock.unlock()
            return
        }
        // Gate other restart sources until the answer arrives and buffer trickled ICE in the meantime.
        remoteDescriptionReady = false
        qualityMeter.pause()
        lock.unlock()
        NSLog("AirCallAudio ICE restart reason=%@", reason)
        makeOffer(on: pc, callID: callID, iceRestart: true) { [weak self] sdp in
            if sdp == nil {
                NSLog("AirCallAudio ICE restart offer failed")
                _ = self?.markRemoteReadyAndFlushCandidates(for: pc)
            }
        }
    }

    private func resendOffer(on pc: RTCPeerConnection, callID: String) {
        guard pc.signalingState == .haveLocalOffer,
              let offer = pc.localDescription, offer.type == .offer else { return }
        let retry = RtcSdpWire(call_id: callID, sdp_type: .offer, sdp: offer.sdp, ice_restart: pc.remoteDescription != nil)
        guard isPendingOffer(retry) else { return }
        NSLog("AirCallAudio retrying unanswered SDP offer")
        delegate?.webRTCClient(self, didGenerateLocalSDP: retry)
    }
    #endif

    public func isCurrentCall(_ callID: String) -> Bool {
        lock.withLock { activeCallID == callID }
    }

    public func isPendingOffer(_ offer: RtcSdpWire) -> Bool {
        lock.withLock {
            activeCallID == offer.call_id && offer.sdp_type == .offer && watchdog.offers.isPending(offer.sdp)
        }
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
        watchdog = InboundAudioWatchdog()
        #if canImport(WebRTC)
        ManualAudioSessionController.shared.stopObserving(callID: callID)
        qualityMeter = RTCQualityMeter()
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

    private func prepareOrReusePeerConnection(callID: String, remoteOffer: String? = nil) -> RTCPeerConnection? {
        lock.lock()
        // A delayed server re-offer must never take over another call.
        if let remoteOffer, activeCallID != nil {
            guard activeCallID == callID,
                  watchdog.offers.beginRemoteOffer(remoteOffer, negotiated: remoteDescriptionReady) else {
                lock.unlock()
                return nil
            }
        }
        if activeCallID == callID, let existing = peerConnection {
            if remoteOffer != nil {
                remoteDescriptionReady = false
                qualityMeter.pause()
            }
            lock.unlock()
            return existing
        }

        sessionGeneration &+= 1
        let expectedGen = sessionGeneration
        activeCallID = callID
        ManualAudioSessionController.shared.observe(callID: callID) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentCall(event.call_id) else { return }
                self.onQuality?(event)
            }
        }
        watchdog = InboundAudioWatchdog()
        qualityMeter = RTCQualityMeter()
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
        let config = Self.voiceConfiguration(creds)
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
        ManualAudioSessionController.shared.device.inCall = true
        lock.unlock()
        sampleInboundAudio(generation: expectedGen, initialLogs: 20)
        return newPC
    }

    // Keep sampling while the call is active, logging only startup and stalls.
    private func sampleInboundAudio(generation: UInt64, initialLogs: Int) {
        pathQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            let pc = self.lock.withLock {
                self.sessionGeneration == generation ? self.peerConnection : nil
            }
            guard let pc else { return }
            pc.statistics { [weak self] report in
                let now = ProcessInfo.processInfo.systemUptime
                let sampledMs = Int64(Date().timeIntervalSince1970 * 1000)
                guard let self, let track = self.lock.withLock({
                    self.peerConnection === pc ? self.localAudioTrack : nil
                }) else { return }
                // A superseded SSRC may remain in the report after renegotiation.
                let inbound = report.statistics.filter {
                    $0.value.type == "inbound-rtp" && ($0.value.values["kind"] as? String) == "audio"
                }.max {
                    (($0.value.values["lastPacketReceivedTimestamp"] as? NSNumber)?.doubleValue ?? 0)
                        < (($1.value.values["lastPacketReceivedTimestamp"] as? NSNumber)?.doubleValue ?? 0)
                }
                let audio = inbound?.value
                var reading = Self.qualityReading(report, inboundID: inbound?.key)
                reading.sampledMs = sampledMs
                reading.uptime = now
                reading.muted = !track.isEnabled
                let session = RTCAudioSession.sharedInstance()
                let ice = pc.iceConnectionState
                let playing = session.isActive && session.isAudioEnabled && (ice == .connected || ice == .completed)
                let packets = (audio?.values["packetsReceived"] as? NSNumber)?.uint64Value
                let concealed = (audio?.values["concealedSamples"] as? NSNumber)?.uint64Value
                self.lock.lock()
                guard self.peerConnection === pc, let callID = self.activeCallID else { self.lock.unlock(); return }
                let active = playing && self.remoteDescriptionReady && !self.watchdog.onHold
                let stalled = self.watchdog.observe(packets: packets, concealed: concealed, playing: active,
                                                    now: now, checks: reading.checks)
                let sample: CallQuality?
                if active {
                    var row = self.qualityMeter.sample(reading, callID: callID)
                    if row != nil {
                        row?.addAudioWindow(ManualAudioSessionController.shared.device.takeWindow())
                    }
                    sample = row
                } else {
                    self.qualityMeter.pause()
                    sample = nil
                }
                let retry = !self.remoteDescriptionReady && self.lastNetworkSignature != ""
                    && !self.watchdog.onHold && self.watchdog.offers.retryDue(now: now)
                let recover = self.remoteDescriptionReady && self.watchdog.needsRestart(failed: ice == .failed, now: now)
                self.lock.unlock()
                self.sampleInboundAudio(generation: generation, initialLogs: max(0, initialLogs - 1))
                if let sample {
                    Task { @MainActor [weak self] in
                        guard let self, self.lock.withLock({ self.sessionGeneration == generation }) else { return }
                        var row = sample
                        row.main_delay_ms = Int(max(0, (ProcessInfo.processInfo.systemUptime - now) * 1000).rounded())
                        self.onQuality?(row)
                    }
                }
                if retry {
                    self.resendOffer(on: pc, callID: callID)
                } else if stalled || recover {
                    self.restartICE(generation: generation, reason: stalled ? "rtp-stalled" : "path-recovery")
                }
                guard initialLogs > 0 || stalled else { return }
                let state = "active=\(session.isActive) enabled=\(session.isAudioEnabled) pair=\(reading.transport ?? "unknown")"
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

    private static func qualityReading(_ report: RTCStatisticsReport, inboundID: String?) -> RTCQualityMeter.Reading {
        let stats = report.statistics
        let inbound = inboundID.flatMap { stats[$0] }
        let outbound = stats.filter {
            $0.value.type == "outbound-rtp" && ($0.value.values["kind"] as? String) == "audio"
        }.max {
            (($0.value.values["lastPacketSentTimestamp"] as? NSNumber)?.doubleValue ?? 0)
                < (($1.value.values["lastPacketSentTimestamp"] as? NSNumber)?.doubleValue ?? 0)
        }
        let remoteID = outbound?.value.values["remoteId"] as? String
        let remote = remoteID.flatMap { stats[$0] } ?? stats.values.first {
            guard $0.type == "remote-inbound-rtp", ($0.values["kind"] as? String) == "audio" else { return false }
            let linked = $0.values["localId"] as? String
            return linked == nil || linked == outbound?.key
        }
        let transportID = (inbound?.values["transportId"] ?? outbound?.value.values["transportId"]) as? String
        let transport = transportID.flatMap { stats[$0] } ?? stats.values.first { $0.type == "transport" }
        var pair = (transport?.values["selectedCandidatePairId"] as? String).flatMap { stats[$0] }
        if pair == nil {
            let candidates = stats.values.filter {
                $0.type == "candidate-pair" && ($0.values["state"] as? String) == "succeeded"
                    && ($0.values["nominated"] as? NSNumber)?.boolValue == true
            }
            if candidates.count == 1 { pair = candidates.first }
        }
        func describe(_ key: String) -> String? {
            guard let id = pair?.values[key] as? String, let candidate = stats[id],
                  let proto = candidate.values["protocol"] as? String else { return nil }
            if let kind = candidate.values["candidateType"] as? String { return "\(kind)/\(proto)" }
            return proto
        }
        let path = [describe("localCandidateId"), describe("remoteCandidateId")].compactMap { $0 }.joined(separator: "->")
        let checks: RTCQualityMeter.Checks? = pair.flatMap { selected in
            guard let sent = selected.values["requestsSent"] as? NSNumber,
                  let answered = selected.values["responsesReceived"] as? NSNumber else { return nil }
            return .init(pairID: selected.id, sent: sent.uint64Value, answered: answered.uint64Value)
        }
        let rxStream = inboundID.map { $0 + "/" + ((inbound?.values["ssrc"] as? NSNumber)?.stringValue ?? "") }
        let txStream = outbound.map { $0.key + "/" + (($0.value.values["ssrc"] as? NSNumber)?.stringValue ?? "") }
        // Link the sender to its microphone. An ambiguous or missing source
        // must not turn into zero captured audio.
        let mediaSourceID = outbound?.value.values["mediaSourceId"] as? String
        let sources = stats.filter {
            $0.value.type == "media-source" && ($0.value.values["kind"] as? String) == "audio"
                && (mediaSourceID == nil || mediaSourceID == $0.key)
        }
        let source = sources.count == 1 ? sources.first : nil
        return RTCQualityMeter.Reading(
            inboundID: rxStream, outboundID: txStream, transport: CallQuality.safeTransport(path),
            rtt: (pair?.values["currentRoundTripTime"] as? NSNumber)?.doubleValue,
            remoteRtt: (remote?.values["roundTripTime"] as? NSNumber)?.doubleValue,
            jitter: (inbound?.values["jitter"] as? NSNumber)?.doubleValue,
            received: (inbound?.values["packetsReceived"] as? NSNumber)?.intValue,
            lost: (inbound?.values["packetsLost"] as? NSNumber)?.intValue,
            sent: (outbound?.value.values["packetsSent"] as? NSNumber)?.intValue,
            remoteLost: (remote?.values["packetsLost"] as? NSNumber)?.intValue,
            concealed: (inbound?.values["concealedSamples"] as? NSNumber)?.doubleValue,
            totalSamples: (inbound?.values["totalSamplesReceived"] as? NSNumber)?.doubleValue,
            bufferDelay: (inbound?.values["jitterBufferDelay"] as? NSNumber)?.doubleValue,
            emitted: (inbound?.values["jitterBufferEmittedCount"] as? NSNumber)?.doubleValue,
            targetDelay: (inbound?.values["jitterBufferTargetDelay"] as? NSNumber)?.doubleValue,
            removed: (inbound?.values["removedSamplesForAcceleration"] as? NSNumber)?.doubleValue,
            checks: checks,
            reportUs: report.timestamp_us,
            sourceID: source?.key,
            captureDuration: (source?.value.values["totalSamplesDuration"] as? NSNumber)?.doubleValue
        )
    }
    #endif

    private func startNetworkHandoffMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Remember offline transitions too: a new NAT binding may use the same Wi-Fi interface.
            let primary: String
            if path.status != .satisfied { primary = "" }
            else if path.usesInterfaceType(.wiredEthernet) { primary = "ethernet" }
            else if path.usesInterfaceType(.wifi) { primary = "wifi" }
            else if path.usesInterfaceType(.cellular) { primary = "cellular" }
            else { primary = "other" }

            self.lock.lock()
            let prev = self.lastNetworkSignature
            self.lastNetworkSignature = primary
            let changed = self.activeCallID != nil && prev != nil && prev != primary && !primary.isEmpty
            if changed { self.watchdog.needsHandoff = true }
            let generation = self.sessionGeneration
            self.lock.unlock()

            if changed {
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
    private func markRemoteReadyAndFlushCandidates(for pc: RTCPeerConnection, accepted sdp: String? = nil) -> Bool {
        lock.lock()
        guard peerConnection === pc else {
            lock.unlock()
            return false
        }
        if let sdp { watchdog.offers.accepted(sdp) }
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
            qualityMeter.pause()
        }
        watchdog.disconnectedAt = newState == .disconnected ? ProcessInfo.processInfo.systemUptime : nil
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

#if canImport(WebRTC)
private extension CallQuality {
    mutating func addAudioWindow(_ window: CBVoiceWindow) {
        mic_samples = Int(window.micSamples)
        mic_fill_samples = Int(window.padding)
        mic_discard_samples = Int(window.inputDiscard)
        mic_gap_ms = Int(window.inputGap)
        speaker_gap_ms = Int(window.outputGap)
        speaker_compressed_samples = Int(window.compressed)
        speaker_discard_samples = Int(window.speakerDiscard)
        speaker_starved_samples = Int(window.starved)
        speaker_queue_peak_samples = Int(window.queuePeak)
        audio_tick_gap_ms = Int(window.tickGap)
        audio_io_errors = Int(window.errors)
        audio_io_restarts = Int(window.restarts)
        audio_io_status = Int(window.lastStatus)
    }
}
#endif
