// Port of starling/providers/gemini_computer_use.py (Starling, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Google Gemini Computer Use provider (`streamGenerateContent` SSE). Calls a Gemini computer-use model (default
// `gemini-4-neon`) with the native `computerUse` tool enabled for `ENVIRONMENT_DESKTOP`, maps the model's normalized
// 0-999 grid coordinates into screenshot pixel space, and streams command lines as each action arrives.
//
// Unknown or unsupported actions (and blocked/unconfirmed safety decisions) become `say "..."` lines and are never
// silently dropped. The model's arguments are read as `json.loads` gives them (`PyValue`), so a wrong type is handled
// as the Python handles it.

import Foundation

public enum STProvidersGeminiComputerUse {
    public static let DEFAULT_MODEL = "gemini-4-neon"
    public static let DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"
    public static let DEFAULT_ENVIRONMENT = "ENVIRONMENT_DESKTOP"
    public static let GRID_SIZE = 1000
    public static let DEFAULT_SCROLL_MAGNITUDE = 300

    /// Extra key aliases emitted by Gemini Computer Use (X11 / Playwright / W3C names) mapped into canonical names.
    public static let keyAliases: [(String, String)] = [
        ("control_l", "control"), ("control_r", "rightcontrol"), ("ctrl_l", "control"), ("ctrl_r", "rightcontrol"),
        ("shift_l", "shift"), ("shift_r", "rightshift"), ("alt_l", "option"), ("alt_r", "rightoption"),
        ("option_l", "option"), ("option_r", "rightoption"), ("super_l", "cmd"), ("super_r", "rightcmd"),
        ("meta_l", "cmd"), ("meta_r", "rightcmd"), ("command_l", "cmd"), ("command_r", "rightcmd"),
        ("caps_lock", "capslock"), ("arrow_left", "left"), ("arrow_right", "right"), ("arrow_up", "up"),
        ("arrow_down", "down"), ("kp_enter", "return"), ("linefeed", "return"), ("prior", "pageup"),
        ("next", "pagedown"), ("bracketleft", "["), ("bracketright", "]"), ("apostrophe", "'"), ("grave", "`"),
        ("audio_raise_volume", "volumeup"), ("audio_lower_volume", "volumedown"), ("audio_mute", "mute"),
    ]

    static var win32: Bool { STActKeys.hostIsWindows }

    /// Encode text as a double-quoted single-line argument for the command grammar.
    public static func quoteArg(_ text: String) -> String {
        var t = STPy.replace(text, "\\", "\\\\")
        t = STPy.replace(t, "\"", "\\\"")
        t = STPy.replace(t, "\r\n", "\n")
        t = STPy.replace(t, "\r", "\n")
        t = STPy.replace(t, "\n", "\\n")
        t = STPy.replace(t, "\t", "\\t")
        return "\"\(t)\""
    }

    public static func formatSay(_ text: String) -> String {
        let cleaned = STPy.split(STPy.strip(text)).joined(separator: " ")
        return "say \(quoteArg(cleaned.isEmpty ? "action noted" : cleaned))"
    }

    /// `float(value)` of a finite int or float (not a bool); the ValueError's message otherwise.
    static func finite(_ value: PyValue, _ what: String) -> Result<Double, STPyValueError> {
        var x: Double?
        switch value {
        case .int(let i): x = Double(i)
        case .float(let f): x = f
        case .bigInt(let s): x = Double(s)
        default: x = nil
        }
        if let x, x.isFinite { return .success(x) }
        return .failure(STPyValueError("invalid \(what): \(value.pyRepr)"))
    }

    /// Map a normalized 0-999 coordinate to `[0, size - 1]` screenshot pixels.
    public static func denormalizeCoord(_ value: PyValue, _ size: Int) throws -> Int {
        if size <= 0 { throw STPyValueError("screenshot dimension must be positive, got \(size)") }
        let v = try finite(value, "coordinate").get()
        let clamped = max(0.0, min(Double(GRID_SIZE - 1), v))
        let px = Int((clamped / Double(GRID_SIZE)) * Double(size))
        return max(0, min(size - 1, px))
    }

    public static func denormalizePoint(_ x: PyValue, _ y: PyValue, _ width: Int, _ height: Int) throws -> (Int, Int) {
        (try denormalizeCoord(x, width), try denormalizeCoord(y, height))
    }

    /// Map a 0-999 scroll magnitude into positive screenshot pixels.
    public static func denormalizeMagnitude(_ magnitude: PyValue, _ axisSize: Int) throws -> Int {
        if axisSize <= 0 { throw STPyValueError("axis dimension must be positive, got \(axisSize)") }
        let v = try finite(magnitude, "scroll magnitude").get()
        let clamped = max(0.0, min(Double(GRID_SIZE), abs(v)))
        return max(1, Int(((clamped / Double(GRID_SIZE)) * Double(axisSize)).rounded(.toNearestOrEven)))
    }

    /// Normalize a Gemini Computer Use key name to the brain's key names.
    public static func normalizeGeminiKey(_ raw: String) -> String? {
        if raw == " " { return "space" }
        var token = STPy.lower(STPy.strip(raw))
        if token.isEmpty { return nil }
        // X11 / Playwright `Delete` is forward delete; macOS Backspace is `BackSpace`.
        if token == "delete" { return "forwarddelete" }
        if let a = keyAliases.first(where: { STPy.eq($0.0, token) }) { token = a.1 }
        guard let key = STActKeys.normalizeKey(token) else { return nil }
        // The adapter emits a command line that the parser will normalize again.
        return win32 && key == "delete" ? "backspace" : key
    }

    static func extractXY(_ args: PyValueDict, _ w: Int, _ h: Int, _ xKey: String = "x", _ yKey: String = "y")
        -> (Int, Int)?
    {
        guard let x = args[xKey], let y = args[yKey] else { return nil }
        return try? denormalizePoint(x, y, w, h)
    }

    static func unsupportedSay(_ name: String, _ args: PyValueDict, _ detail: String = "") -> String {
        var bits = ["Unsupported Gemini action \(name)"]
        if !detail.isEmpty { bits.append(detail) }
        if case .str(let intent)? = args["intent"], !STPy.strip(intent).isEmpty {
            bits.append("intent: \(STPy.strip(intent))")
        }
        return formatSay(bits.joined(separator: "; "))
    }

    /// `str(data.get(key, default)).strip().lower()`.
    static func word(_ d: PyValueDict, _ key: String, _ fallback: String) -> String {
        STPy.lower(STPy.strip(d[key]?.pyStr ?? fallback))
    }

    static func keyOf(_ raw: PyValue?) -> String? {
        if case .str(let s)? = raw { return normalizeGeminiKey(s) }
        return nil
    }

    static func reprOpt(_ v: PyValue?) -> String { v?.pyRepr ?? "None" }

    /// Convert one Gemini Computer Use function call into command lines.
    public static func actionToLines(_ name: String, _ args: PyValue?, width: Int, height: Int,
                                     requireConfirmationBlocks: Bool = true) -> [String]
    {
        let action = STPy.lower(STPy.strip(name))
        var data = PyValueDict()
        if case .dict(let d)? = args { data = d }
        func unsupported(_ detail: String) -> [String] { [unsupportedSay(action, data, detail)] }

        // Honor Gemini Computer Use safety decisions before emitting any action.
        if case .dict(let safety)? = data["safety_decision"] {
            let decision = word(safety, "decision", "")
            let explanation = STPy.strip((safety["explanation"]?.truthy ?? false) ? safety["explanation"]!.pyStr : "")
            if decision == "blocked" {
                return [formatSay(explanation.isEmpty ? "Blocked action \(action)" : "Blocked action \(action): \(explanation)")]
            }
            if decision == "require_confirmation" && requireConfirmationBlocks {
                return [formatSay(explanation.isEmpty ? "Confirmation required for \(action)"
                    : "Confirmation required for \(action): \(explanation)")]
            }
        }

        func pointLine(_ verb: String, _ tail: String = "") -> [String] {
            guard let (x, y) = extractXY(data, width, height) else { return unsupported("missing or invalid x/y") }
            return ["\(verb) \(x) \(y)\(tail)"]
        }
        switch action {
        case "click", "click_at": return pointLine("click")
        case "double_click": return pointLine("double")
        case "triple_click": return pointLine("click", " left x3")
        case "right_click": return pointLine("click", " right")
        case "middle_click": return pointLine("click", " middle")
        case "move", "hover_at": return pointLine("move")
        default: break
        }

        if action == "drag_and_drop" {
            let start = extractXY(data, width, height, "start_x", "start_y") ?? extractXY(data, width, height)
            let end = extractXY(data, width, height, "end_x", "end_y")
                ?? extractXY(data, width, height, "destination_x", "destination_y")
            guard let s = start, let e = end else { return unsupported("missing or invalid drag coordinates") }
            return ["drag \(s.0) \(s.1) \(e.0) \(e.1)"]
        }

        if ["scroll", "scroll_at", "scroll_document"].contains(action) {
            let pt: (Int, Int)
            do {
                if action == "scroll_document" && data["x"] == nil && data["y"] == nil {
                    pt = try denormalizePoint(.int(500), .int(500), width, height)
                } else if let p = extractXY(data, width, height) {
                    pt = p
                } else {
                    pt = try denormalizePoint(.int(500), .int(500), width, height)
                }
            } catch {
                return unsupported("\(error)")
            }
            let direction = word(data, "direction", "down")
            let rawMag = data["magnitude_in_pixels"] ?? data["magnitude"] ?? .int(DEFAULT_SCROLL_MAGNITUDE)
            do {
                let dx: Int, dy: Int
                switch direction {
                case "down": (dx, dy) = (0, try denormalizeMagnitude(rawMag, height))
                case "up": (dx, dy) = (0, -(try denormalizeMagnitude(rawMag, height)))
                case "right": (dx, dy) = (try denormalizeMagnitude(rawMag, width), 0)
                case "left": (dx, dy) = (-(try denormalizeMagnitude(rawMag, width)), 0)
                default: return unsupported("unknown scroll direction \(STPy.repr(direction))")
                }
                return ["scroll \(pt.0) \(pt.1) \(dx) \(dy)"]
            } catch {
                return unsupported("\(error)")
            }
        }

        if action == "type" || action == "type_text_at" {
            var lines: [String] = []
            if data["x"] != nil && data["y"] != nil {
                guard let (x, y) = extractXY(data, width, height) else { return unsupported("invalid x/y for type") }
                lines.append("click \(x) \(y)")
            }
            if data["clear_before_typing"]?.truthy ?? false {
                lines.append(win32 ? "press ctrl+a" : "press cmd+a")
                lines.append("press delete")
            }
            if case .str(let text)? = data["text"], !text.isEmpty {
                let n = STPy.len(text)
                var i = 0
                while i < n {
                    lines.append("type \(quoteArg(STPy.slice(text, i, i + STCommands.MAX_TYPE_CHARS)))")
                    i += STCommands.MAX_TYPE_CHARS
                }
            }
            if data["press_enter"]?.truthy ?? false { lines.append("press return") }
            return lines.isEmpty ? unsupported("empty type text") : lines
        }

        if ["press_key", "key_down", "key_up"].contains(action) {
            let raw = data["key"]
            guard let norm = keyOf(raw) else { return unsupported("unknown key \(reprOpt(raw))") }
            let verb = action == "press_key" ? "press" : action == "key_down" ? "hold" : "release"
            return ["\(verb) \(norm)"]
        }

        if action == "hotkey" || action == "key_combination" {
            let raw = data["keys"]
            var parts: [String] = []
            switch raw {
            case .str(let s)?: parts = STPy.split(s, "+").filter { !$0.isEmpty }
            case .list(let l)?: parts = l.map(\.pyStr)
            default: parts = []
            }
            if parts.isEmpty { return unsupported("missing keys") }
            var normalized: [String] = []
            for p in parts {
                guard let n = normalizeGeminiKey(p) else {
                    return unsupported("unknown key \(STPy.repr(p)) in \(reprOpt(raw))")
                }
                normalized.append(n)
            }
            return ["press \(normalized.joined(separator: "+"))"]
        }

        if action == "wait" || action == "wait_5_seconds" {
            let raw: PyValue = action == "wait_5_seconds" ? .int(5) : (data["seconds"] ?? .int(1))
            guard case .success(let sec) = finite(raw, "seconds") else {
                return unsupported("invalid seconds \(raw.pyRepr)")
            }
            let r = (sec * 1000.0).rounded(.toNearestOrEven)
            let ms = r >= Double(STCommands.MAX_WAIT_MS) ? STCommands.MAX_WAIT_MS : r <= 0 ? 0 : Int(r)
            return ["wait \(ms)"]
        }

        if action == "mouse_down" || action == "mouse_up" {
            var button = word(data, "button", "left")
            if !["left", "right", "middle"].contains(button) { button = "left" }
            var lines: [String] = []
            if data["x"] != nil || data["y"] != nil {
                guard let (x, y) = extractXY(data, width, height) else { return unsupported("invalid x/y") }
                lines.append("move \(x) \(y)")
            }
            lines.append(action == "mouse_down" ? "hold mouse \(button)" : "release mouse")
            return lines
        }

        // Known Gemini actions without a direct command grammar equivalent, plus any unknown action: always produce a
        // `say` line so nothing is silently dropped.
        var detail: [String] = []
        if action == "long_press" {
            if let (x, y) = extractXY(data, width, height) { detail.append("at (\(x), \(y))") }
        } else if action == "navigate", case .str(let url)? = data["url"] {
            detail.append("url=\(url)")
        } else if action == "open_app", case .str(let app)? = data["app_name"] {
            detail.append("app=\(app)")
        }
        return [unsupportedSay(action.isEmpty ? "unknown" : action, data, detail.joined(separator: ", "))]
    }

    /// The request options beyond the messages.
    public struct PayloadOptions: Sendable {
        public var maxTokens = 800
        public var environment = DEFAULT_ENVIRONMENT
        public var excludedPredefinedFunctions: [String] = []
        public var enablePromptInjectionDetection: Bool?
        public var thinkingLevel: String?
        public init() {}
    }

    /// Build a `streamGenerateContent` request body with the `computerUse` tool, in the Python's key order.
    public static func buildPayload(_ messages: [Message], _ images: [Frame], tools: [ToolSpec] = [],
                                    _ o: PayloadOptions = PayloadOptions()) -> PyValueDict
    {
        let systemParts = messages.filter { $0.role == "system" && !$0.content.isEmpty }.map(\.content)
        var contents: [(String, [PyValue])] = messages.filter { $0.role != "system" }.map {
            ($0.role == "assistant" ? "model" : "user", [["text": .str($0.content)]])
        }
        if !images.isEmpty {
            if contents.last?.0 != "user" { contents.append(("user", [])) }
            let parts: [PyValue] = images.map { ["inlineData": ["mimeType": .str($0.mime), "data": .str($0.b64())]] }
            contents[contents.count - 1].1 = parts + contents[contents.count - 1].1
        }
        if contents.isEmpty {
            contents.append(("user", [["text": "Inspect the screen and choose the next action."]]))
        }
        var cu: PyValueDict = ["environment": .str(o.environment)]
        if !o.excludedPredefinedFunctions.isEmpty {
            cu["excludedPredefinedFunctions"] = .list(o.excludedPredefinedFunctions.map { .str($0) })
        }
        if let b = o.enablePromptInjectionDetection { cu["enablePromptInjectionDetection"] = .bool(b) }
        var requestTools: [PyValue] = [["computerUse": .dict(cu)]]
        if !tools.isEmpty {
            let decls: [PyValue] = tools.map { t in
                var d: PyValueDict = ["name": .str(t.name), "description": .str(t.description)]
                let params = STProvidersPyjson.from(.object(t.parameters))
                if params.truthy { d["parameters"] = params }
                return .dict(d)
            }
            requestTools.append(["functionDeclarations": .list(decls)])
        }
        var gen: PyValueDict = ["maxOutputTokens": .int(o.maxTokens)]
        if let level = o.thinkingLevel, !level.isEmpty { gen["thinkingConfig"] = ["thinkingLevel": .str(level)] }
        var payload: PyValueDict = [
            "contents": .list(contents.map { ["role": .str($0.0), "parts": .list($0.1)] }),
            "tools": .list(requestTools),
            "generationConfig": .dict(gen),
        ]
        if !systemParts.isEmpty {
            payload["systemInstruction"] = ["parts": [["text": .str(systemParts.joined(separator: "\n\n"))]]]
        }
        return payload
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> GeminiComputerUseProvider {
        GeminiComputerUseProvider(model, apiKey: STProvidersBase.apiKey(config, "gemini"),
                                  baseUrl: try config.baseUrl("gemini"))
    }
}

/// Provider that drives a Gemini Computer Use model and emits command lines.
public final class GeminiComputerUseProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    let key: String?
    public let baseUrl: String
    public var environment = STProvidersGeminiComputerUse.DEFAULT_ENVIRONMENT
    public var defaultWidth = 1280
    public var defaultHeight = 800
    public var excludedPredefinedFunctions: [String] = []
    public var enablePromptInjectionDetection: Bool?
    private let lock = NSLock()
    private var _thinkingLevel: String?
    public var requireConfirmationBlocks = true
    public let timingCell = TimingCell()

    /// `thinking_level` as the constructor takes it: "auto" (the model's lowest-latency level), a level, or nil.
    public enum Thinking: Sendable { case auto, level(String?) }

    public init(_ model: String = STProvidersGeminiComputerUse.DEFAULT_MODEL, apiKey: String?,
                baseUrl: String = STProvidersGeminiComputerUse.DEFAULT_BASE_URL, thinking: Thinking = .auto)
    {
        let m = model.isEmpty ? STProvidersGeminiComputerUse.DEFAULT_MODEL : model
        self.model = m.hasPrefix("models/") ? String(m.dropFirst(7)) : m
        name = "gemini-computer-use:\(self.model)"
        key = apiKey
        self.baseUrl = STPy.rstrip(baseUrl.isEmpty ? STProvidersGeminiComputerUse.DEFAULT_BASE_URL : baseUrl, "/")
        switch thinking {
        case .auto: _thinkingLevel = STProvidersGemini.defaultThinking(self.model)?["thinkingLevel"]?.string
        case .level(let l): _thinkingLevel = l
        }
    }

    public var thinkingLevel: String? {
        get { lock.lock(); defer { lock.unlock() }; return _thinkingLevel }
        set { lock.lock(); _thinkingLevel = newValue; lock.unlock() }
    }

    public var hasKey: Bool { !(key ?? "").isEmpty }
    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    /// It denormalizes the 0-999 grid itself before emitting lines.
    public var coordinateSpace: String? { "pixels" }
    public var timing: StreamTiming? { timingCell.timing }

    public func payload(_ messages: [Message], _ images: [Frame], _ tools: [ToolSpec], _ maxTokens: Int) -> PyValueDict {
        var o = STProvidersGeminiComputerUse.PayloadOptions()
        o.maxTokens = maxTokens
        o.environment = environment
        o.excludedPredefinedFunctions = excludedPredefinedFunctions
        o.enablePromptInjectionDetection = enablePromptInjectionDetection
        o.thinkingLevel = thinkingLevel
        return STProvidersGeminiComputerUse.buildPayload(messages, images, tools: tools, o)
    }

    /// `"".join(buf).strip()` as a `say` line, or nil.
    static func flush(_ buf: inout [String]) -> String? {
        if buf.isEmpty { return nil }
        let combined = STPy.strip(buf.joined())
        buf.removeAll()
        return combined.isEmpty ? nil : STProvidersGeminiComputerUse.formatSay(combined) + "\n"
    }

    static func getOr(_ v: PyValue, _ key: String, _ fallback: PyValue) throws -> PyValue {
        try v.get(key) ?? fallback
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            guard let key = self.key, !key.isEmpty else { throw ProviderError("no Gemini API key (set GEMINI_API_KEY)") }
            let width = images.last?.width ?? self.defaultWidth
            let height = images.last?.height ?? self.defaultHeight
            let url = "\(self.baseUrl)/models/\(self.model):streamGenerateContent?alt=sse"
            let headers = [("x-goog-api-key", key), ("content-type", "application/json")]
            self.timingCell.reset()
            var payload = self.payload(messages, images, tools, maxTokens)
            var retried = false
            while true {
                var buffer: [String] = []
                var yielded = false
                do {
                    let events = STProvidersHTTP.sseJson(url, headers: headers, payload: .dict(payload),
                                                         timing: self.timingCell, baseUrl: self.baseUrl)
                    for try await d in events {
                        let ev = PyValue.dict(d)
                        if ev.has("error") {
                            let err = try ev.get("error") ?? .none
                            var status = try err.get("status") ?? .none
                            if !status.truthy { status = try err.get("code") ?? .none }
                            if !status.truthy { status = "unknown" }
                            throw ProviderError("Gemini Computer Use error: \(status.pyStr)")
                        }
                        if case .dict(let usage)? = try ev.get("usageMetadata") {
                            if let v = usage["promptTokenCount"], v != .none {
                                self.timingCell.setInputTokens(STProvidersBase.tokens(v))
                            }
                            if let v = usage["candidatesTokenCount"], v != .none {
                                self.timingCell.setOutputTokens(STProvidersBase.tokens(v))
                            }
                        }
                        for cand in try Self.getOr(ev, "candidates", .list([])).iter() {
                            let content = try Self.getOr(cand, "content", .dict(PyValueDict()))
                            for part in try Self.getOr(content, "parts", .list([])).iter() {
                                if try part.get("thought")?.truthy ?? false { continue }
                                var fc = try part.get("functionCall") ?? .none
                                if !fc.truthy { fc = try part.get("function_call") ?? .none }
                                if case .dict = fc {
                                    if let pending = Self.flush(&buffer) {
                                        self.timingCell.markToken()
                                        yielded = true
                                        yield(pending)
                                    }
                                    let name = (try fc.get("name") ?? "").pyStr
                                    let lines = STProvidersGeminiComputerUse.actionToLines(
                                        name, try fc.get("args"), width: width, height: height,
                                        requireConfirmationBlocks: self.requireConfirmationBlocks)
                                    for line in lines {
                                        self.timingCell.markToken()
                                        yielded = true
                                        yield(line + "\n")
                                    }
                                    continue
                                }
                                if case .str(let text)? = try part.get("text"), !text.isEmpty {
                                    buffer.append(text)
                                    if text.unicodeScalars.contains("\n"), let pending = Self.flush(&buffer) {
                                        self.timingCell.markToken()
                                        yielded = true
                                        yield(pending)
                                    }
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                } catch let exc as ProviderError {
                    if !yielded && STProvidersGemini._dropThinkingForRetry(&payload, exc) {
                        retried = true
                        self.timingCell.reset()
                        continue
                    }
                    throw exc
                }
                if let pending = Self.flush(&buffer) {
                    self.timingCell.markToken()
                    yielded = true
                    yield(pending)
                }
                if retried && yielded { self.thinkingLevel = nil }
                self.timingCell.markDone()
                return
            }
        }
    }
}
