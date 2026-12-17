// Input Murmur made itself, so it never counts as the person taking over a running step.
//
// The screen agent's tap knows only its own tag. Murmur's tools post with their own mark (pointer glides, clicks,
// typed text, scrolling), and scripted keys come from System Events or osascript, which tag nothing. Without this,
// Live stopped mid-task the moment one of Murmur's own tools moved the pointer, scrolled a list or typed.
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import StarlingCore

public enum OwnInput {
    /// The mark on events from AgentKit's pointer and keys, its scrolling and VoiceKit's typing ("MURM").
    public static let murmurMark: Int64 = 0x4D55_524D
    /// Programs Murmur's scripts drive to press keys and click; they post the events, not the person.
    public static let scriptHosts: Set<String> = ["System Events", "osascript"]
    /// Whether a point (event coordinates: top-left origin, global) is on one of Murmur's own windows that take
    /// clicks while Live runs (its bar, an answer card). Set by those windows; called on the main thread.
    nonisolated(unsafe) public static var overOwnWindow: ((Double, Double) -> Bool)?

    /// True when Murmur posted `input`, itself or through a script host. `ownPID`: this process; `processName`:
    /// the name of a running process. Esc twice still stops everything whoever posts it (the tap counts Esc apart).
    public static func isOwn(_ input: ObservedInput, ownPID: Int32, processName: (Int32) -> String?) -> Bool {
        if input.isOurs || input.userData == murmurMark { return true }
        // On Murmur's own Live bar or an answer card: the user is using those, not taking over the step.
        if let x = input.x, let y = input.y, overOwnWindow?(x, y) == true { return true }
        guard input.postedBy > 0 else { return false }
        if input.postedBy == ownPID { return true }
        return processName(input.postedBy).map { scriptHosts.contains($0) } ?? false
    }

    #if canImport(Darwin)
    /// This Mac: this process and the names of running processes (remembered, a pid at a time).
    public static func isOwn(_ input: ObservedInput) -> Bool {
        isOwn(input, ownPID: getpid(), processName: name(of:))
    }

    nonisolated(unsafe) private static var names: [Int32: String] = [:]
    private static let lock = NSLock()

    static func name(of pid: Int32) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let known = names[pid] { return known }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let found = String(cString: buffer)
        if names.count > 64 { names.removeAll() }  // pids get reused; keep it small
        names[pid] = found
        return found
    }
    #endif
}
