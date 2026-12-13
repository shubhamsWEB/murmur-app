import Foundation

/// Murmur Agent: the model that runs commands on this machine, in Murmur's own engine (`murmur-engine agent-service`),
/// so commands need no Ollama. Qwen 3.5 4B trained on Murmur's rules and tools (murmur-models), 2.8 GB, the same file
/// Ollama serves as `shubhama664/murmur-agent:v1`. It is fetched from that registry by its SHA-256 (the address is the
/// file's own digest, so it can't change under us) and checked before it gets its name.
public enum AgentModelFiles {
    public static let v1 = ModelFiles.File(
        name: "murmur-agent-v1-Q4_K_M.gguf", bytes: 2_783_446_944,
        sha256: "06950d50b74a25d81a7c7dc31c6117007d83760c83b644b2100dd98f1fb5154b",
        address: URL(string: "https://registry.ollama.ai/v2/shubhama664/murmur-agent/blobs/"
                     + "sha256:06950d50b74a25d81a7c7dc31c6117007d83760c83b644b2100dd98f1fb5154b")!)

    /// The one Murmur uses.
    public static var chosen: ModelFiles.File { v1 }

    /// Where it's kept: with the other models (Application Support/Murmur/Models).
    public static var folder: URL { ModelFiles.installed }

    /// The downloaded model, if it is (only a verified file gets its final name).
    public static func installed() -> URL? {
        let url = folder.appendingPathComponent(chosen.name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The socket the agent service listens on.
    public static var socket: URL { AppPaths.applicationSupport.appendingPathComponent("agent.sock") }

    /// Where the model's read prompt starts are saved (the rules, read once instead of every command).
    public static var states: URL { AppPaths.applicationSupport.appendingPathComponent("Agent States") }

    /// Touched while the agent model is in use on a machine with 8 GB or less: the memory service waits to load its
    /// own model until a minute and a half after the last command, so the two never fill a small machine's memory.
    public static var busyMarker: URL { AppPaths.applicationSupport.appendingPathComponent("agent.busy") }

    /// Whether this machine is one where only one of the two models should be loaded at a time.
    public static func isSmallMachine(memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        memory <= 9 << 30
    }

    /// Whether a command used the agent model in the last `seconds` (the marker is recent).
    public static func recentlyBusy(within seconds: TimeInterval = 90) -> Bool {
        guard let values = try? busyMarker.resourceValues(forKeys: [.contentModificationDateKey]),
              let date = values.contentModificationDate else { return false }
        return Date().timeIntervalSince(date) < seconds
    }
}
