import AudioToolbox
import AVFoundation
import CoreAudio
import MurmurObjC

/// Your side of a meeting: the microphone, heard continuously (not only while a key is held), as one channel at one
/// rate for the whole meeting. A plain engine of its own, beside dictation's (macOS lets both read the microphone).
///
/// It keeps itself going. A call app setting the microphone up for the call changes its format, and macOS then stops
/// every engine reading it, without an error: your side went missing from the rest of the meeting. So it starts again
/// when macOS says the setup changed, when no sound arrives for three seconds, when it only gets digital silence, and
/// when the microphone to use changes (AirPods put in halfway).
final class LiveMicrophone: @unchecked Sendable {
    /// Everything that starts, stops or replaces the engine runs here, one at a time.
    private let control = DispatchQueue(label: "murmur.meeting.microphone", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var watch: DispatchSourceTimer?
    private var changes: NSObjectProtocol?
    private var stopped = true
    private var deviceUID: String?
    private var choose: (() -> AudioDevices.Input?)?
    private var note: ((String) -> Void)?
    private var silentRestarts = 0

    private let lock = NSLock()
    private var channel: Int?
    /// Which engine buffers are taken from (one that's been replaced may still deliver a last one).
    private var current = 0
    private var converter: (from: Double, made: AVAudioConverter)?
    private var lastBuffer = Date()
    private var lastSound = Date()
    private var seconds = 0.0
    private var loudest: Float = 0
    private var restarts = 0
    /// The rate samples are handed on at: the first engine's, whatever the microphone changes to later.
    private(set) var rate: Double = 48_000
    /// Called on the audio thread with each buffer, as one channel.
    private var onSamples: (([Float]) -> Void)?

    /// Starts on `device` (nil: the system's default). `handler` is given the sample rate and returns what's called
    /// with each buffer. `choose`: the microphone to use as the meeting goes on; `note`: what to log.
    func start(_ device: AudioDevices.Input?, choose: (() -> AudioDevices.Input?)? = nil, note: ((String) -> Void)? = nil,
               handler: (Double) -> ([Float]) -> Void) throws {
        stop()
        let opened: Double = try control.sync {
            self.choose = choose
            self.note = note
            stopped = false
            silentRestarts = 0
            lock.withLock {
                (seconds, loudest, restarts, converter) = (0, 0, 0, nil)
                (lastBuffer, lastSound) = (Date(), Date())
            }
            do {
                return try open(device)
            } catch {
                // Once more: the call app may have been setting the same microphone up at that moment.
                Thread.sleep(forTimeInterval: 0.25)
                return try open(device)
            }
        }
        let receive = handler(opened)
        lock.withLock {
            rate = opened
            onSamples = receive
        }
        guard choose != nil else { return }
        control.sync {
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            watch = timer
        }
    }

    func stop() {
        control.sync {
            stopped = true
            watch?.cancel()
            watch = nil
            close()
        }
        lock.withLock { onSamples = nil }
    }

    /// How long it has given nothing but digital silence (a microphone muted by its own switch, or taken by another app).
    var silentFor: TimeInterval { lock.withLock { Date().timeIntervalSince(lastSound) } }

    /// "132 s heard, loudest −21 dB, started again 1 time", for the log.
    var summary: String {
        lock.withLock {
            String(format: "%.0f s heard, loudest %.0f dB, started again %d time%@", seconds,
                   20 * log10(max(loudest, 1e-6)), restarts, restarts == 1 ? "" : "s")
        }
    }

    // MARK: On `control`

    /// Opens a new engine on `device`; returns the microphone's rate.
    private func open(_ device: AudioDevices.Input?) throws -> Double {
        close()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let pointed = device.map { $0.uid != AudioDevices.defaultInput()?.uid } ?? false
        if let device, pointed {
            guard let unit = input.audioUnit else { throw VoiceError.cantUse(device.name) }
            var id = device.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw VoiceError.cantUse(device.name) }
        }
        // The format the microphone itself reports when pointed at one (the node's own can still be the last one's).
        let format = pointed ? input.inputFormat(forBus: 0) : input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.noMicrophone }
        let mine: Int = lock.withLock {
            channel = format.channelCount > 1 ? nil : -1
            current += 1
            return current
        }
        if let exception = MurmurCatchException({
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                self?.receive(buffer, from: mine)
            }
        }) {
            throw VoiceError.audioEngine(exception.reason ?? exception.name.rawValue)
        }
        var startError: Error?
        let exception = MurmurCatchException {
            engine.prepare()
            do { try engine.start() } catch { startError = error }
        }
        if exception != nil || startError != nil {
            _ = MurmurCatchException { input.removeTap(onBus: 0) }
            if let startError { throw startError }
            throw VoiceError.audioEngine(exception?.reason ?? "the audio engine didn't start")
        }
        self.engine = engine
        deviceUID = device?.uid
        changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                         queue: nil) { [weak self] _ in
            // Not in the notification itself (the engine can't be let go of there), and once the change has settled.
            self?.control.asyncAfter(deadline: .now() + 0.3) {
                guard let self, self.engine === engine, !engine.isRunning else { return }
                self.restart("its setup changed (the call app took it)")
            }
        }
        return format.sampleRate
    }

    private func close() {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        guard let engine else { return }
        _ = MurmurCatchException {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        self.engine = nil
    }

    private func check() {
        guard !stopped else { return }
        let (sinceBuffer, sinceSound) = lock.withLock {
            (Date().timeIntervalSince(lastBuffer), Date().timeIntervalSince(lastSound))
        }
        if sinceBuffer > 3 {
            restart(String(format: "no sound from it for %.0f s", sinceBuffer))
        } else if let wanted = choose?(), wanted.uid != deviceUID {
            restart("the microphone is now \(wanted.name)")
        } else if sinceSound > 8, silentRestarts < 3, sinceSound > Double(silentRestarts + 1) * 8 {
            // Exactly zero, not a quiet room. A few tries only: it may be muted on purpose.
            silentRestarts += 1
            restart("only digital silence from it")
        } else if sinceSound < 2 {
            silentRestarts = 0
        }
    }

    private func restart(_ why: String) {
        guard !stopped else { return }
        let device = choose?()
        deviceUID = device?.uid
        let tries: Int = lock.withLock {
            restarts += 1
            lastBuffer = Date()
            return restarts
        }
        do {
            let rate = try open(device)
            note?(String(format: "your microphone started again: %@ (%@, %.0f Hz)", why, device?.name ?? "default", rate))
        } catch {
            if tries <= 10 { note?("your microphone couldn't start again (\(why)): \(error.localizedDescription)") }
        }
    }

    // MARK: On the audio thread

    private func receive(_ buffer: AVAudioPCMBuffer, from source: Int) {
        let (decided, live) = lock.withLock { (channel, source == current) }
        guard live, let made = MicRecorder.mono(buffer, channel: decided) else { return }
        let (mono, use) = made
        var peak: Float = 0
        for value in mono { peak = max(peak, abs(value)) }
        let from = buffer.format.sampleRate
        let (handOn, wanted): ((([Float]) -> Void)?, Double) = lock.withLock {
            if decided == nil, use != nil { channel = use }
            let now = Date()
            lastBuffer = now
            if peak > 1e-5 {
                lastSound = now
            } else if let decided, decided >= 0, now.timeIntervalSince(lastSound) > 2 {
                channel = nil   // the channel kept has gone dead: chosen again from the next sound
            }
            seconds += Double(mono.count) / from
            loudest = max(loudest, peak)
            return (onSamples, rate)
        }
        guard let handOn else { return }
        handOn(from == wanted ? mono : resampled(mono, from: from, to: wanted))
    }

    /// The microphone changed rate during the meeting: its sound at the rate the meeting began with.
    private func resampled(_ samples: [Float], from: Double, to: Double) -> [Float] {
        guard let source = AVAudioFormat(standardFormatWithSampleRate: from, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: to, channels: 1) else { return [] }
        if converter?.from != from {
            guard let made = AVAudioConverter(from: source, to: target) else { return [] }
            converter = (from, made)
        }
        guard let converter = converter?.made,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: target,
                                            frameCapacity: AVAudioFrameCount(Double(samples.count) * to / from) + 64),
              let into = input.floatChannelData?[0] else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        for (index, value) in samples.enumerated() { into[index] = value }
        var given = false
        var problem: NSError?
        converter.convert(to: output, error: &problem) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return input
        }
        guard problem == nil, let data = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }
}

/// The other side of a meeting: the sound the Mac plays (the call), taken with a Core Audio process tap (macOS
/// 14.2 and later) before it reaches the speakers or headphones, as one channel. Everything playing is in it except
/// Murmur's own sound; it doesn't change what you hear.
///
/// macOS asks once for permission ("System Audio Recording Only", under Privacy & Security › Screen & System Audio
/// Recording). Without it the tap gives silence rather than an error, which MeetingMode notices and explains.
@available(macOS 14.2, *)
final class CallAudio: @unchecked Sendable {
    enum Failure: LocalizedError {
        case status(String, OSStatus)
        case format

        var errorDescription: String? {
            switch self {
            case .status(let what, let status): return "Couldn't \(what) (\(status))."
            case .format: return "The call's sound came in a format Murmur can't read."
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "murmur.meeting.call", qos: .userInitiated)
    private(set) var rate: Double = 48_000
    private var channels = 1
    private var interleaved = true
    /// Called on the tap's queue with each buffer, as one channel.
    private var onSamples: (([Float]) -> Void)?

    /// `handler` is given the sample rate and returns what's called with each buffer.
    func start(handler: (Double) -> ([Float]) -> Void) throws {
        let own = Self.ownProcess().map { [$0] } ?? []
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: own)
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Murmur meeting notes"
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw Failure.status("listen to the call's sound", status) }
        tapID = tap

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream)
        guard status == noErr else { stop(); throw Failure.status("read the call's sound format", status) }
        guard stream.mFormatID == kAudioFormatLinearPCM, stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              stream.mBitsPerChannel == 32, stream.mSampleRate > 0 else { stop(); throw Failure.format }
        rate = stream.mSampleRate
        channels = max(1, Int(stream.mChannelsPerFrame))
        interleaved = stream.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        onSamples = handler(rate)

        // A private device made of the tap (and the output it listens to), which is what can be read.
        guard let output = Self.defaultOutputUID() else { stop(); throw Failure.status("find the Mac's sound output", -1) }
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Murmur meeting notes",
            kAudioAggregateDeviceUIDKey: "murmur.meeting.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: output,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate)
        guard status == noErr else { stop(); throw Failure.status("set up the call's sound", status) }
        aggregateID = aggregate

        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { [weak self] _, input, _, _, _ in
            self?.receive(input)
        }
        guard status == noErr, let proc else { stop(); throw Failure.status("read the call's sound", status) }
        procID = proc
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else { stop(); throw Failure.status("start reading the call's sound", status) }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                _ = AudioDeviceStop(aggregateID, procID)
                _ = AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { _ = AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func receive(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, let data = first.mData else { return }
        var mono: [Float]
        if interleaved || list.count == 1 {
            let step = interleaved ? channels : 1
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / step
            let samples = data.assumingMemoryBound(to: Float.self)
            mono = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<step { sum += samples[i * step + c] }
                mono[i] = sum / Float(step)
            }
        } else {
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            mono = [Float](repeating: 0, count: frames)
            for buffer in list {
                guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size) { mono[i] += pointer[i] }
            }
            let scale = 1 / Float(list.count)
            for i in 0..<frames { mono[i] *= scale }
        }
        guard !mono.isEmpty else { return }
        onSamples?(mono)
    }

    /// Murmur's own process, so its sounds stay out of the call's.
    private static func ownProcess() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputUID() -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return AudioDevices.string(id, kAudioDevicePropertyDeviceUID)
    }
}

/// Which apps have the microphone on now, to notice a meeting starting (Zoom, Teams, Meet in a browser…) and ending.
/// macOS 14.2 and later, where Core Audio lists the processes using audio.
enum MicUsers {
    /// A meeting app with the microphone on, by its name; nil when none is.
    static func meetingApp() -> String? { meeting()?.name }

    /// A meeting app with the microphone on: its name, and the bundle identifier of its app (a browser's helper
    /// process counts as the browser).
    static func meeting() -> (name: String, bundle: String)? {
        guard #available(macOS 14.2, *) else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        for process in processes() where isRunningInput(process) && pid(process) != own {
            guard let bundle = AudioDevices.string(process, kAudioProcessPropertyBundleID) else { continue }
            for (prefix, name) in known where bundle == prefix || bundle.hasPrefix(prefix + ".") {
                return (name, prefix == "com.apple.WebKit.GPU" ? "com.apple.Safari"
                        : prefix == "com.apple.avconferenced" ? "com.apple.FaceTime" : prefix)
            }
        }
        return nil
    }

    /// Another app is playing sound now (a film, a video, music, a call): what Live's microphone would pick up from
    /// the speakers. System daemons (no bundle identifier) and Murmur itself don't count.
    static func otherAppPlaying() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        let own = ProcessInfo.processInfo.processIdentifier
        for process in processes() where isRunning(process, kAudioProcessPropertyIsRunningOutput) && pid(process) != own {
            if let bundle = AudioDevices.string(process, kAudioProcessPropertyBundleID), !bundle.isEmpty { return true }
        }
        return false
    }

    /// The name shown for an app's bundle identifier when it's a meeting app or a browser (a call on the web).
    static func meetingName(_ bundle: String) -> String? {
        for (prefix, name) in known where bundle == prefix || bundle.hasPrefix(prefix + ".") { return name }
        return nil
    }

    private static let known: [(String, String)] = [
        ("us.zoom.xos", "Zoom"), ("com.microsoft.teams2", "Teams"), ("com.microsoft.teams", "Teams"),
        ("com.apple.FaceTime", "FaceTime"), ("com.apple.avconferenced", "FaceTime"),
        ("com.cisco.webexmeetingsapp", "Webex"), ("Cisco-Systems.Spark", "Webex"), ("com.webex.meetingmanager", "Webex"),
        ("com.tinyspeck.slackmacgap", "Slack"), ("com.hnc.Discord", "Discord"), ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("com.google.Chrome", "Chrome"), ("com.apple.Safari", "Safari"), ("com.apple.WebKit.GPU", "Safari"),
        ("company.thebrowser.Browser", "Arc"), ("com.microsoft.edgemac", "Edge"), ("org.mozilla.firefox", "Firefox"),
        ("com.brave.Browser", "Brave"), ("com.vivaldi.Vivaldi", "Vivaldi"),
    ]

    @available(macOS 14.2, *)
    private static func processes() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    @available(macOS 14.2, *)
    private static func isRunningInput(_ process: AudioObjectID) -> Bool {
        isRunning(process, kAudioProcessPropertyIsRunningInput)
    }

    @available(macOS 14.2, *)
    private static func isRunning(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr && value != 0
    }

    @available(macOS 14.2, *)
    private static func pid(_ process: AudioObjectID) -> pid_t {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        _ = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value)
        return value
    }
}
