// A Chromium started by Murmur and spoken to over its debugging pipe: the browser reads commands from file
// descriptor 3 and writes answers and events to 4, each a JSON message ended by a zero byte. A pipe, not a port: a
// debugging port on localhost is open to every program on the Mac, and whoever connects to it has the sessions of
// every site signed in to in this profile.
//
// Foundation only: the same code drives a Chromium on Linux in the tests.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum BrowserFailure: Error, LocalizedError, Equatable {
    /// The browser didn't start, or its pipe couldn't be made.
    case launch(String)
    /// The browser has gone (it quit, crashed, or was closed).
    case gone
    /// No answer in time.
    case timeout(String)
    /// The browser answered with an error.
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .launch(let why): return "Murmur's browser didn't start: \(why)"
        case .gone: return "Murmur's browser isn't running any more."
        case .timeout(let what): return "Murmur's browser took too long (\(what))."
        case .refused(let why): return why
        }
    }
}

#if !os(Windows)
/// The browser's process and the two ends of its pipe.
final class BrowserPipe: @unchecked Sendable {
    let pid: pid_t
    private let toBrowser: Int32
    private let fromBrowser: Int32
    private let writing = NSLock()
    private var closed = false

    /// Starts `executable` with `arguments` and the debugging pipe on its descriptors 3 and 4. Its own output goes
    /// nowhere (Chromium is chatty on stderr), unless `logFile` is given.
    init(executable: String, arguments: [String], environment: [String: String]? = nil, logFile: String? = nil) throws {
        var down: [Int32] = [0, 0], up: [Int32] = [0, 0]
        guard pipe(&down) == 0 else { throw BrowserFailure.launch("no pipe (\(errno))") }
        guard pipe(&up) == 0 else {
            close(down[0]); close(down[1])
            throw BrowserFailure.launch("no pipe (\(errno))")
        }
        // The ends are moved well above 4, so putting them on 3 and 4 in the child can't collide with themselves,
        // and marked close-on-exec, so the child keeps only the two it's given.
        func lifted(_ fd: Int32) -> Int32 {
            let high = fcntl(fd, F_DUPFD_CLOEXEC, 20)
            close(fd)
            return high
        }
        let childReads = lifted(down[0]), parentWrites = lifted(down[1])
        let parentReads = lifted(up[0]), childWrites = lifted(up[1])
        defer { close(childReads); close(childWrites) }
        guard childReads >= 0, parentWrites >= 0, parentReads >= 0, childWrites >= 0 else {
            for fd in [parentWrites, parentReads] where fd >= 0 { close(fd) }
            throw BrowserFailure.launch("no pipe (\(errno))")
        }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        let out = logFile ?? "/dev/null"
        posix_spawn_file_actions_addopen(&actions, 1, out, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, out, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, childReads, 3)
        posix_spawn_file_actions_adddup2(&actions, childWrites, 4)

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        let variables = environment ?? ProcessInfo.processInfo.environment
        let envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in envp { free(pointer) } }

        var child: pid_t = 0
        let status = posix_spawn(&child, executable, &actions, nil, argv, envp)
        guard status == 0 else {
            close(parentWrites); close(parentReads)
            throw BrowserFailure.launch("\(String(cString: strerror(status))) (\(executable))")
        }
        pid = child
        toBrowser = parentWrites
        fromBrowser = parentReads
        // A browser that's gone mustn't take Murmur with it on the next write.
        signal(SIGPIPE, SIG_IGN)
    }

    /// Sends one message. False when the browser is gone.
    @discardableResult
    func send(_ message: Data) -> Bool {
        writing.lock()
        defer { writing.unlock() }
        guard !closed else { return false }
        var bytes = [UInt8](message)
        bytes.append(0)
        var sent = 0
        while sent < bytes.count {
            let wrote = bytes[sent...].withUnsafeBytes { write(toBrowser, $0.baseAddress, $0.count) }
            if wrote < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return false
            }
            sent += wrote
        }
        return true
    }

    /// Reads messages until the browser closes its end, on the calling thread. `each` gets one message at a time.
    func readAll(_ each: (Data) -> Void) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let got = read(fromBrowser, &buffer, buffer.count)
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return }
            pending.append(contentsOf: buffer[0..<got])
            while let end = pending.firstIndex(of: 0) {
                let message = pending.subdata(in: pending.startIndex..<end)
                pending.removeSubrange(pending.startIndex...end)
                if !message.isEmpty { each(message) }
            }
        }
    }

    /// Whether the process is still there.
    var isRunning: Bool {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        return result == 0
    }

    /// Closes Murmur's ends of the pipe (the browser exits when its command end closes) and, after `grace`
    /// seconds, makes sure of it.
    func shutDown(grace: Double = 4) {
        writing.lock()
        let already = closed
        closed = true
        writing.unlock()
        guard !already else { return }
        close(toBrowser)
        let deadline = Date().addingTimeInterval(grace)
        var status: Int32 = 0
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) != 0 { break }
            usleep(50_000)
        }
        if waitpid(pid, &status, WNOHANG) == 0 {
            kill(pid, SIGTERM)
            let hard = Date().addingTimeInterval(2)
            while Date() < hard, waitpid(pid, &status, WNOHANG) == 0 { usleep(50_000) }
            if waitpid(pid, &status, WNOHANG) == 0 {
                kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
        }
        close(fromBrowser)
    }
}
#endif
