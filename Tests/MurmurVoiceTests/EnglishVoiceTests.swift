import XCTest
@testable import MurmurVoice

/// The voice itself, with the files the app ships (Resources/Voice).
final class EnglishVoiceTests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/Voice")

    private static func unpack(_ file: Data) throws -> Data {
        #if canImport(Darwin)
        return try Gzip.unpack(file)
        #else
        let gzip = Process(), input = Pipe(), output = Pipe()
        gzip.executableURL = URL(fileURLWithPath: "/bin/gzip")
        gzip.arguments = ["-dc"]
        gzip.standardInput = input
        gzip.standardOutput = output
        try gzip.run()
        DispatchQueue.global().async { input.fileHandleForWriting.write(file); try? input.fileHandleForWriting.close() }
        return output.fileHandleForReading.readDataToEndOfFile()
        #endif
    }

    private static let voice = Result { try EnglishVoice(folder: folder, unpack: unpack) }

    func testItSpeaks() throws {
        let voice = try Self.voice.get()
        var sound: [Float] = [], pieces = 0
        try voice.speak("Your report is ready. Twelve people signed up this week, and three of them wrote to you.") { sound += $0; pieces += 1; return true }
        let seconds = Double(sound.count) / Double(EnglishVoice.rate), loudest = sound.map(abs).max() ?? 0
        XCTAssertGreaterThan(seconds, 3)
        XCTAssertLessThan(seconds, 9)
        XCTAssertGreaterThan(pieces, 1, "the first sentence is heard before the second is made")
        XCTAssertGreaterThan(loudest, 0.05)
        XCTAssertLessThanOrEqual(loudest, 1.0)
        XCTAssertFalse(sound.contains { !$0.isFinite })
    }

    func testPaceAndStopping() throws {
        let voice = try Self.voice.get(), text = "This is how long it takes to say one sentence at this pace."
        func length(_ speed: Float) throws -> Int { var n = 0; try voice.speak(text, speed: speed) { n += $0.count; return true }; return n }
        let (slow, quick) = (try length(0.8), try length(1.3))
        XCTAssertGreaterThan(Double(slow), 1.25 * Double(quick))
        var heard = 0
        try voice.speak("One sentence. Then another one. Then a third one. And a fourth.") { _ in heard += 1; return false }
        XCTAssertEqual(heard, 1, "nothing more once it's told to stop")
    }

    func testEverythingHasASound() throws {
        let voice = try Self.voice.get()
        for text in ["Koramangala", "Shubham", "GST", "README.md", "₹1,45,000", "zxqv", "naïve café", "5:45 PM", "AT&T", "Hinglish"] {
            XCTAssertFalse(voice.sounds(text).trimmingCharacters(in: .whitespaces).isEmpty, text)
        }
    }
}
