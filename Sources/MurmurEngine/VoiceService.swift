import Foundation
import MurmurIndex
import MurmurVoice

/// `murmur-engine voice-service [--voice FOLDER]`: Murmur's English voice for the Windows and Linux app (the Mac app has it
/// in itself), on the standard input and output, a JSON line each:
///   → {"op": "say", "id": 1, "say": 7, "text": "…", "pace": 1}   an answer, as it's shown; `say` numbers it
///   ← {"event": "line", "say": 7, "language": "en", "words": "…"}   what's said of it, and in which language
///   ← {"event": "sound", "say": 7, "pcm": "…"}                   English: 24 kHz, 16-bit, one channel, in base64, as it's made
///   ← {"id": 1, "language": "en", "words": "…"}                  all of it was sent. Another language: the app has it said,
///                                                                 and "parts" is the text in pieces a voice service takes
///   ← {"id": 1, "error": "…"}
///   → {"op": "hush"}    stops what's being said     → {"op": "quit"}
/// The voice takes some 40 MB: the service leaves after ten minutes without a word (the app starts it again).
func voiceService(_ args: Arguments) -> Int32 {
    let folder = args.values["--voice"].map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Voice")
    let inbox = VoiceInbox()
    Thread.detachNewThread {
        while let line = readLine() {
            guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            switch request["op"] as? String {
            case "hush", "cancel": inbox.hush()
            case "quit": inbox.close()
            default: inbox.add(request)
            }
        }
        inbox.close()
    }
    emit(["event": "ready"])
    var voice: EnglishVoice?, last = Date()
    while Date().timeIntervalSince(last) < 600 {
        guard let (request, number) = inbox.next(timeout: 1) else {
            if inbox.closed { break }
            continue
        }
        last = Date()
        var reply: [String: Any] = ["id": request["id"] ?? NSNull()]
        let say = request["say"] ?? NSNull()
        do {
            if voice == nil { voice = try EnglishVoice(folder: folder, unpack: unpackGzip) }
            if request["op"] as? String == "say", let line = SpokenText.line(for: request["text"] as? String ?? "") {
                emit(["event": "line", "say": say, "language": line.language, "words": line.text])
                reply["language"] = line.language
                reply["words"] = line.text
                if line.language != "en" { reply["parts"] = SpokenText.parts(line.text) }
                if line.language == "en" {
                    try voice?.speak(line.text, speed: Float((request["pace"] as? NSNumber)?.doubleValue ?? 1)) { samples in
                        guard !inbox.hushed(number) else { return false }
                        var pcm = Data(capacity: samples.count * 2)
                        for sample in samples {
                            let value = UInt16(bitPattern: Int16(max(-1, min(1, sample)) * 32_767))
                            pcm.append(UInt8(value & 0xFF))
                            pcm.append(UInt8(value >> 8))
                        }
                        emit(["event": "sound", "say": say, "pcm": pcm.base64EncodedString()])
                        return true
                    }
                }
            }
        } catch {
            reply["error"] = "\(error)"
        }
        emit(reply)
        last = Date()
    }
    #if os(Linux)
    _exit(0)  // as the agent service: exit() would wait for the reader, which waits in readLine()
    #else
    return 0
    #endif
}

private func unpackGzip(_ file: Data) throws -> Data {
    #if canImport(Darwin)
    return try Gzip.unpack(file)
    #else
    return try Gzip.unpack(file, inflate: Inflate.raw)
    #endif
}

/// The answers waiting to be said. A new one, or a hush, ends those before it.
private final class VoiceInbox: @unchecked Sendable {
    private let condition = NSCondition()
    private var waiting: [([String: Any], Int)] = [], count = 0, quietUpTo = 0, ended = false

    var closed: Bool { condition.withLock { ended } }
    func hushed(_ number: Int) -> Bool { condition.withLock { ended || number <= quietUpTo } }

    func add(_ request: [String: Any]) {
        condition.withLock {
            quietUpTo = count
            count += 1
            waiting.append((request, count))
            condition.signal()
        }
    }

    func hush() { condition.withLock { quietUpTo = count } }
    func close() { condition.withLock { ended = true; condition.signal() } }

    func next(timeout: TimeInterval) -> ([String: Any], Int)? {
        condition.withLock {
            if waiting.isEmpty, !ended { condition.wait(until: Date().addingTimeInterval(timeout)) }
            return waiting.isEmpty || ended ? nil : waiting.removeFirst()
        }
    }
}
