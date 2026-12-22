// Live on Sarvam: the realtime speech-to-text protocol as Sarvam sends it (events recorded from the service on
// 2026-12-17), 24 kHz to 16 kHz, and what the brain is asked.

import Foundation
import XCTest
@testable import MurmurScreenAgent

final class SarvamLiveTests: XCTestCase {
    func testTheURLAsksForSaarasV4FastCodemix() {
        let url = SarvamRealtime.url().absoluteString
        XCTAssertTrue(url.hasPrefix("wss://api.sarvam.ai/speech-to-text-realtime/ws?"))
        for part in ["language_code=hi-IN", "model=saaras:v4", "stream_type=fast", "mode=codemix", "encoding=linear16",
                     "sample_rate=16000", "silence_duration_ms=600"] {
            XCTAssertTrue(url.contains(part), part)
        }
    }

    func testHindiComesBackInEnglishLetters() {
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"transcript.partial","utterance_idx":0,"text":"व्हाट्सएप खोलो और आंचल को"}"#),
                       .partial(0, "WhatsApp kholo aur aanchal ko"))
        XCTAssertEqual(Hinglish.latin("आचल को हाँ में रिप्लाई करो"), "aachal ko haan mein reply karo")
        XCTAssertEqual(Hinglish.latin("नहीं, मैं कल बात करूँगा"), "nahin, main kal baat karoonga")
        XCTAssertEqual(Hinglish.latin("ज़रूरी फ़ाइल डिलीट मत करो"), "zaroori file delete mat karo")
        XCTAssertEqual(Hinglish.latin("वॉल्यूम तीस पर्सेंट करो"), "volume tees percent karo")
        XCTAssertEqual(Hinglish.latin("लिंक्डइन ओपन करो क्रोम पे"), "LinkedIn open karo Chrome pe")
        XCTAssertEqual(Hinglish.latin("Open WhatsApp, set the volume to 30%."), "Open WhatsApp, set the volume to 30%.")
        // A partial and the final say the same words once both are in English letters: it ran once.
        XCTAssertEqual(SarvamRealtime.words(Hinglish.latin("व्हाट्सएप खोलो")), SarvamRealtime.words("WhatsApp खोलो।").map { Hinglish.latin($0) })
    }

    func testEventsAsSarvamSendsThem() {
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"session.begin","request_id":"x","config":{}}"#), .begun)
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"vad.speech_start","utterance_idx":0,"confidence":0.97}"#),
                       .speechStart(0))
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"transcript.partial","utterance_idx":0,"text":"Open WhatsApp app","speech_start_s":0.0,"speech_end_s":1.6}"#),
                       .partial(0, "Open WhatsApp app"))
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"transcript.final","utterance_idx":2,"text":"WhatsApp खोलो और आंचल को हाँ भेज दो।","speech_start_s":0.064,"speech_end_s":2.656}"#),
                       .final(2, "WhatsApp kholo aur aanchal ko haan bhej do."))
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"error","code":"invalid_subscription_key","is_fatal":true,"message":"bad key"}"#),
                       .error(code: "invalid_subscription_key", message: "bad key", fatal: true))
        XCTAssertEqual(SarvamRealtime.parse(#"{"event":"session.end","request_id":"x","total_duration_s":6.1}"#), .ended)
        XCTAssertNil(SarvamRealtime.parse(#"{"event":"pong"}"#))
        XCTAssertNil(SarvamRealtime.parse("not json"))
    }

    func testAudioGoesAsBase64JSON() {
        XCTAssertEqual(SarvamRealtime.audioMessage(Data([1, 2, 3])), #"{"event":"audio_input","audio":"AQID"}"#)
    }

    func testResampling24To16KeepsTwoOfEveryThree() {
        // 40 ms at 24 kHz (960 samples) is 40 ms at 16 kHz (640).
        let pcm = Data(count: 960 * 2)
        XCTAssertEqual(SarvamRealtime.resample24to16(pcm).count, 640 * 2)
        let samples: [Int16] = [100, 200, 400, -300, -100, 0]
        var data = Data()
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        let out = SarvamRealtime.resample24to16(data)
        let back = stride(from: 0, to: out.count, by: 2).map { Int16(out[$0]) | Int16(out[$0 + 1]) << 8 }
        XCTAssertEqual(back, [100, 300, -300, -50])
    }

    func testTheBrainGetsTheFinalTranscriptOnly() {
        // The final alone: a partial in Hindi mode is English spelled in Devanagari, which misled name matching.
        XCTAssertEqual(SarvamRealtime.request(final: "How many comments are there on my recent post?",
                                              partial: "haau meni kaments aar deyar on maai reesent post"),
                       "How many comments are there on my recent post?")
        XCTAssertEqual(SarvamRealtime.request(final: "Open Chrome.", partial: nil), "Open Chrome.")
    }

    func testSayingStopStops() {
        for said in ["Wait wait.", "ruk ja bhaai.", "rok.", "ruk ja.", "bas karo", "Stop it!", "cancel"] {
            XCTAssertTrue(SarvamRealtime.isStop(said), said)
        }
        for said in ["How many comments are there on my recent post?", "WhatsApp kholo aur aanchal ko haan bhej do.",
                     "open Chrome", "theek hai to tu abhi kya kar raha hai?",
                     "Stop opening it in Chrome and open it in Safari.", "Wait until the page loads and then click login.",
                     // 18 Dec: requests that start with a stop word (the video never paused).
                     "And pause the YouTube.", "Pause the YouTube and continue.", "Pause the YouTube.", "stop the music"] {
            XCTAssertFalse(SarvamRealtime.isStop(said), said)
        }
        XCTAssertTrue(SarvamRealtime.isStop("Hold on a second."))
        XCTAssertTrue(SarvamRealtime.isStop("Bas karo yaar, ruk jao."))
        // 18 Dec: a longer "stop" waited behind the task it was meant to stop.
        XCTAssertTrue(SarvamRealtime.isStop("Stop whatever you are doing, stop all the task."))
        XCTAssertTrue(SarvamRealtime.isStop("Cancel everything you are doing right now please"))
    }

    func testAnInterruptedTaskCarriesOnAfterTheNewOne() {
        // 18 Dec: "pause the YouTube" while the LinkedIn stats were being read; the stats are read after the pause.
        let first = SarvamRealtime.resume("Give me my stats of my recent post from LinkedIn.")
        XCTAssertTrue(first.contains("\"Give me my stats of my recent post from LinkedIn.\""))
        XCTAssertTrue(first.contains("Look at the screen first"))
        // Put aside twice: still the task as first said, not wrapped twice.
        XCTAssertEqual(SarvamRealtime.resume(first), first)
        XCTAssertEqual(SarvamRealtime.original(first), "Give me my stats of my recent post from LinkedIn.")
        XCTAssertEqual(SarvamRealtime.original("Open YouTube"), "Open YouTube")
        // A new request while one runs waits for nothing: it's not a correction, so it goes first, then the resume.
        XCTAssertEqual(SarvamRealtime.follow("And pause the YouTube.", sinceLast: 8,
                                             last: "Give me my stats of my recent post from LinkedIn."), .queue)
    }

    func testACorrectionMidSentenceReplacesTheRunningTask() {
        // 18 Dec: both waited behind the task that kept opening the portfolio in Chrome.
        XCTAssertEqual(SarvamRealtime.follow("Open the portfolio link in Safari, not in the Chrome.", sinceLast: 56,
                                             last: "Now open my portfolio in the. Safari."), .replace)
        XCTAssertEqual(SarvamRealtime.follow("You are again and again opening the portfolio in the Chrome.", sinceLast: 70,
                                             last: "Open the portfolio link in Safari, not in the Chrome."), .replace)
        XCTAssertEqual(SarvamRealtime.follow("Stop opening it in Chrome and open it in Safari.", sinceLast: 20,
                                             last: "open my portfolio in Safari"), .replace)
        // A new request of its own still waits its turn.
        XCTAssertEqual(SarvamRealtime.follow("Open notes in the second window", sinceLast: 20, last: "open my portfolio"), .queue)
    }
}

final class SarvamFollowTests: XCTestCase {
    func testSentencesSplitAtAPauseMakeOneRequest() {
        // 17 Dec, 16:16: "And in the second video window open." … "Instagram." (2.6 s later)
        XCTAssertEqual(SarvamRealtime.follow("Instagram.", sinceLast: 2.6, last: "And in the second video window open."), .join)
        XCTAssertEqual(SarvamRealtime.follow("Instagram.", sinceLast: 9, last: "And in the second video window open."), .join)
        XCTAssertEqual(SarvamRealtime.follow("And in the second video window open.", sinceLast: 9.9, last: "Now in the first windows open YouTube."), .queue)
        XCTAssertEqual(SarvamRealtime.follow("No, sorry, in the final window that is the fourth window open, grow.com.", sinceLast: 14), .replace)
        XCTAssertEqual(SarvamRealtime.follow("ruk ja", sinceLast: 3), .stop)
        XCTAssertEqual(SarvamRealtime.follow("open YouTube", sinceLast: nil), .queue)
    }

    func testFillersAreNotRequests() {
        // 17 Dec, 16:40: "Hello." and "haan." restarted "Open my portfolio in the full screen."
        XCTAssertEqual(SarvamRealtime.follow("Hello.", sinceLast: 13, last: "Open my portfolio in the full screen."), .ignore)
        XCTAssertEqual(SarvamRealtime.follow("haan.", sinceLast: 2.7, last: "Open my portfolio in the full screen."), .ignore)
        XCTAssertEqual(SarvamRealtime.follow("ok", sinceLast: nil), .ignore)
        XCTAssertEqual(SarvamRealtime.follow("hindi.", sinceLast: 6, last: "In the fourth window open Grow."), .queue)
        // 17 Dec: a request of its own said soon after waits its turn; joining it ran the one before again.
        XCTAssertEqual(SarvamRealtime.follow("search for cats", sinceLast: 2, last: "open chrome"), .queue)
        XCTAssertEqual(SarvamRealtime.follow("YouTube kholo", sinceLast: 2, last: "chrome kholo"), .queue)
        XCTAssertEqual(SarvamRealtime.follow("what is the price of Nifty", sinceLast: 3, last: "open groww"), .queue)
        XCTAssertEqual(SarvamRealtime.follow("on YouTube", sinceLast: 2, last: "play lofi music"), .join)
        XCTAssertEqual(SarvamRealtime.follow("the second one", sinceLast: 1.5, last: "open the video"), .join)
    }
}

final class SarvamCloudTests: XCTestCase {
    func testLiveThroughMurmurCloudAsksForTheSameSession() {
        let url = SarvamRealtime.cloudURL(base: URL(string: "https://cloud.usemurmur.live")!)
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "cloud.usemurmur.live")
        XCTAssertEqual(url.path, "/sarvam/live")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "model" }?.value, "saaras:v4")
        XCTAssertEqual(items.first { $0.name == "silence_duration_ms" }?.value, "800")
        XCTAssertEqual(items.first { $0.name == "mode" }?.value, "codemix")
    }

    /// 22 Dec: "I see." and a song in the room each stopped the task and started another.
    func testWhatIsSaidWhileATaskRuns() {
        for said in ["I see.", "Okay, got it.", "Thank you!", "Nice."] {
            XCTAssertEqual(SarvamRealtime.follow(said, sinceLast: 10, last: "Open the latest PR"), .ignore, said)
        }
        for said in ["I see skies of blue.", "Cloud, wait for the sun."] { XCTAssertFalse(SarvamRealtime.asksForSomething(said), said) }
        for said in ["Can you open the far day webp?", "Show me the exact changes", "what is the price of Nifty", "mera calendar dikhao"] {
            XCTAssertTrue(SarvamRealtime.asksForSomething(said), said)
        }
        XCTAssertTrue(SarvamRealtime.relates("You are typing everything on the search bar.", to: "Can you open the far day webp?"))
        XCTAssertEqual(SarvamRealtime.follow("Forget about install.sh file, do the other task.", sinceLast: 60), .replace)
        XCTAssertEqual(SarvamRealtime.follow("Never mind.", sinceLast: 5), .stop)
        XCTAssertEqual(SarvamRealtime.follow("Sure.", sinceLast: nil), .queue)
    }
}
