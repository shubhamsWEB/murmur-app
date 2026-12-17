// Murmur: the assistant's name in what users and models read (the planner and Live prompts, the safety gate's
// reasons, a few errors). Starling's by default, so every recorded fixture reads as before; Murmur sets "Murmur".

import Foundation

public enum STBrand {
    /// The name the texts were written with.
    public static let defaultName = "Starling"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _name: String?

    /// The assistant's name now (process-wide). An empty name goes back to the default.
    public static var name: String {
        get { lock.lock(); defer { lock.unlock() }; return _name ?? defaultName }
        set {
            let n = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            lock.lock()
            _name = n.isEmpty || n == defaultName ? nil : n
            lock.unlock()
        }
    }

    /// `text`, written with the default name, with the name now.
    public static func named(_ text: String) -> String {
        let n = name
        return n == defaultName ? text : text.replacingOccurrences(of: defaultName, with: n)
    }
}
