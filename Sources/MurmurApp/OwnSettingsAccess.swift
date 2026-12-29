import AgentKit
import Foundation
import VoiceKit

/// The settings that can be changed by asking ("turn on grammar fixing"), read and set the way Settings' own switches
/// do it. `OwnSettings` has their names and what each asks first; every one of its ids has its line here.
enum OwnSettingsAccess {
    /// A setting's switch: what it is now (nil: not on this Mac), and turning it on or off (nil: done, else why not).
    private struct Switch {
        let read: @MainActor () -> Bool?
        let set: @MainActor (Bool) async -> String?

        init(_ read: @escaping @MainActor () -> Bool?, _ set: @escaping @MainActor (Bool) -> Void) {
            self.read = read
            self.set = { set($0); return nil }
        }
        init(_ read: @escaping @MainActor () -> Bool?, orWhyNot set: @escaping @MainActor (Bool) async -> String?) {
            self.read = read
            self.set = set
        }
    }

    static func host(_ app: AppController) -> OwnSettings.Host {
        OwnSettings.Host(
            read: { [weak app] id in
                guard let app else { return nil }
                if id == "pace" { return SpokenAnswers.pace < 0.95 ? "0.85" : SpokenAnswers.pace > 1.05 ? "1.2" : "1.0" }
                // On in Live only, and asked about outside it: neither, so either answer changes something.
                if id == "speak" { return app.dictation.speaksAnswersHere.map { $0 ? "on" : "off" } ?? "in Live only" }
                return find(id, app)?.read().map { $0 ? "on" : "off" }
            },
            write: { [weak app] id, value in
                guard let app else { return "Murmur is closing." }
                let problem: String?
                if id == "pace" {
                    SpokenAnswers.pace = Double(value) ?? 1
                    problem = nil
                } else if let one = find(id, app) {
                    problem = await one.set(value == "on")
                } else {
                    return "That's changed in Murmur's Settings."
                }
                // Settings, when it's open, shows it as it is now.
                app.dictation.objectWillChange.send()
                app.home.state.revision += 1
                await app.settingsWindow.state.refresh()
                return problem
            },
            sayOnce: { [weak app] more in app?.dictation.sayAnswerOnce(more) ?? false })
    }

    private static func find(_ id: String, _ app: AppController) -> Switch? {
        let d = app.dictation, memory = ScreenMemory.shared
        switch id {
        case "speak": return Switch({ d.speaksAnswersHere }, { d.setSpeaksAnswers($0) })
        case "live": return Switch({ d.commandEngine == .live }, { d.commandEngine = $0 ? .live : .newBrain })
        case "selective": return Switch({ d.liveListensSelectively }, { d.liveListensSelectively = $0 })
        case "voices": return Switch({ d.liveKnowsVoices }, { d.liveKnowsVoices = $0 })
        case "echo": return Switch({ d.liveCancelsEcho }, { d.liveCancelsEcho = $0 })
        case "liveAsks": return Switch({ d.liveAsksBeforeRisky }, { d.liveAsksBeforeRisky = $0 })
        case "macMic": return Switch({ d.preferBuiltInMic }, { d.preferBuiltInMic = $0 })
        case "button": return Switch({ d.showLogo }, { d.showLogo = $0 })
        case "offerMeetings": return Switch({ d.offersMeetingNotes }, { d.offersMeetingNotes = $0 })
        case "hidden": return Switch({ d.hidesFromScreenSharing }, { d.hidesFromScreenSharing = $0 })
        case "fit": return Switch({ d.fitText }, { d.fitText = $0 })
        case "cleanup": return Switch({ d.aiCleanup }, { d.aiCleanup = $0 })
        case "grammar": return Switch({ d.grammarFix }, { d.grammarFix = $0 })
        case "clear": return Switch({ d.clearVoice }, { d.clearVoice = $0 })
        case "quiet": return Switch({ d.whisperMode }, { d.whisperMode = $0 })
        case "level": return Switch({ d.adjustsMicLevel }, { d.adjustsMicLevel = $0 })
        case "firstWord": return Switch({ d.micStaysReady }, { d.micStaysReady = $0 })
        case "screenWords": return Switch({ d.listensForScreenWords }, { d.listensForScreenWords = $0 })
        case "tapToWrite": return Switch({ d.writeOnTap }, { d.writeOnTap = $0 })
        case "detect": return Switch({ d.detectCommands }, { d.detectCommands = $0 })
        case "riskyOnly":
            return Switch({ !ConfirmPolicy.asksAboutEverything },
                          { UserDefaults.standard.set($0 ? "payments_deletions" : "all", forKey: "agentConfirmPolicy") })
        case "pause": return Switch({ app.model.status.paused }, { app.engine.setPaused($0) })
        case "battery": return Switch({ app.model.settings.indexOnBattery }, { app.setIndexOnBattery($0) })
        case "hours":
            return Switch({ app.model.settings.indexHoursOn }, { app.setIndexHours(on: $0, hours: app.model.settings.indexHours) })
        case "login": return Switch({ app.launchesAtLogin }, orWhyNot: { app.setLaunchAtLogin($0) })
        case "updates": return Updates.hasFeed ? Switch({ app.updates.automaticallyChecks }, { app.updates.automaticallyChecks = $0 }) : nil
        case "history": return Switch({ DictationHistory.shared.isEnabled }, { DictationHistory.shared.isEnabled = $0 })
        case "recordings": return Switch({ d.keepRecordings }, { d.keepRecordings = $0 })
        case "commands": return Switch({ CommandMemory.remembersCommands }, { CommandMemory.remembersCommands = $0 })
        case "mistakes": return Switch({ SelfImprovement.isOn }, { SelfImprovement.isOn = $0 })
        case "screenMemory":
            return Switch({ memory.settings.enabled }, orWhyNot: { on in
                memory.set(enabled: on)
                return on ? memory.problem : nil
            })
        case "pictures", "sent", "brief":
            // They belong to screen memory: without it there's nothing to turn on.
            func part(_ read: @escaping @MainActor () -> Bool, _ set: @escaping @MainActor (inout ScreenMemorySettings, Bool) -> Void) -> Switch {
                Switch({ memory.settings.enabled && read() }, orWhyNot: { on in
                    guard memory.settings.enabled || !on else { return "That's part of “Remember what I work on”, which is off. Turn that on first." }
                    memory.update { set(&$0, on) }
                    return nil
                })
            }
            if id == "pictures" { return part({ memory.settings.rules.pictures }, { $0.rules.pictures = $1 }) }
            if id == "sent" { return part({ memory.settings.rules.authored }, { $0.rules.authored = $1 }) }
            return part({ !memory.settings.brief.isEmpty }, { $0.brief = $1 ? "09:00" : ""; $0.wrap = $1 ? "18:30" : "" })
        case "aiApps":
            return Switch({ MCPRegistration.enabled }, { on in
                MCPRegistration.enabled = on
                DispatchQueue.global(qos: .utility).async { MCPRegistration.sync(enabled: on) }
            })
        case "look": return Switch({ CommandAgent.looksWithEachCommand }, { CommandAgent.looksWithEachCommand = $0 })
        case "codingStarts": return Switch({ AssistantCLI.autoApprove }, { AssistantCLI.autoApprove = $0 })
        case "meetingSound": return Switch({ MeetingMode.keepAudio }, { MeetingMode.keepAudio = $0 })
        case "cloudCommands":
            return Switch({ RouterChoice.current == .cloud }, orWhyNot: { on in
                guard on else { MurmurCloudChoice.stopForCommands(); return nil }
                guard MurmurCloud.isSignedIn else { return "Sign in to Murmur Cloud first, in Commands & AI." }
                MurmurCloudChoice.useForCommands()
                return nil
            })
        case "cloudDictation":
            return Switch({ d.usesMurmurCloud }, orWhyNot: { on in
                guard on else { d.stopMurmurCloudForDictation(); return nil }
                guard MurmurCloud.isSignedIn else { return "Sign in to Murmur Cloud first, in Commands & AI." }
                d.useMurmurCloudForDictation()
                return nil
            })
        default: return nil
        }
    }
}
