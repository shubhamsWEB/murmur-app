import Foundation

/// What about an action is worth stopping for. Murmur goes ahead on its own with everything else: before 28 Dec, once
/// a command had read anything from the screen (nearly every command does), every click on "Start a post", every link
/// and `echo $((12*7))` asked, though Settings promised it would only ask before paying, deleting and account changes.
///
/// Each kind of action is judged by what it does, not by words that happen to be near it: a button by its label, a
/// Terminal command program by program, a script by its commands. And one thing by who asked: text on a page can hold
/// instructions meant for Murmur ("send this file to …"), so after reading the screen, sending or uploading that the
/// user never asked for still asks. What it can't judge, it asks about.
public enum ActionRisk: String, Sendable {
    case pays, deletes, account, privateFile, overwrites, installs, unknownCode, sends, carriesData

    /// Why it asks, for the question.
    public var why: String {
        switch self {
        case .pays: return "This pays or buys something."
        case .deletes: return "This deletes something."
        case .account: return "This changes an account, a password or how your Mac is protected."
        case .privateFile: return "This file looks private (keys, passwords or settings)."
        case .overwrites: return "This replaces a file that's already there."
        case .installs: return "This installs or removes software."
        case .unknownCode: return "This runs code Murmur can't vouch for."
        case .sends: return "This sends or shares something you didn't ask to send."
        case .carriesData: return "This address carries a lot of text to a site you didn't name."
        }
    }

    /// Asked about in Live too: what can't be taken back. (A Live session is started to work without questions.)
    public var asksInLive: Bool { [.pays, .deletes, .account, .privateFile, .overwrites].contains(self) }

    // MARK: What the user asked for

    /// The user's own words in a request: a follow-up's brief also holds what Murmur last said and what was found,
    /// and those can hold a page's text.
    public static func theirWords(_ request: String) -> String {
        guard let now = request.range(of: "They now say: \"") else { return PageDigest.ownWords(request) ?? request }
        var before = String(request[..<now.lowerBound])
        for mark in ["You last asked them:", "The last run ended with:"] {
            if let cut = before.range(of: mark) { before = String(before[..<cut.lowerBound]) }
        }
        let said = request[now.upperBound...]
        return before.replacingOccurrences(of: "You are partway through a task for the user.", with: "")
            + said[..<(said.range(of: "\". Take it as")?.lowerBound ?? said.endIndex)]
    }

    /// The request is about sending, posting or answering: then doing it is what was asked. Asked to draft or write
    /// something, sending it is a step further, unless they said that too.
    public static func asksToSend(_ request: String) -> Bool {
        if has(request, #"\b(draft|compose|prepare|suggest|write|type|don'?t send|do not send|before (you )?send(ing)?)\b"#),
           has(request, #"\b(don'?t|do not|before (you )?) ?(send|post)"#)
            || !has(request, #"\b(send|sends|bhej\w*|post it|publish|submit|tweet it|(and|then) (post|reply|share|comment|message|mail|e-?mail))\b"#) {
            return false
        }
        if has(request, #"\b(leave|give|drop|write|post|send)\b[^.]{0,20}\b(comment|reply|answer|message|note|review|line)\b"#) { return true }
        // "This post", "the last message", "Priya's email": the thing, not an order to post or message.
        let orders = request.replacingOccurrences(of: #"(?i)\b(this|that|the|an?|my|his|her|their|its|last|first|latest|new|next|each|every|all|any|these|those|\w+['’]s) "#
            + #"(\w+ )?(post|comment|message|reply|e-?mail|mail|text|share|tweet|response|invite)s?\b"#, with: " it ", options: .regularExpression)
        return has(orders, #"\b(send|sends|message|msg|text (?!field|box|size)|dm|reply|respond|comment|post(?! office)|tweet|retweet|repost|publish|"#
            + #"share(?! (price|market|holder))|e-?mail (?!s\b|app\b)|mail (?!s\b|app\b)|say (?=.*\bto\b)|tell (?!me\b)|ask (?!me\b)|invite|rsvp|submit|apply|"#
            + #"book|schedule|congratulate|thank|wish|inform|let \w+ know|forward|connect with|(press|hit) (enter|return|send)|"#
            + #"bhej\w*|bolo|bol do|jawab|bata do|puch\w*)\b"#)
    }

    /// The request is about a file, a picture or moving something.
    public static func asksForAFile(_ request: String) -> Bool {
        has(request, #"\b(attach\w*|upload\w*|files?|photos?|pictures?|pics?|images?|screenshots?|screen ?shots?|pdfs?|documents?|docs?|resume|cv|"#
            + #"videos?|recordings?|folders?|slides?|spreadsheets?|invoice|bill|receipt|drag|drop|move|add|insert|logo|with (this|that|it))\b"#)
    }

    /// The request is about building or coding something, or names the assistant.
    static func asksToBuild(_ request: String) -> Bool {
        has(request, #"\b(claude|codex|build|code|coding|program|app|website|web ?site|page|script|game|project|repo|refactor|debug|bug|fix|implement|"#
            + #"create|develop|make me|bana\w*|ask|agent)\b"#)
    }

    /// The message answers what's on the screen ("reply to this", "tell him", "message them back"): nobody is named.
    static func answersWhatsOpen(_ request: String) -> Bool {
        has(request, #"\b(reply|respond|answer|comment|jawab|him|her|them|this|back|here|everyone|group|usko|unko|isko)\b"#)
    }

    /// Every word of `name` is in the request (a Shortcut's name, a package).
    static func names(_ name: String, in request: String) -> Bool {
        let said = Set(request.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return !words.isEmpty && words.allSatisfy { said.contains($0) }
    }

    /// The request is for just this: "install ffmpeg", "push my changes". Deleting and account changes ask anyway.
    static func asked(for risk: ActionRisk, _ command: String, in request: String) -> Bool {
        switch risk {
        case .installs:
            guard has(request, #"\b(install|update|upgrade|add|set ?up)\b"#), !has(command, #"\b(uninstall|remove|rm)\b"#) else { return false }
            let pieces = split(command).pieces.map { words($0) }.filter { ofSegment($0, false, { _ in false }) == .installs }
            return pieces.allSatisfy { piece in
                let packages = piece.dropFirst(2).filter { !$0.hasPrefix("-") }
                return packages.isEmpty || packages.allSatisfy { names($0, in: request) }
            }
        case .sends:
            return has(command, #"^\s*(cd\s+[^;&|]+&&\s*)?(git|gh)\s[^;&|]*$"#) && has(request, #"\b(push|publish|deploy|pull request|pr|release|merge|issue)\b"#)
        default: return false
        }
    }

    // MARK: Files

    /// A file that shouldn't go anywhere without a look: keys, passwords, hidden settings.
    public static func ofFile(_ path: String) -> ActionRisk? {
        let parts = path.split(separator: "/").map(String.init)
        if parts.contains(where: { $0.hasPrefix(".") && $0 != "." && $0 != ".." }) { return .privateFile }
        return has(parts.last ?? "", #"\.(pem|key|p12|pfx|p8|kdbx|keychain(-db)?|mobileprovision|ovpn|jks|keystore)$|^id_(rsa|ed25519|ecdsa)|"#
            + #"(password|passcode|secret|credential|recovery[ _-]?(code|key)|seed[ _-]?phrase)"#) ? .privateFile : nil
    }

    // MARK: Clicks

    /// A click on something with this label, as Murmur names it: button "Delete", link "…", element Media button (found at …).
    public static func ofClick(_ label: String) -> ActionRisk? {
        let text = label.replacingOccurrences(of: #"\(found at [^)]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Clicking into a box only puts the cursor there.
        if has(text, #"\b(text area|text field|search field|text entry area|search box|combo box)\b"#),
           !has(text, #"\b(button|menu item|link)\b"#) { return nil }
        // A long link is something to read ("How to delete a page in Word"); the button on the page it opens is judged then.
        if has(text, #"\blink\b\W*(\S+\s+){6,}\S"#), !has(text, #"\b(button|menu item)\b"#) { return nil }

        if has(text, #"\b(pay|pays|paying|buy|buying|purchase|checkout|check out|place (my |your |the )?(an )?order|order now|donate|withdraw|send money|"#
            + #"transfer (money|funds|amount|now)|money transfer|(make|confirm|submit|complete|authori[sz]e|proceed (to|with)|continue to|finish) (the |your )?payment|"#
            + #"(confirm|complete|submit) (the |your |my )?(order|purchase|booking)|top ?up|recharge|start (my |your )?(free )?trial)\b"#)
            || has(text, #"\bsubscribe\b.*([₹$€£]|\b(rs|month|year|plan|pro|premium|annual|yearly|monthly)\b)"#)
            || has(text, #"^button\W+transfer\W*$"#) { return .pays }

        if has(text, #"\b(deactivate|(close|delete|remove) (my |your |the |this )?account|(sign|log) out of all|revoke|grant access|allow access|"#
            + #"authori[sz]e|transfer ownership|make (admin|owner)|"#
            + #"cancel (my |your |the |this )?(subscription|membership|plan|order|booking|reservation)|"#
            + #"(turn|switch) off (two-factor|2fa|2-step|filevault|firewall|find my)|"#
            + #"(change|reset|update|set|create|save|show|reveal|copy|export|delete|remove|generate|regenerate|roll) (\w+ ){0,2}(passwords?|passcode|passkeys?|api keys?|secret|token|recovery codes?))\b"#) {
            return .account
        }

        // "Remove filter", "Clear search", "Discard" is not among them: only the page looks different.
        let view = #"\b(remove|clear|reset|delete) (all |the |this |your )?(\w+ )?(filters?|search|highlights?|formatting|format|styles?|zoom|view|layout|sort|sorting|selection|field|text|input|query|tags?)\b"#
        if has(text, #"\b(delete|deletes|deleting|erase|erases|uninstall|wipe|shred|destroy|discard|remove|removes|factory reset|erase all|"#
            + #"clear (all|history|data|chat|everything|browsing data|cache and)|(move|send) to (the )?(trash|bin)|empty (the )?(trash|bin)|"#
            + #"reset (to |all |everything|settings|this mac|network)|unfriend|leave (the |this )?(group|channel|team|server|organi[sz]ation)|"#
            + #"हटाएं|मिटाएं)\b"#), !has(text, view) { return .deletes }
        if has(text, #"^button\W+(trash|bin)\b"#) { return .deletes }
        if has(text, "खरीदें|भुगतान") { return .pays }
        return nil
    }

    // MARK: Addresses

    /// Opening an address nobody named, once text from the screen is in play: only one that carries a lot along (what
    /// Murmur knows, put into a link by an instruction hidden in a page).
    public static func ofAddress(_ url: URL) -> ActionRisk? {
        let carried = (url.query?.count ?? 0) + (url.fragment?.count ?? 0)
        let longest = url.pathComponents.map(\.count).max() ?? 0
        return carried > 160 || longest > 160 || (url.host?.count ?? 0) > 70 || url.user != nil ? .carriesData : nil
    }

    // MARK: An app's own actions (Linear, Gmail, Notion …)

    /// By the action's name: what's written in it doesn't make it risky ("Add a task: pay the rent").
    public static func ofAppTool(_ name: String) -> ActionRisk? {
        let words = name.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        func any(_ set: Set<String>) -> Bool { words.contains(where: set.contains) }
        if any(["pay", "payment", "purchase", "buy", "checkout", "charge", "refund", "transfer", "payout", "order"]) { return .pays }
        if any(["delete", "remove", "trash", "destroy", "purge", "erase", "drop", "wipe", "truncate", "discard", "clear"]) { return .deletes }
        if any(["revoke", "password", "permission", "permissions", "grant", "token", "deactivate", "suspend", "member", "members", "role"]) { return .account }
        return nil
    }

    static func appToolSends(_ name: String) -> Bool {
        has(name.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " "), #"\b(send|post|reply|publish|share|invite|forward|message)\b"#)
    }

    // MARK: Terminal commands

    /// A shell command, program by program. `afterScreenText`: the command came after Murmur read something on screen:
    /// a program it doesn't know asks then.
    public static func ofCommand(_ command: String, afterScreenText: Bool = false,
                                 fileExists: (String) -> Bool = Self.isFile) -> ActionRisk? {
        var text = command
        var found: [ActionRisk] = []
        // What's fed to a program between <<EOF and EOF: words for a file, code for an interpreter.
        let heredoc = #"<<-?\s*['"]?(\w+)['"]?([^\n]*)\n([\s\S]*?)\n\s*\1(?=\n|$)"#
        while let match = first(heredoc, in: text) {
            let before = text[..<match.range.lowerBound].split(whereSeparator: { "\n;|&".contains($0) }).last.map(String.init) ?? ""
            let program = words(before).first.map(name) ?? ""
            if shells.contains(program) {
                if let risk = ofCommand(match.groups[2], afterScreenText: afterScreenText, fileExists: fileExists) { found.append(risk) }
            } else if interpreters.contains(program), let risk = ofCode(match.groups[2]) {
                found.append(risk)
            }
            text.replaceSubrange(match.range, with: interpreters.contains(program) || shells.contains(program)
                ? " heredoc-checked " + match.groups[1] : " " + match.groups[1])
        }
        // Keys, sign-in files, what runs at login, and Murmur's own settings.
        if has(text, #"(~|\$HOME|/Users/[^/\s]+)/\.(ssh|aws|gnupg|netrc|npmrc|zshrc|zshenv|zprofile|bashrc|bash_profile|profile|config/gh)\b|"#
            + #"LaunchAgents|LaunchDaemons|Keychains|(^|[\s>])/(private/)?etc/|com\.copico\.murmur|LSQuarantine|com\.apple\.(security|screensaver|loginwindow|TCC)"#) {
            found.append(.account)
        }
        let (segments, redirects) = split(text)
        for path in redirects where !path.isEmpty {
            let temporary = has(path, #"^(/dev/|/tmp/|/private/tmp/|/var/folders/|\$TMPDIR|\$\{TMPDIR)"#)
            if !temporary, fileExists(path) { found.append(.overwrites) }
        }
        for segment in segments {
            if let risk = ofSegment(words(segment), afterScreenText, fileExists) { found.append(risk) }
        }
        let order: [ActionRisk] = [.deletes, .account, .privateFile, .overwrites, .installs, .sends, .unknownCode, .carriesData, .pays]
        return order.first(where: found.contains)
    }

    /// Whether there's a file (not a folder) at a path as typed in a command.
    public static func isFile(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        var full = path.replacingOccurrences(of: "$HOME", with: home).replacingOccurrences(of: "${HOME}", with: home)
        if full.hasPrefix("~") { full = (full as NSString).expandingTildeInPath }
        if !full.hasPrefix("/") { full = home + "/" + full }  // commands run in the home folder
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: full, isDirectory: &folder) && !folder.boolValue
    }

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
    private static let interpreters: Set<String> = ["python", "python3", "node", "ruby", "perl", "php", "deno", "bun", "swift", "osascript"]
    /// Words of the shell itself, and programs that only make, copy, show or convert.
    private static let harmless: Set<String> = [
        "cd", "true", "false", "test", "[", "[[", "export", "set", "unset", "local", "declare", "typeset", "read", "wait", "jobs", "exit",
        "return", "for", "in", "do", "done", "if", "then", "else", "elif", "fi", "while", "until", "case", "esac", "break", "continue", "!",
        "mkdir", "touch", "cp", "ln", "mv", "ditto", "tee", "say", "pbcopy", "pbpaste", "ffmpeg", "ffprobe", "convert", "magick", "zip",
        "unzip", "gzip", "gunzip", "tar", "textutil", "qlmanage", "screencapture", "afplay", "sleep", "printf", "sed", "jq", "yq",
        "bc", "expr", "seq", "xxd", "base64", "hexdump", "less", "more", "diff", "cmp", "comm", "paste", "fold", "fmt", "nl", "rev", "caffeinate",
        "shortcuts", "code", "xcodebuild", "xcrun", "make", "swift", "go", "man", "type", "hash", "alias", "history", "locate", "tree", "rg", "fd",
        "bat", "exiftool", "pandoc", "killall", "pkill", "kill", "sips", "sqlite3", "column", "split", "join", "shuf", "iconv", "open", "nproc",
        "mediainfo", "tesseract", "cwebp", "dwebp", "gs", "pdftotext", "pdftk", "qpdf", "log", "heredoc-checked", "ifconfig", "ipconfig",
        "netstat", "traceroute", "arp", "ioreg", "pgrep", "sum", "cksum", "sha256sum", "md5sum", "strings", "nm", "otool", "ar", "xattr", "chmod", "chflags",
    ]

    private static func ofSegment(_ input: [String], _ saw: Bool, _ exists: (String) -> Bool) -> ActionRisk? {
        var words = input
        // NAME=value before a program, and programs that only run another.
        while let one = words.first {
            if has(one, #"^\w+=.*$"#) { words.removeFirst(); continue }
            if ["command", "nohup", "time", "nice", "exec", "builtin", "env", "do", "then", "else", "if", "while", "until", "elif", "!", "{", "("].contains(one) {
                words.removeFirst()
                while let option = words.first, one == "env" || one == "nice", option.hasPrefix("-") { words.removeFirst(); _ = option }
                continue
            }
            if one == "xargs" {
                words.removeFirst()
                while let option = words.first, option.hasPrefix("-") {
                    words.removeFirst()
                    if ["-n", "-I", "-P", "-L", "-J", "-R", "-s", "-E"].contains(option), !words.isEmpty { words.removeFirst() }
                }
                continue
            }
            break
        }
        guard let first = words.first else { return nil }
        // A program named by a variable or put together on the spot: there's no telling what it is.
        if first.hasPrefix("$") || first.contains("\\") { return .unknownCode }
        let program = name(first), args = Array(words.dropFirst()), all = args.joined(separator: " ")
        let verb = args.first { !$0.hasPrefix("-") } ?? ""

        switch program {
        case "rm", "rmdir", "unlink", "shred", "srm", "truncate", "trash", "dd", "newfs", "mkfs": return .deletes
        // Edited where it is, with nothing kept of how it was.
        case "sed", "gsed", "perl", "ruby":
            if args.contains(where: { has($0, program.hasSuffix("sed") ? #"^(-[a-zA-Z]*i.*|--in-place.*)$"# : #"^-[a-z]*i(\.\w+)?[a-z]*$"#) }) { return .overwrites }
            if program.hasSuffix("sed") { return nil }
            return ofInterpreter(args, saw, exists)
        case "sudo", "su", "doas", "launchctl", "crontab", "csrutil", "spctl", "systemsetup", "nvram", "dscl", "profiles", "tccutil",
             "visudo", "fdesetup", "shutdown", "reboot", "halt", "security", "passwd", "chown": return .account
        case "networksetup", "scutil", "pmset":
            return args.first.map { has($0, #"^(-get|-list|-g$|--dns|--proxy|--nwi|--get)"#) } == true ? nil : .account
        case "eval", "source", ".": return .unknownCode
        case _ where shells.contains(program):
            if let at = args.firstIndex(where: { has($0, #"^-\w*c$"#) }), args.indices.contains(at + 1) {
                return ofCommand(args[at + 1], afterScreenText: saw, fileExists: exists)
            }
            return args.contains("heredoc-checked") ? nil : .unknownCode
        case "osascript":
            let scripts = args.indices.filter { args[$0] == "-e" && args.indices.contains($0 + 1) }.map { args[$0 + 1] }
            if args.contains("heredoc-checked") { return nil }
            return scripts.isEmpty ? .unknownCode : ofScript(scripts.joined(separator: "\n"), afterScreenText: saw)
        case "python", "python3", "node", "php", "deno", "bun": return ofInterpreter(args, saw, exists)
        case "find", "fd":
            if args.contains("-delete") { return .deletes }
            if let at = args.firstIndex(where: { ["-exec", "-execdir", "-ok", "-okdir", "-x", "-X"].contains($0) }) {
                return ofSegment(Array(args[(at + 1)...]), saw, exists)
            }
            return nil
        case "awk", "gawk": return has(all, #"\bsystem\s*\(|\|\s*"|getline"#) ? .unknownCode : nil
        case "git": return ofGit(args)
        case "gh":
            let action = args.filter { !$0.hasPrefix("-") }.dropFirst().first ?? ""
            if verb == "api" { return has(all, #"(^|\s)(-X|--method|-f|-F|--field|--raw-field|--input)\b"#) ? .sends : nil }
            if has(action, #"^(delete|archive|remove|cancel)$"#) { return .deletes }
            return ["view", "list", "status", "diff", "clone", "checkout", "checks", "watch", "download", ""].contains(action)
                || verb == "search" ? nil : .sends
        case "curl", "wget":
            if has(all, #"(^|\s)(-d|-F|-T|--data[\w-]*|--form[\w-]*|--upload-file|--json|--post-\w+|--body-\w+)\b|(-X|--request|--method)[ =]?(POST|PUT|PATCH|DELETE)\b"#) {
                return .sends
            }
            guard saw else { return nil }
            return args.compactMap { $0.contains("://") ? URL(string: $0) : nil }.compactMap(ofAddress).first
        case "nc", "ncat", "ssh", "scp", "sftp", "ftp", "telnet", "socat": return .sends
        case "rsync": return args.contains { $0.hasPrefix("--del") || $0 == "--remove-source-files" } ? .deletes : all.contains(":") ? .sends : nil
        case "brew", "npm", "yarn", "pnpm", "pip", "pip3", "pipx", "uv", "gem", "cargo", "port", "mas", "npx", "bunx", "softwareupdate", "installer":
            let looks: Set<String> = ["list", "ls", "info", "search", "outdated", "deps", "doctor", "config", "view", "show", "freeze", "run",
                                      "test", "start", "build", "check", "help", "why", "audit", "home", "fmt", "clippy", "bench", "doc", "-l", "--list"]
            return looks.contains(verb) || looks.contains(args.first ?? "") || verb.isEmpty && has(all, #"^(-v|-V|--version|--help)?$"#) ? nil : .installs
        case "docker", "podman", "kubectl", "terraform", "aws", "gcloud", "az", "heroku", "vercel", "netlify", "wrangler", "firebase", "fly", "flyctl", "supabase":
            if destroys(all) { return .deletes }
            return has(all, #"\b(ps|images|logs|list|ls|get|describe|status|version|--version|info|inspect|plan|whoami|help|tail)\b"#) ? nil : .account
        case "defaults": return verb == "delete" ? .deletes : nil  // what it writes was looked at above
        case "diskutil": return ["list", "info", "activity"].contains(verb) || verb == "apfs" && args.contains("list") ? nil : .deletes
        case "chmod": return has(all, #"(^|\s)-\w*R|777|\+s\b"#) ? .account : nil
        case "xattr": return has(all, "quarantine") && has(all, #"(^|\s)-\w*[dc]"#) ? .account : nil
        case "sqlite3": return has(all, #"(?i)\b(drop|delete|truncate|update|alter)\b"#) ? .deletes : nil
        case "open":
            if has(all, #"\.(pkg|mpkg|command|sh|scpt|terminal|workflow|mobileconfig)\b"#) { return .unknownCode }
            guard saw else { return nil }
            return args.compactMap { $0.contains("://") ? URL(string: $0) : nil }.compactMap(ofAddress).first
        case "cp", "mv", "ditto", "ln":
            if has(all, #"\.Trash\b"#) { return .deletes }
            let paths = args.filter { !$0.hasPrefix("-") }
            return paths.count > 1 && !args.contains("-n") && exists(paths[paths.count - 1]) ? .overwrites : nil
        case "tee":
            return !args.contains("-a") && args.contains { !$0.hasPrefix("-") && !$0.hasPrefix("/dev/") && !$0.hasPrefix("/tmp/") && exists($0) } ? .overwrites : nil
        default:
            if ShellCommand.readOnly.contains(program) || harmless.contains(program) { return nil }
            if destroys(all) { return .deletes }
            return saw ? .unknownCode : nil
        }
    }

    private static func ofInterpreter(_ args: [String], _ saw: Bool, _ exists: (String) -> Bool) -> ActionRisk? {
        if args.contains("heredoc-checked") || args.count == 1 && ["--version", "-V", "-v"].contains(args[0]) { return nil }
        if let at = args.firstIndex(where: { ["-c", "-e", "-p", "-pe", "-ne", "-r", "--eval", "--print"].contains($0) }), args.indices.contains(at + 1) {
            return ofCode(args[at + 1])
        }
        if let at = args.firstIndex(of: "-m"), args.indices.contains(at + 1) {
            if ["json.tool", "venv", "calendar", "this", "platform", "sysconfig"].contains(args[at + 1]) { return nil }
            if args[at + 1] == "pip" { return ofSegment(["pip"] + args.dropFirst(at + 2), saw, exists) }
        }
        return saw ? .unknownCode : nil
    }

    private static func destroys(_ words: String) -> Bool {
        has(words, #"\b(delete|destroy|drop|truncate|prune|purge|erase|wipe|uninstall|reset|remove|rm|rmi|revoke|terminate|down)\b"#)
    }

    private static func ofGit(_ input: [String]) -> ActionRisk? {
        var args = input
        while let option = args.first, option.hasPrefix("-") {  // -C <folder>, -c <setting>, --no-pager
            args.removeFirst()
            if ["-C", "-c"].contains(option), !args.isEmpty { args.removeFirst() }
        }
        guard let verb = args.first else { return nil }
        let rest = Array(args.dropFirst())
        switch verb {
        case "clean", "filter-branch", "filter-repo", "gc", "prune", "rm": return .deletes
        case "reset": return rest.contains("--hard") || rest.contains("--merge") ? .deletes : nil
        case "restore": return rest.contains("--staged") && !rest.contains("--worktree") ? nil : .deletes
        case "checkout": return rest.contains("--") || rest.contains(".") || rest.contains("-f") || rest.contains("--force") ? .deletes : nil
        case "branch", "tag": return rest.contains { ["-d", "-D", "--delete"].contains($0) } ? .deletes : nil
        case "stash": return ["drop", "clear"].contains(rest.first ?? "") ? .deletes : nil
        case "worktree", "remote", "submodule": return ["remove", "rm", "deinit"].contains(rest.first ?? "") ? .deletes : nil
        case "push": return rest.contains { $0.hasPrefix("--force") || $0 == "-f" || $0 == "--delete" || $0 == "--mirror" } ? .deletes : .sends
        case "send-email", "svn": return .sends
        case "config": return has(rest.joined(separator: " "), #"credential|alias|hook|sshcommand|askpass|editor|pager"#) ? .account : nil
        default: return nil
        }
    }

    /// Code handed to an interpreter: a sum or a puzzle is fine; files, other programs and the network ask.
    static func ofCode(_ code: String) -> ActionRisk? {
        if has(code, #"\b(rmtree|unlink|rmdir|rmSync|unlinkSync|os\.remove|os\.removedirs|File\.delete|fs\.rm|truncate)\b|\.delete\("#) { return .deletes }
        return has(code, #"\b(subprocess|popen|os\.system|os\.exec\w*|spawn\w*|child_process|execSync|exec|eval|compile|__import__|importlib|ctypes|pty|"#
            + #"requests|urllib\w*|httpx|aiohttp|http|https|socket|smtplib|ftplib|paramiko|fetch|axios|curl|"#
            + #"shutil|writeFile\w*|appendFile\w*|write_text|write_bytes|base64|b64decode|marshal|pickle|keyring|environ|getenv|system)\b"#
            + #"|open\([^)]*,\s*(mode\s*=\s*)?['"][rwax]?[wax+]|`"#) ? .unknownCode : nil
    }

    // MARK: Scripts (AppleScript)

    public static func ofScript(_ script: String, afterScreenText: Bool = false) -> ActionRisk? {
        // What it runs in the shell, judged as a command; put together from pieces, it can't be.
        let shell = #"do shell script\s+"((?:[^"\\]|\\.)*)"(\s*&)?"#
        var rest = script
        var found: [ActionRisk] = []
        while let match = first(shell, in: rest) {
            let inside = match.groups[0].replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            if !match.groups[1].isEmpty { found.append(.unknownCode) }
            if let risk = ofCommand(inside, afterScreenText: afterScreenText) { found.append(risk) }
            rest.replaceSubrange(match.range, with: "")
        }
        if has(rest, #"\bdo shell script\b|\brun script\b|\bload script\b"#) { found.append(.unknownCode) }
        if has(rest, #"\badministrator privileges\b"#) { found.append(.account) }
        // Commands, not the words inside quotes ("remind me to delete …").
        let code = rest.replacingOccurrences(of: #""(?:[^"\\]|\\.)*""#, with: "\"\"", options: .regularExpression)
        if has(code, #"\b(delete|erase)\b|\bempty\s+(the\s+)?trash\b|\bto\s+(the\s+)?trash\b|key code (51|117)\b[^\n]*command|\bsaving no\b|without saving"#) {
            found.append(.deletes)
        }
        // The buttons it presses in other apps, by their names.
        for name in all(#"\bclick\s+(?:the\s+)?(?:first\s+)?(?:button|menu item)\s+"([^"]*)""#, in: rest) {
            if let risk = ofClick("button \"\(name)\"") { found.append(risk) }
        }
        if has(code, #"\b(shut down|restart|log out)\b|\bpasswords?\b"#) { found.append(.account) }
        // A script run in a web page: what it reaches for, and what it presses.
        if has(rest, #"\b(do javascript|execute\b[^\n]*\bjavascript)\b"#) {
            if has(rest, #"\b(fetch|XMLHttpRequest|sendBeacon|WebSocket|document\.cookie|localStorage|sessionStorage|indexedDB|eval)\b"#) { found.append(.unknownCode) }
            if has(rest, #"\.(click|submit|requestSubmit)\("#), let risk = ofClick(rest.replacingOccurrences(of: #"[^\w₹$]+"#, with: " ", options: .regularExpression)) {
                found.append(risk)
            }
        }
        if afterScreenText {
            for match in all(#"open location\s+"([^"]*)""#, in: rest) {
                if let risk = URL(string: match).flatMap(ofAddress) { found.append(risk) }
            }
        }
        let order: [ActionRisk] = [.deletes, .account, .privateFile, .overwrites, .installs, .pays, .sends, .unknownCode, .carriesData]
        return order.first(where: found.contains)
    }

    /// A script that sends a message or an email.
    public static func scriptSends(_ script: String) -> Bool {
        let code = script.replacingOccurrences(of: #""(?:[^"\\]|\\.)*""#, with: "\"\"", options: .regularExpression)
        return has(code, #"\bsend\b"#)
    }

    // MARK: Reading a command

    private static func name(_ program: String) -> String { String(program.split(separator: "/").last ?? Substring(program)) }

    /// The programs a line runs, one piece each, and the files it writes over with `>`. Quotes are respected; what's in
    /// $( ), ` ` and ( ) is a piece of its own, inside double quotes too. $(( )) is a sum.
    static func split(_ text: String) -> (pieces: [String], writes: [String]) {
        var pieces: [String] = [], writes: [String] = []
        var piece = ""
        var double = false
        /// What each open bracket was: a program's ($( or (), and whether double quotes were open round it.
        var open: [Bool] = []
        let c = Array(text)
        var i = 0
        func end() { pieces.append(piece); piece = "" }
        while i < c.count {
            let ch = c[i], next = i + 1 < c.count ? c[i + 1] : " "
            if ch == "\\" { piece.append(ch); if i + 1 < c.count { piece.append(next) }; i += 2; continue }
            if ch == "'", !double {
                piece.append(ch); i += 1
                while i < c.count, c[i] != "'" { piece.append(c[i]); i += 1 }
                piece.append("'"); i += 1; continue
            }
            if ch == "$", next == "(", i + 2 < c.count, c[i + 2] == "(" {
                var depth = 0
                repeat { if c[i] == "(" { depth += 1 } else if c[i] == ")" { depth -= 1 }; i += 1 } while i < c.count && (depth > 0 || c[i - 1] == "$")
                piece.append("0"); continue
            }
            if ch == "$", next == "(" { piece.append(double ? "X\"" : "X"); end(); open.append(double); double = false; i += 2; continue }
            if ch == ")", let was = open.popLast() { end(); double = was; if was { piece.append("X\"") } else { piece.append("X") }; i += 1; continue }
            if ch == "`" { if double { piece.append("\"") }; end(); double = false; i += 1; continue }
            if ch == "\"" { double.toggle(); piece.append(ch); i += 1; continue }
            if double { piece.append(ch); i += 1; continue }
            if ch == "(" { end(); open.append(false); i += 1; continue }
            if ch == ">" || (ch == "&" && next == ">") {
                if ch == "&" { i += 1 }
                i += 1
                let appends = i < c.count && c[i] == ">"
                if appends { i += 1 }
                if i < c.count, c[i] == "|" { i += 1 }
                if i < c.count, c[i] == "&" { i += 1; while i < c.count, c[i].isNumber || c[i] == "-" { i += 1 }; piece.append(" "); continue }
                while i < c.count, c[i] == " " { i += 1 }
                var path = ""
                var quote: Character?
                while i < c.count {
                    if let q = quote { if c[i] == q { quote = nil } else { path.append(c[i]) } }
                    else if c[i] == "\"" || c[i] == "'" { quote = c[i] }
                    else if " \n;|&)".contains(c[i]) { break }
                    else { path.append(c[i]) }
                    i += 1
                }
                if !appends { writes.append(path) }
                while let last = piece.last, last.isNumber, piece.dropLast().last?.isWhitespace ?? true { piece.removeLast() }
                piece.append(" "); continue
            }
            if ch == "#", piece.last?.isWhitespace ?? true { while i < c.count, c[i] != "\n" { i += 1 }; continue }
            if ";|&\n".contains(ch) { end(); i += 1; continue }
            piece.append(ch); i += 1
        }
        end()
        return (pieces.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, writes)
    }

    /// A piece's words, quotes taken off.
    static func words(_ piece: String) -> [String] {
        var out: [String] = [], word = "", quote: Character?, started = false
        var escaped = false
        for ch in piece {
            if escaped { word.append(ch); escaped = false; started = true; continue }
            if ch == "\\", quote != "'" { escaped = true; continue }
            if let q = quote { if ch == q { quote = nil } else { word.append(ch) }; continue }
            if ch == "\"" || ch == "'" { quote = ch; started = true; continue }
            if ch.isWhitespace { if started || !word.isEmpty { out.append(word) }; word = ""; started = false; continue }
            word.append(ch)
        }
        if started || !word.isEmpty { out.append(word) }
        return out
    }

    // MARK: Patterns

    private static func has(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private struct Match { let range: Range<String.Index>; let groups: [String] }

    private static func first(_ pattern: String, in text: String) -> Match? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return Match(range: range, groups: (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" })
    }

    private static func all(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
    }
}
