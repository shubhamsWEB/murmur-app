import XCTest
@testable import AgentKit

final class OneVoiceTests: XCTestCase {
    func testCommandsThatMakeTheMacTalk() {
        for command in ["say hello", "say \"Kal subah das baje\"", "/usr/bin/say -v Lekha 'नमस्ते'", "say it's done", "say -v Samantha hi",
                        "date | say", "echo hi && say done", "sleep 2; say hi &", "nohup say hi", "(say hi)", "say", "say -r 200 \"quick\"",
                        "osascript -e 'say \"hello\"'", "osascript -e 'tell application \"Finder\" to say \"hi\"'",
                        "osascript <<EOF\nsay \"hello\"\nEOF", "bash -c 'say hi'", "zsh -lc \"say hi\"", "for i in 1 2; do say $i; done",
                        "say -o /tmp/a.aiff \"hi\" && afplay /tmp/a.aiff",
                        "python3 -c 'from AppKit import NSSpeechSynthesizer; NSSpeechSynthesizer.new().startSpeakingString_(\"x\")'"] {
            XCTAssertTrue(OneVoice.talks(command: command), command)
        }
    }

    func testCommandsThatDont() {
        for command in ["echo say hello", "git commit -m \"say hi\"", "grep say notes.txt", "man say", "which say", "cat say.txt", "./say.sh",
                        "say -o ~/Desktop/speech.aiff \"for my video\"", "say --output-file=a.aiff hi", "say -v '?'", "say -v ?", "ls essay",
                        "osascript -e 'tell application \"Notes\" to make new note with properties {body:\"say hi\"}'", "afplay song.mp3",
                        "open -a Music", "echo 'a; say b'"] {
            XCTAssertFalse(OneVoice.talks(command: command), command)
        }
    }

    func testScripts() {
        for script in ["say \"Hello\"", "tell application \"Finder\"\n  say \"done\" using \"Samantha\"\nend tell", "if x then say \"yes\"",
                       "do shell script \"say hi\"", "set a to 1\nsay a", "app.say(\"hi\")"] {
            XCTAssertTrue(OneVoice.talks(script: script), script)
        }
        for script in ["tell application \"Messages\" to send \"say hi\" to buddy \"A\"", "-- say \"x\"\nbeep", "(* say \"x\" *) return 1",
                       "say \"hi\" saving to file \"a.aiff\"", "set essay to \"x\"", "do shell script \"echo say\""] {
            XCTAssertFalse(OneVoice.talks(script: script), script)
        }
    }

    func testVoiceOver() {
        for text in ["VoiceOver", "VoiceOver Utility", "open -a VoiceOver", "defaults write com.apple.universalaccess voiceOverOnOffKey -bool true"] {
            XCTAssertTrue(OneVoice.startsVoiceOver(text), text)
        }
        XCTAssertFalse(OneVoice.startsVoiceOver("killall VoiceOver"))
        XCTAssertFalse(OneVoice.startsVoiceOver("Voice Memos"))
        XCTAssertTrue(OneVoice.isVoiceOverKey("cmd+f5"))
        XCTAssertFalse(OneVoice.isVoiceOverKey("cmd+shift+5"))
        XCTAssertFalse(OneVoice.isVoiceOverKey("f5"))
        XCTAssertFalse(OneVoice.isVoiceOverKey("cmd+shift+f5"))
    }

    func testTheMacsOwnVoiceWhenAskedFor() {
        for said in ["read it in the Mac's voice", "Mac ki awaaz mein bolo", "use the say command", "in Siri's voice", "in the Mac's default voice"] {
            XCTAssertTrue(OneVoice.asksForMacsVoice(said), said)
        }
        for said in ["bolke batao", "read this out loud in Hindi", "say hello to my Mac", "voice over karke batao"] {
            XCTAssertFalse(OneVoice.asksForMacsVoice(said), said)
        }
    }
}
