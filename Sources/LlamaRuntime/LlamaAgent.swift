import CLlama
import Foundation
import MurmurIndex

/// Murmur Agent (Qwen 3.5, 4B) on llama.cpp in Murmur's engine: the model that decides each step of a command, run
/// the way Ollama runs it (the same prompt, `AgentChat`; greedy at temperature 0; Ollama's sampler otherwise) so it is
/// as accurate, with no Ollama to install.
///
/// What makes it quick without holding more memory:
/// - Murmur's rules and tools (4,000–9,000 tokens) start every prompt and are the same for every command with the same
///   tool sets; only the time, the front app and the request after them change. Once read, the model's state at the
///   end of the rules is saved to a file (`Snapshots`) and loaded the next time in a fraction of a second, instead of
///   read again: a command's first step reads only what's new. The files live on disk, not in memory, and survive
///   the model being unloaded and Murmur restarting.
/// - Within one command, each step's prompt is the last one plus the step's result: the state at the end of the last
///   step's history is kept in memory (one at a time) and only what's new is read.
/// - Qwen 3.5 keeps attention for one layer in four (the others hold a fixed-size recurrent state), so a 16K context
///   costs about 0.5 GB, not 2 GB.
///
/// One request at a time; the service (`murmur-engine agent-service`) runs them in order.
public final class LlamaAgent {
    public struct Settings: Sendable {
        /// Ollama's num_ctx as Murmur sets it: 16K, or 8K on a machine with 8 GB or less (OllamaClient.contextWindow).
        public var contextSize: Int32
        /// Where read prompt states are saved; nil keeps none on disk.
        public var snapshotFolder: URL?
        /// At most this many bytes of saved states on disk (oldest used first out).
        public var snapshotBudget: Int64
        /// Keep the end of the last step's history in memory for the next step (else it goes to disk).
        public var keepLastInMemory: Bool

        public init(contextSize: Int32, snapshotFolder: URL?, snapshotBudget: Int64, keepLastInMemory: Bool) {
            self.contextSize = contextSize
            self.snapshotFolder = snapshotFolder
            self.snapshotBudget = snapshotBudget
            self.keepLastInMemory = keepLastInMemory
        }

        /// For this machine's memory.
        public static func forMachine(memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                      snapshotFolder: URL?) -> Settings {
            let small = memory <= 9 << 30
            // The last step's state (about 0.2 GB at 5,000 tokens) stays in memory even on a small machine: writing it
            // to disk every step would cost more than it saves.
            return Settings(contextSize: small ? 8192 : 16384, snapshotFolder: snapshotFolder,
                            snapshotBudget: small ? 1 << 30 : 3 << 30, keepLastInMemory: true)
        }
    }

    /// How a request went, for logs and measurements.
    public struct Stats: Sendable {
        public var promptTokens = 0
        /// Tokens not read again: restored from a saved state or still in the model.
        public var reused = 0
        public var restoredFrom = ""            // "memory", "disk" or ""
        public var promptSeconds = 0.0
        public var generated = 0
        public var generateSeconds = 0.0
        public var cut = 0                       // tokens dropped from the start to fit (as Ollama does)

        public var json: [String: Any] {
            ["prompt_tokens": promptTokens, "reused": reused, "restored_from": restoredFrom,
             "prompt_ms": Int(promptSeconds * 1000), "generated": generated, "generate_ms": Int(generateSeconds * 1000),
             "cut": cut]
        }
    }

    public let file: URL
    public let settings: Settings
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private let vocab: OpaquePointer?
    /// Whether the model's memory can be cut back to an earlier point (attention-only models); Qwen 3.5's recurrent
    /// layers can't, so it goes back by restoring a saved state instead.
    private let canTruncate: Bool
    /// What the model holds now.
    private var live: [llama_token] = []
    /// The state at the end of the last step's history (before the answer starts), and its tokens.
    private var lastState: (tokens: [llama_token], data: [UInt8])?
    private let snapshots: Snapshots?
    private let identity: String

    public init(file: URL, settings: Settings) throws {
        _ = LlamaEmbedder.backend
        let onGPU = !LlamaEmbedder.cpuOnly
        var opened = Self.open(file, settings, onGPU: onGPU)
        // A PC's graphics card without the memory for it (or a driver that won't have it): the processor runs it
        // instead. (A Mac's GPU shares the Mac's memory: if it doesn't load there, it doesn't load.)
        if opened == nil, onGPU, Self.fallsBackToProcessor {
            LlamaLog.shared.line("agent: the model didn't load on the GPU; loading it on the processor")
            opened = Self.open(file, settings, onGPU: false)
        }
        guard let (model, context) = opened else {
            throw WorkerError.failed("can't load \(file.path)")
        }
        self.model = model
        self.context = context
        self.file = file
        self.settings = settings
        vocab = llama_model_get_vocab(model)
        canTruncate = !llama_model_is_recurrent(model) && !llama_model_is_hybrid(model)
        // A saved state only fits the same model file with the same context: both are in its name.
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        identity = "\(file.lastPathComponent)-\(size)-\(settings.contextSize)-\(LlamaAgent.stateVersion)"
        snapshots = settings.snapshotFolder.map { Snapshots(folder: $0, budget: settings.snapshotBudget) }
    }

    #if os(macOS)
    private static let fallsBackToProcessor = false
    #else
    private static let fallsBackToProcessor = true
    #endif

    /// The model and a context for it, on the GPU (every layer) or the processor; nil when either can't be made.
    private static func open(_ file: URL, _ settings: Settings, onGPU: Bool) -> (OpaquePointer, OpaquePointer)? {
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = onGPU ? 999 : 0
        guard let model = llama_model_load_from_file(file.path, modelParams) else { return nil }
        var params = llama_context_default_params()
        params.n_ctx = UInt32(settings.contextSize)
        params.n_batch = 2048
        params.n_ubatch = 512
        params.n_seq_max = 1
        params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        params.no_perf = true
        #if !os(macOS)
        params.n_threads = LlamaEmbedder.threads
        params.n_threads_batch = LlamaEmbedder.threads
        #endif
        guard let context = llama_init_from_model(model, params) else {
            llama_model_free(model)
            return nil
        }
        return (model, context)
    }

    /// Changes when the saved states' format or meaning does (they are then read again, not loaded).
    static let stateVersion = "s1"

    deinit { close() }

    public func close() {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        context = nil
        model = nil
        lastState = nil
    }

    /// Frees what can be read again (the state kept in memory), keeping the model loaded.
    public func trim() {
        lastState = nil
    }

    // MARK: Answering

    public struct Sampling: Sendable {
        public var temperature: Double = 0
        public var maxTokens: Int? = nil
        public var seed: UInt32 = UInt32.random(in: 0...UInt32.max)
        /// A GBNF grammar the answer must follow (quick decisions), or nil.
        public var grammar: String? = nil
        public init(temperature: Double = 0, maxTokens: Int? = nil, grammar: String? = nil) {
            self.temperature = temperature
            self.maxTokens = maxTokens
            self.grammar = grammar
        }
    }

    /// The model's text for this prompt. `stop` is asked every few tokens (the caller went away: stop early).
    public func complete(_ prompt: AgentChat.Prompt, sampling: Sampling, stop: () -> Bool = { false })
        throws -> (text: String, stats: Stats) {
        guard let context, let vocab else { throw WorkerError.failed("the agent model is closed") }
        var stats = Stats()
        let started = Date()

        // The prompt's tokens: the whole text at once, as Ollama does it.
        var all = try tokens(prompt.text)
        stats.promptTokens = all.count

        // The points worth saving the state at, as token counts: the last token boundary at or before each mark.
        var saveAt: [Int: AgentChat.Mark] = [:]
        if !prompt.marks.isEmpty {
            let ends = byteEnds(all)
            for mark in prompt.marks {
                var low = 0, high = ends.count           // how many tokens end at or before the mark
                while low < high {
                    let middle = (low + high) / 2
                    if ends[middle] <= mark.offset { low = middle + 1 } else { high = middle }
                }
                if low > 0, low < all.count { saveAt[low] = mark }
            }
        }
        // With the rules' end marked, the tools' end is no use on its own (the rules follow them every time).
        if saveAt.values.contains(where: { if case .stable = $0 { true } else { false } }) {
            saveAt = saveAt.filter { if case .tools = $0.value { false } else { true } }
        }

        // Room for the answer: Ollama cuts a prompt that doesn't fit from the start, keeping its first 4 tokens.
        let room = Int(settings.contextSize) - min(sampling.maxTokens ?? 512, Int(settings.contextSize) / 4) - 8
        if all.count > room {
            stats.cut = all.count - room
            all = Array(all.prefix(4)) + Array(all.suffix(room - 4))
            saveAt = [:]   // no reuse for a cut prompt: its start isn't the usual one
        }

        // Start from the most that's already been read.
        let memory = llama_get_memory(context)
        var position = 0
        let common = zip(live, all).prefix { $0 == $1 }.count
        if !live.isEmpty, common == live.count, common < all.count {
            position = common                                   // the model holds a start of this prompt as it is
            stats.restoredFrom = "memory"
        } else if canTruncate, common > 0, llama_memory_seq_rm(memory, 0, llama_pos(min(common, all.count - 1)), -1) {
            position = min(common, all.count - 1)
            live = Array(all.prefix(position))
            stats.restoredFrom = "memory"
        } else {
            llama_memory_clear(memory, true)
            live = []
            if let last = lastState, last.tokens.count < all.count, Array(all.prefix(last.tokens.count)) == last.tokens,
               restore(last.data) {
                position = last.tokens.count
                stats.restoredFrom = "memory"
            } else if let snapshots, let found = snapshots.load(into: context, identity: identity, matching: all) {
                position = found
                stats.restoredFrom = "disk"
            } else {
                llama_memory_clear(memory, true)
            }
            live = Array(all.prefix(position))
        }
        stats.reused = position

        // Read the rest, stopping at each point worth saving.
        let points = saveAt.keys.filter { $0 > position }.sorted()
        while position < all.count {
            var end = min(position + 2048, all.count)
            if let point = points.first(where: { $0 > position && $0 < end }) { end = point }
            if stop() { throw WorkerError.failed("stopped") }
            try decode(Array(all[position..<end]))
            live += all[position..<end]
            position = end
            if let mark = saveAt[position] { save(at: position, mark: mark) }
        }
        stats.promptSeconds = Date().timeIntervalSince(started)

        // The answer.
        let generating = Date()
        let sampler = try makeSampler(sampling, vocab: vocab)
        defer { llama_sampler_free(sampler) }
        let limit = min(sampling.maxTokens ?? Int.max, Int(settings.contextSize) - live.count - 1)
        var bytes: [UInt8] = []
        var piece = [CChar](repeating: 0, count: 256)
        var count = 0
        while count < limit {
            if count % 16 == 0, stop() { break }
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            let length = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, false)
            if length > 0 { bytes += piece.prefix(Int(length)).map { UInt8(bitPattern: $0) } }
            count += 1
            guard llama_decode(context, llama_batch_get_one(&token, 1)) == 0 else { break }   // context full
            live.append(token)
        }
        stats.generated = count
        stats.generateSeconds = Date().timeIntervalSince(generating)
        return (String(decoding: bytes, as: UTF8.self), stats)
    }

    /// Saves the model's state at a point worth coming back to: the history's end in memory (the next step reads
    /// from there), the tools' and the rules' ends on disk (every later command with them does).
    private func save(at position: Int, mark: AgentChat.Mark) {
        guard let context else { return }
        let tokens = Array(live.prefix(position))
        switch mark {
        case .history:
            if settings.keepLastInMemory {
                let size = llama_state_seq_get_size(context, 0)
                var data = [UInt8](repeating: 0, count: size)
                if llama_state_seq_get_data(context, &data, size, 0) == size { lastState = (tokens, data) }
            } else {
                snapshots?.save(from: context, identity: identity, tokens: tokens, keep: false)
            }
        case .tools, .stable:
            snapshots?.save(from: context, identity: identity, tokens: tokens, keep: true)
        }
    }

    /// Where each token's text ends, in UTF-8 bytes from the start (special tokens as their text).
    private func byteEnds(_ tokens: [llama_token]) -> [Int] {
        var ends: [Int] = []
        ends.reserveCapacity(tokens.count)
        var total = 0
        var buffer = [CChar](repeating: 0, count: 256)
        for token in tokens {
            let length = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
            total += max(0, Int(length))
            ends.append(total)
        }
        return ends
    }

    private func restore(_ data: [UInt8]) -> Bool {
        guard let context else { return false }
        return data.withUnsafeBufferPointer { llama_state_seq_set_data(context, $0.baseAddress, $0.count, 0) } > 0
    }

    private func decode(_ batch: [llama_token]) throws {
        guard let context else { return }
        var batch = batch
        let status = batch.withUnsafeMutableBufferPointer {
            llama_decode(context, llama_batch_get_one($0.baseAddress, Int32($0.count)))
        }
        guard status == 0 else { throw WorkerError.failed("llama_decode failed (\(status)) on the prompt") }
    }

    /// Greedy at temperature 0; otherwise Ollama's defaults (top_k 40, top_p 0.9) with the temperature asked for.
    private func makeSampler(_ sampling: Sampling, vocab: OpaquePointer) throws -> UnsafeMutablePointer<llama_sampler> {
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        if let grammar = sampling.grammar {
            guard let constrained = llama_sampler_init_grammar(vocab, grammar, "root") else {
                llama_sampler_free(chain)
                throw WorkerError.failed("the grammar didn't parse")
            }
            llama_sampler_chain_add(chain, constrained)
        }
        if sampling.temperature <= 0 {
            llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(40))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.9, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(sampling.temperature)))
            llama_sampler_chain_add(chain, llama_sampler_init_dist(sampling.seed))
        }
        return chain
    }

    func tokens(_ text: String) throws -> [llama_token] {
        let capacity = Int32(text.utf8.count) + 16
        var out = [llama_token](repeating: 0, count: Int(capacity))
        let made = llama_tokenize(vocab, text, Int32(text.utf8.count), &out, capacity, false, true)
        guard made >= 0 else { throw WorkerError.failed("couldn't tokenize the prompt") }
        return Array(out.prefix(Int(made)))
    }

    /// The answer constrained to `{"field": one of options}` (Ollama's `format` with an enum), as a grammar.
    public static func choiceGrammar(field: String, options: [String]) -> String {
        func literal(_ text: String) -> String {
            let json = AgentChat.goJSON(text, escapeHTML: false)          // "…" with JSON escapes
            return "\"" + json.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let values = options.map(literal).joined(separator: " | ")
        return """
            root ::= "{" ws \(literal(field)) ws ":" ws ( \(values) ) ws "}"
            ws ::= | " " | "\\n" [ ]{0,4}
            """
    }
}

/// Saved model states on disk, one file each, named for the model and the tokens they hold
/// (`identity-count-hash.state`, or `.step` for a step's history). Loading one replaces whatever the model held.
final class Snapshots {
    let folder: URL
    let budget: Int64

    init(folder: URL, budget: Int64) {
        self.folder = folder
        self.budget = budget
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func name(identity: String, tokens: ArraySlice<llama_token>) -> String {
        // FNV-1a over the tokens: the same prompt start always has the same name.
        var hash: UInt64 = 0xcbf29ce484222325
        for token in tokens {
            hash ^= UInt64(UInt32(bitPattern: token))
            hash = hash &* 0x100000001b3
        }
        return "\(identity)-\(tokens.count)-\(String(hash, radix: 16))"
    }

    /// Loads the longest saved state that's a start of `tokens`; returns how many tokens it holds.
    func load(into context: OpaquePointer, identity: String, matching tokens: [llama_token]) -> Int? {
        var saved: [(url: URL, count: Int, hash: String)] = []
        for url in files() where url.lastPathComponent.hasPrefix(identity + "-")
            && (url.pathExtension == "state" || url.pathExtension == "step") {
            let parts = url.deletingPathExtension().lastPathComponent.dropFirst(identity.count + 1).split(separator: "-")
            guard parts.count == 2, let count = Int(parts[0]), count > 0, count < tokens.count else { continue }
            saved.append((url, count, String(parts[1])))
        }
        for entry in saved.sorted(by: { $0.count > $1.count }) {
            guard name(identity: identity, tokens: tokens.prefix(entry.count)).hasSuffix("-" + entry.hash) else { continue }
            var stored = [llama_token](repeating: 0, count: entry.count + 8)
            var count = 0
            let read = llama_state_seq_load_file(context, entry.url.path, 0, &stored, stored.count, &count)
            if read > 0, count == entry.count, Array(stored.prefix(count)) == Array(tokens.prefix(count)) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: entry.url.path)
                return count
            }
            llama_memory_clear(llama_get_memory(context), true)
            try? FileManager.default.removeItem(at: entry.url)          // unreadable or not what its name says
        }
        return nil
    }

    /// Saves the model's state after `tokens`. `keep`: the rules (worth keeping); else a step's history, which
    /// replaces the one before it.
    func save(from context: OpaquePointer, identity: String, tokens: [llama_token], keep: Bool) {
        let url = folder.appendingPathComponent(name(identity: identity, tokens: tokens[...]))
            .appendingPathExtension(keep ? "state" : "step")
        guard !FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return
        }
        let partial = url.appendingPathExtension("partial")
        guard llama_state_seq_save_file(context, partial.path, 0, tokens, tokens.count) > 0 else {
            try? FileManager.default.removeItem(at: partial)
            return
        }
        if !keep {
            for old in files() where old.lastPathComponent.hasPrefix(identity) && old.pathExtension == "step" {
                try? FileManager.default.removeItem(at: old)
            }
        }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.moveItem(at: partial, to: url)
        prune()
    }

    func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys:
            [.fileSizeKey, .contentModificationDateKey])) ?? []
    }

    /// The oldest-used files out until the rest fit the budget.
    func prune() {
        let entries = files().compactMap { url -> (URL, Int64, Date)? in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, Int64(values?.fileSize ?? 0), values?.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 > $1.2 }
        var total: Int64 = 0
        for (url, size, _) in entries {
            total += size
            if total > budget { try? FileManager.default.removeItem(at: url) }
        }
    }
}
