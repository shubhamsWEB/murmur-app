import Foundation

/// A request about what's on the screen right now, said without "this" or "that": "what is in my screen?", "what
/// am I working on?", "explain the code I'm writing", "which apps are open?", "screen pe kya hai". On 9 Dec "what is
/// in my screen" went to memory and was answered from what Murmur had seen earlier, and a task about the work in front
/// of the user ran without a look at it.
///
/// Such a request skips memory's quick answer (MemoryRoute) and goes to the agent, which looks at the screen first.
/// Memory still comes with it: the agent gets the task's memory brief, the daily digest and what Murmur knows about the
/// people and things named, as for any request. So "what am I working on?" is answered from the screen, with memory
/// adding the project around it.
///
/// Only strong signals, because a question wrongly taken from memory costs more than a missed one (a missed one goes
/// where it always went):
/// - the screen's contents: "on/in my screen", "on screen", "screen pe";
/// - what's open: "which apps are open", "open on my Mac", "in front of me";
/// - "current" plus a thing on the screen: "the current tab", "current file";
/// - the user's work right now, as the whole question ("what am I working on?", "what am I reading right now?") or
///   as a thing on the screen ("the code I'm writing", "the email I have open").
/// Not: plans or the past ("what am I doing on Friday?", "what was I reading yesterday?"), work with people or
/// projects ("which project am I working on with Priya?"), the screen as a device ("lock my screen", "screen time").
enum ScreenTalk {
    /// Things that are on a screen, for "the ___ I'm writing" and "the current ___".
    private static let things = "code|file|doc|docs|document|page|webpage|website|site|email|mail|message|chat|tab|video|"
        + "article|sheet|spreadsheet|slide|slides|deck|presentation|pdf|error|function|form|window|app|text|paragraph|"
        + "essay|post|thread|screen|terminal|query|diff|pr|pull request|draft|note|notes"

    /// Things on a screen that "current" points at (not email or notes: "my current email" is an address).
    private static let currentThings = "app|window|tab|page|webpage|website|site|file|doc|document|code|chat|video|"
        + "screen|sheet|spreadsheet|slide|slides|deck|presentation|pdf|error|terminal|draft"

    private static let patterns = [
        // The screen's contents.
        #"\b(on|in) (my|the|this) (screen|display|monitor)\b"#,
        // "What's on screen" (not "turn on screen sharing").
        #"\b(what|anything|everything|read|explain|summari[sz]e|describe)\b.*\bon screen\b(?! (sharing|share|time|saver|recording))"#,
        #"\bscreen (pe|par|me|mein)\b"#,
        // What's open now.
        #"\b(apps?|applications?|windows?|tabs?) (are |is )?(currently |now |still )?(open|opened|running)\b"#,
        #"\bopen (on|in) (my|the|this) (mac|macbook|screen|computer|laptop|desktop|browser)\b"#,
        #"\bin front of me\b"#,
        // "The current tab", "my current file" (not "my current email ID" or "current address").
        #"\bcurrent(ly open| open| active)? ("# + currentThings + #")\b(?! (id|address|number|password))"#,
        // The work in front of the user: "the code I'm writing", "the email I have open", "this doc I'm reading".
        #"\b(the|this|my) ("# + things + #") (that )?(i'?m|i am|i have|i've got|i got)( currently| now)? (working on|writing|reading|looking at|watching|editing|typing|viewing|on|in|open|opened)\b"#,
        // The whole question is what the user is doing now: "what am I working on?", "what am I reading right now?".
        #"^(what|which( app| window| file| tab| page| project)?)( exactly)? (am i|i'?m|i am)( currently| now| right now)? (working on|doing|reading|looking at|watching|writing|coding|editing|viewing|seeing)( right now| now| currently| here| at the moment)?$"#,
    ]

    /// `utterance` as it was said; what's matched is its words in lower case, without punctuation or the filler
    /// speech starts with ("okay so…", "hey Murmur").
    static func isAboutScreen(_ utterance: String) -> Bool {
        let text = MemoryRoute.spoken(utterance).joined(separator: " ")
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
