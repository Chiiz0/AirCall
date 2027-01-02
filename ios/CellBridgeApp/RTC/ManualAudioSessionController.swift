import Foundation

/// UI requests and route notifications can race each other, a hold, or a
/// provider reset. Only the latest request for the active session may apply.
struct SpeakerRouteState {
    struct Request: Equatable, Sendable {
        let revision: UInt64
        let enabled: Bool
    }

    private(set) var active = false
    private(set) var interrupted = false
    private(set) var generation: UInt64 = 0
    private(set) var activatedAt: Int64?
    private var revision: UInt64 = 0
    private var desiredSpeaker = false
    private var pending = false
    private var appliedSpeakerOverride = false

    var request: Request? {
        guard active, !interrupted, pending else { return nil }
        return Request(revision: revision, enabled: desiredSpeaker)
    }

    mutating func activate(at time: Int64) {
        guard !active else { return }
        active = true
        activatedAt = time
        interrupted = false
        generation &+= 1
    }

    mutating func invalidate(deactivate: Bool) {
        if deactivate { active = false }
        activatedAt = nil
        interrupted = false
        generation &+= 1
        revision &+= 1
        pending = false
        desiredSpeaker = false
    }

    @discardableResult
    mutating func select(_ speaker: Bool) -> Request? {
        guard !pending || desiredSpeaker != speaker else { return nil }
        revision &+= 1
        desiredSpeaker = speaker
        pending = true
        return request
    }

    mutating func accessoryConnected() -> Request? {
        guard desiredSpeaker else { return nil }
        return select(false)
    }

    // Only release an override actually made by this app. An external
    // route or a speaker selected by the system belongs to the user.
    mutating func releasePreviousOverride(speaker: Bool) -> Request? {
        guard active, !interrupted, !pending, !desiredSpeaker, appliedSpeakerOverride else { return nil }
        if !speaker { appliedSpeakerOverride = false; return nil }
        return select(false)
    }

    mutating func interrupt(_ began: Bool) -> Request? {
        guard active, began != interrupted else { return nil }
        interrupted = began
        revision &+= 1
        if began { pending = pending || desiredSpeaker }
        return request
    }

    mutating func complete(_ action: Request, result: AudioRouteJournal.Event) -> Bool {
        // An override already inside the system call can finish after a second
        // tap or even after teardown. Its effect still needs to be accounted for.
        if result == .applied { appliedSpeakerOverride = action.enabled }
        guard request == action else { return false }
        pending = false
        if result == .failed { desiredSpeaker = false }
        return true
    }

    /// Do not let a late notification undo a more recent tap, nor reassert
    /// the speaker after the system has switched away from it.
    mutating func observe(speaker: Bool) -> Bool {
        guard active, !interrupted, !pending else { return false }
        if !speaker {
            desiredSpeaker = false
            appliedSpeakerOverride = false
        }
        return true
    }
}

struct AudioRouteJournal {
    enum Event: Int {
        case request = 1, applied, unchanged, failed, routeChanged, formatChanged
        case activated, interruptionBegan, interruptionEnded
    }

    struct Format: Equatable {
        let rateHz: Int
        let bufferUs: Int
        let inputs: Int
        let outputs: Int
    }

    let callID: String
    private var lastKey: Int64 = 0
    private var format: Format?

    init(callID: String) { self.callID = callID }

    mutating func changed(to value: Format) -> Bool {
        defer { format = value }
        return format != nil && format != value
    }

    mutating func row(_ event: Event, at time: Int64, reason: Int? = nil, requested: Bool? = nil,
                      speaker: Bool? = nil, elapsed: Int? = nil) -> CallQuality {
        // SQLite keys are unique per call, source and millisecond. Keep the
        // actual event timestamp separately, including simultaneous events.
        lastKey = max(lastKey + 1, time)
        return CallQuality(call_id: callID, source: "ios_audio", sampled_at_ms: lastKey,
                           route_at_ms: time, route_event: event.rawValue, route_reason: reason,
                           speaker_requested: requested, speaker_active: speaker,
                           sample_rate_hz: format?.rateHz, io_buffer_us: format?.bufferUs,
                           input_channels: format?.inputs, output_channels: format?.outputs,
                           route_apply_ms: elapsed)
    }
}

#if os(iOS)
import AVFAudio
#if canImport(WebRTC)
import WebRTC
#endif

/// Manual CallKit/LiveCommunicationKit activation is synchronous. User-driven
/// overrides run separately so a hardware format change cannot stall the UI.
public final class ManualAudioSessionController: @unchecked Sendable {
    public static let shared = ManualAudioSessionController()

    private let lock = NSLock()
    // Separate from the state lock. System notifications can reenter the
    // controller during activation and must never wait for configuration.
    private let lifecycleLock = NSLock()
    private static let preferredRate = 48_000.0
    private static let preferredDuration = 0.020
    private static let options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]
    private let routeQueue = DispatchQueue(label: "com.cellbridge.ios.audio.route", qos: .userInitiated)
    #if canImport(WebRTC)
    let device = CBVoiceDevice()
    #endif
    private var state = SpeakerRouteState()
    private var journal: AudioRouteJournal?
    private var consumer: (@Sendable (CallQuality) -> Void)?
    private var speakerCallback: (@Sendable (Bool) -> Void)?
    public var isCallAudioActive: Bool { lock.withLock { state.active } }
    public var onSpeakerStateChanged: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { speakerCallback } }
        set { lock.withLock { speakerCallback = newValue } }
    }

    private init() {
        #if canImport(WebRTC)
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.device.resetHardware() }
        #endif
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] note in self?.handleRouteChange(note) }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] note in self?.handleInterruption(note) }
    }

    func observe(callID: String, deliver: @escaping @Sendable (CallQuality) -> Void) {
        let activation: (Int64, UInt64)? = lock.withLock {
            consumer = deliver
            guard journal?.callID != callID else { return nil }
            if let journal, journal.callID != callID { state.invalidate(deactivate: false) }
            #if canImport(WebRTC)
            device.inCall = false
            device.held = false
            device.muted = false
            _ = device.takeWindow()
            #endif
            journal = AudioRouteJournal(callID: callID)
            return state.activatedAt.map { ($0, state.generation) }
        }
        if let (time, generation) = activation {
            scheduleObservation(.activated, at: time, generation: generation)
        }
    }

    func stopObserving(callID: String) {
        lock.withLock {
            guard journal?.callID == callID else { return }
            state.invalidate(deactivate: false)
            #if canImport(WebRTC)
            device.inCall = false
            #endif
            journal = nil
            consumer = nil
        }
    }

    /// Never hold the state lock while calling AVFAudio or WebRTC.
    /// Route changes can synchronously notify this controller again.
    public func configureManualLockAtLaunch() {
        #if canImport(WebRTC)
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = Self.options
        config.sampleRate = Self.preferredRate
        config.ioBufferDuration = Self.preferredDuration
        RTCAudioSessionConfiguration.setWebRTC(config)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        rtc.useManualAudio = true
        rtc.isAudioEnabled = false
        try? rtc.setCategory(.playAndRecord, mode: .voiceChat, options: Self.options)
        rtc.unlockForConfiguration()
        #else
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: Self.options)
        #endif
    }

    /// Only called from the system's didActivate callback. Leave the active
    /// route alone unless the user explicitly chose an output before answer.
    public func handleSystemDidActivate(_ audioSession: AVAudioSession) {
        let at = Self.now
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        #if canImport(WebRTC)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.audioSessionDidActivate(audioSession)
        rtc.lockForConfiguration()
        if audioSession.category != .playAndRecord || audioSession.mode != .voiceChat
            || !audioSession.categoryOptions.isSuperset(of: Self.options) {
            try? rtc.setCategory(.playAndRecord, mode: .voiceChat, options: Self.options)
        }
        if audioSession.preferredIOBufferDuration != Self.preferredDuration {
            try? rtc.setPreferredIOBufferDuration(Self.preferredDuration)
        }
        if audioSession.preferredSampleRate != Self.preferredRate {
            try? rtc.setPreferredSampleRate(Self.preferredRate)
        }
        rtc.unlockForConfiguration()
        rtc.isAudioEnabled = true
        device.interrupted = false
        device.systemActive = true
        #else
        try? audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: Self.options)
        try? audioSession.setPreferredIOBufferDuration(Self.preferredDuration)
        try? audioSession.setPreferredSampleRate(Self.preferredRate)
        #endif
        let (generation, request, attached) = lock.withLock {
            state.activate(at: at)
            return (state.generation, state.request, journal != nil)
        }
        if attached { scheduleObservation(.activated, at: at, generation: generation) }
        if let request { schedule(request, generation: generation) }
    }

    public func handleSystemDidDeactivate(_ audioSession: AVAudioSession) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.withLock { state.invalidate(deactivate: true) }
        #if canImport(WebRTC)
        device.systemActive = false
        let rtc = RTCAudioSession.sharedInstance()
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(audioSession)
        #endif
    }

    public func handleProviderDidReset() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.withLock { state.invalidate(deactivate: true) }
        #if canImport(WebRTC)
        device.systemActive = false
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        #endif
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    public func setSpeakerphone(_ enabled: Bool) {
        let at = Self.now
        let (generation, request) = lock.withLock { (state.generation, state.select(enabled)) }
        record(.request, at: at, generation: generation, requested: enabled)
        if let request { schedule(request, generation: generation) }
    }

    private func schedule(_ request: SpeakerRouteState.Request, generation: UInt64) {
        routeQueue.async { [weak self] in self?.apply(request, generation: generation) }
    }

    private func apply(_ action: SpeakerRouteState.Request, generation: UInt64) {
        guard lock.withLock({ state.request == action }) else { return }
        let session = AVAudioSession.sharedInstance()
        // A speaker override can rebuild both hardware paths. Prefer a
        // pause in conversation. Never delay a move away from speaker,
        // an accessory handoff, or a newer user choice.
        #if canImport(WebRTC)
        if action.enabled && !Self.speaker(session) &&
            session.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.160
            while device.recentSpeech && ProcessInfo.processInfo.systemUptime < deadline {
                guard lock.withLock({ state.request == action }) else { return }
                Thread.sleep(forTimeInterval: 0.010)
            }
        }
        #endif
        let start = ProcessInfo.processInfo.systemUptime
        let result: AudioRouteJournal.Event
        do {
            #if canImport(WebRTC)
            let rtc = RTCAudioSession.sharedInstance()
            rtc.lockForConfiguration()
            defer { rtc.unlockForConfiguration() }
            #endif
            // The request may have been superseded while waiting on WebRTC.
            guard lock.withLock({ state.request == action }) else { return }
            if Self.speaker(session) == action.enabled {
                result = .unchanged
            } else {
                #if canImport(WebRTC)
                try rtc.overrideOutputAudioPort(action.enabled ? .speaker : .none)
                #else
                try session.overrideOutputAudioPort(action.enabled ? .speaker : .none)
                #endif
                result = .applied
            }
        } catch {
            result = .failed
        }
        let elapsed = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
        let activeSpeaker = Self.speaker(session)
        record(result, at: Self.now, generation: generation, requested: action.enabled,
               speaker: activeSpeaker, elapsed: elapsed)
        if lock.withLock({ state.complete(action, result: result) }) {
            onSpeakerStateChanged?(activeSpeaker)
        }
    }

    private func handleRouteChange(_ note: Notification) {
        let at = Self.now
        let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.intValue
        let accessory = raw == Int(AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue)
        let (generation, request) = lock.withLock {
            (state.generation, accessory ? state.accessoryConnected() : nil)
        }
        scheduleObservation(.routeChanged, at: at, generation: generation, reason: raw)
        if let request { schedule(request, generation: generation) }
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let at = Self.now
        let began = type == .began
        #if canImport(WebRTC)
        device.interrupted = began
        #endif
        let (generation, request) = lock.withLock { (state.generation, state.interrupt(began)) }
        scheduleObservation(began ? .interruptionBegan : .interruptionEnded, at: at, generation: generation)
        if let request { schedule(request, generation: generation) }
    }

    private static func speaker(_ session: AVAudioSession) -> Bool {
        session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    private func scheduleObservation(_ event: AudioRouteJournal.Event, at time: Int64,
                                     generation: UInt64, reason: Int? = nil) {
        routeQueue.async { [weak self] in
            guard let self, self.lock.withLock({ self.state.active && self.state.generation == generation }) else { return }
            let session = AVAudioSession.sharedInstance()
            let speaker = Self.speaker(session)
            self.record(event, at: time, generation: generation, speaker: speaker, reason: reason,
                        format: Self.format(session))
            if event == .activated, let release = self.lock.withLock({
                self.state.generation == generation ? self.state.releasePreviousOverride(speaker: speaker) : nil
            }) {
                self.schedule(release, generation: generation)
            }
            if self.lock.withLock({ self.state.generation == generation && self.state.observe(speaker: speaker) }) {
                self.onSpeakerStateChanged?(speaker)
            }
            // Sample once after the route has settled. Only public AVAudioSession
            // properties are used; format notifications internal to iOS are private.
            if event == .routeChanged || event == .activated {
                self.routeQueue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                    guard let self, self.lock.withLock({ self.state.active && self.state.generation == generation }) else { return }
                    let current = AVAudioSession.sharedInstance()
                    self.record(nil, at: Self.now, generation: generation, speaker: Self.speaker(current),
                                format: Self.format(current))
                }
            }
        }
    }

    private static func format(_ session: AVAudioSession) -> AudioRouteJournal.Format? {
        let rate = session.sampleRate, duration = session.ioBufferDuration
        guard rate.isFinite, duration.isFinite, rate > 0, duration > 0 else { return nil }
        return .init(rateHz: Int(rate.rounded()), bufferUs: Int((duration * 1_000_000).rounded()),
                     inputs: session.inputNumberOfChannels, outputs: session.outputNumberOfChannels)
    }

    private func record(_ event: AudioRouteJournal.Event?, at time: Int64, generation: UInt64,
                        requested: Bool? = nil, speaker: Bool? = nil, elapsed: Int? = nil,
                        reason: Int? = nil, format: AudioRouteJournal.Format? = nil) {
        lock.lock()
        guard state.generation == generation, let consumer, var log = journal else { lock.unlock(); return }
        let changed = format.map { log.changed(to: $0) } ?? false
        let row = event.map { log.row($0, at: time, reason: reason, requested: requested,
                                    speaker: speaker, elapsed: elapsed) }
        let update = changed ? log.row(.formatChanged, at: Self.now, speaker: speaker) : nil
        journal = log
        lock.unlock()
        if let row { consumer(row) }
        if let update { consumer(update) }
    }
}
#endif
