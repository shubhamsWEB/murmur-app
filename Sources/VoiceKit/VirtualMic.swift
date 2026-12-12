import AVFoundation
import CoreAudio
import CryptoKit
import Foundation

/// The virtual microphone your translated speech goes into the call through (Phase 5): BlackHole 2ch, downloaded from
/// its maker when you ask (never bundled: it's GPL), checked against the SHA-256 pinned here, and installed with one
/// administrator prompt; Core Audio is restarted so no reboot is needed (sound cuts out for about a second).
///
/// While interpreting is on, the Mac's default microphone is BlackHole, so calls in a browser and apps left on
/// "Default" hear the translation. The real microphone is saved first, and put back when interpreting turns off, when
/// Murmur quits, or on the next launch after a crash. Murmur itself always listens to the real one.
@MainActor
public enum VirtualMic {
    public static let downloadURL = URL(string: "https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg")!
    /// Checked by us against the file at that address (26 Nov 2026), as Cicada pins it.
    public static let sha256 = "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
    static let realMicKey = "interpreter.realMic"
    static let activeKey = "interpreter.active"

    public enum Problem: LocalizedError {
        case download(String), checksum(String), install(String), notFound

        public var errorDescription: String? {
            switch self {
            case .download(let why): return "Couldn't download BlackHole: \(why)"
            case .checksum(let got): return "The BlackHole download isn't the file Murmur expects (SHA-256 \(got.prefix(12))…), so it wasn't installed."
            case .install(let why): return "BlackHole wasn't installed: \(why)"
            case .notFound: return "BlackHole was installed but doesn't show as a microphone yet. Try again in a moment, or restart the Mac."
            }
        }
    }

    // MARK: Is it there

    /// BlackHole 2ch as a device (input and output), when installed.
    public static var device: AudioDevices.Input? {
        AudioDevices.inputs().first { $0.uid.hasPrefix("BlackHole2ch") || $0.name.hasPrefix("BlackHole 2ch") }
    }

    public static var isInstalled: Bool { device != nil }

    // MARK: Installing

    /// Downloads, checks and installs BlackHole; `step` says how far along it is.
    public static func install(step: @escaping @MainActor (String) -> Void) async throws {
        step("Downloading BlackHole (about 100 KB)…")
        let data: Data
        do {
            let (got, response) = try await URLSession.shared.data(from: downloadURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw Problem.download("the server answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            data = got
        } catch let problem as Problem {
            throw problem
        } catch {
            throw Problem.download(error.localizedDescription)
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Problem.checksum(digest) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-blackhole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let package = folder.appendingPathComponent("BlackHole2ch-0.7.1.pkg")
        try data.write(to: package)
        defer { try? FileManager.default.removeItem(at: folder) }
        step("Installing: macOS asks for your password…")
        let command = Self.installCommand(package.path)
        let script = "do shell script \"\(command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        let (status, output) = await run("/usr/bin/osascript", ["-e", script])
        guard status == 0 else {
            throw Problem.install(output.contains("-128") ? "the password prompt was cancelled" : String(output.suffix(200)))
        }
        step("Waiting for the Mac's sound to come back…")
        for _ in 0..<40 {
            if isInstalled { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        throw Problem.notFound
    }

    /// Installs the package, then restarts the Mac's sound so BlackHole shows up without a reboot. Only the install
    /// can fail the command: recent macOS refuses `launchctl kickstart` on coreaudiod ("Operation not permitted"), even
    /// as an administrator, so stopping it with `killall` (launchd starts it again at once) is tried next, and if
    /// neither works the wait below says to restart the Mac.
    static func installCommand(_ package: String) -> String {
        "/usr/sbin/installer -pkg \(quoted(package)) -target / && "
            + "{ /bin/launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null"
            + " || /usr/bin/killall coreaudiod 2>/dev/null; true; }"
    }

    static func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func run(_ tool: String, _ arguments: [String]) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { process in
                let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                continuation.resume(returning: (process.terminationStatus, text))
            }
            do { try process.run() } catch { continuation.resume(returning: (-1, error.localizedDescription)) }
        }
    }

    // MARK: The Mac's default microphone

    /// While interpreting: BlackHole is the default microphone; the real one is saved to be put back.
    @discardableResult
    public static func becomeDefault() -> Bool {
        guard let blackhole = device else { return false }
        if let current = AudioDevices.defaultInput(), current.uid != blackhole.uid {
            UserDefaults.standard.set(current.uid, forKey: realMicKey)
        }
        UserDefaults.standard.set(true, forKey: activeKey)
        return setDefaultInput(blackhole.id)
    }

    /// The real microphone back as the default (interpreting off, Murmur quitting, or launching after a crash).
    public static func restoreDefault() {
        defer { UserDefaults.standard.set(false, forKey: activeKey) }
        guard UserDefaults.standard.bool(forKey: activeKey) || AudioDevices.defaultInput()?.uid == device?.uid else { return }
        if let real = realMicrophone { setDefaultInput(real.id) }
    }

    /// Launching after interpreting was left on (a crash): the real microphone back.
    public static func restoreAfterCrash() {
        if UserDefaults.standard.bool(forKey: activeKey) { restoreDefault() }
    }

    /// The real microphone saved when interpreting began (or, failing that, the built-in one).
    public static var realMicrophone: AudioDevices.Input? {
        let all = AudioDevices.inputs().filter { !isBlackHole($0) }
        if let uid = UserDefaults.standard.string(forKey: realMicKey), let saved = all.first(where: { $0.uid == uid }) { return saved }
        return all.first(where: \.isBuiltIn) ?? all.first
    }

    static func isBlackHole(_ input: AudioDevices.Input) -> Bool {
        input.uid.hasPrefix("BlackHole") || input.name.hasPrefix("BlackHole")
    }

    /// What Murmur listens to instead of a default that's BlackHole: the real microphone.
    public nonisolated static func standIn(for input: AudioDevices.Input?) -> AudioDevices.Input? {
        guard let input, input.uid.hasPrefix("BlackHole") || input.name.hasPrefix("BlackHole") else { return input }
        let all = AudioDevices.inputs().filter { !($0.uid.hasPrefix("BlackHole") || $0.name.hasPrefix("BlackHole")) }
        if let uid = UserDefaults.standard.string(forKey: "interpreter.realMic"), let saved = all.first(where: { $0.uid == uid }) {
            return saved
        }
        return all.first(where: \.isBuiltIn) ?? all.first ?? input
    }

    @discardableResult
    static func setDefaultInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }
}

/// Plays speech into BlackHole: the meeting app, listening to it as its microphone, hears it.
@MainActor
final class VirtualMicOutput {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    /// Plays 16 kHz samples into BlackHole; returns once they've been handed over (and played).
    func play(_ samples: [Float]) async throws {
        guard let device = VirtualMic.device else { throw VirtualMic.Problem.notFound }
        let engine = self.engine ?? AVAudioEngine()
        let player = self.player ?? AVAudioPlayerNode()
        if self.engine == nil {
            guard let unit = engine.outputNode.audioUnit else { throw VirtualMic.Problem.notFound }
            var id = device.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw VirtualMic.Problem.install("Murmur couldn't play into BlackHole (\(status))") }
            engine.attach(player)
            let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            self.engine = engine
            self.player = player
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData?[0].update(from: source.baseAddress!, count: samples.count)
        }
        if !player.isPlaying { player.play() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in continuation.resume() }
        }
    }

    func stop() {
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
    }
}
