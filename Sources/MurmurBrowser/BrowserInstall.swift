// Murmur's own browser, got without asking: Chrome for Testing, the build Google publishes for automation, downloaded
// from Google the first time it's needed (and when a newer one is out), checked, unpacked into Murmur's folder and
// run from there. Nobody is asked to install anything, and the browser you use yourself is never touched.
//
// What's checked is that it arrived whole from the right place: the download must be on Google's storage host over
// HTTPS, and its size and MD5 must match what that server said. That guards against a cut-off or mangled download,
// not against Google's own servers serving something else: the Mac build carries no Google signature to check (it's
// signed ad hoc).

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

#if !os(Windows)
public actor BrowserInstaller {
    public struct Settings: Sendable {
        /// Where the versions live (…/Murmur/Browser).
        public var home: URL
        /// Google's list of the last good build of each channel, with where to download it.
        public var list: URL
        /// "mac-arm64", "mac-x64", "linux64"…
        public var platform: String
        /// How often to look for a newer one.
        public var checkEvery: TimeInterval
        /// The one host a build may be downloaded from, and its checksum must come with it. Nil in tests, which
        /// serve a made-up build from this machine.
        public var downloadHost: String? = "storage.googleapis.com"

        public init(home: URL, list: URL = URL(string: "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json")!,
                    platform: String = BrowserInstaller.thisPlatform, checkEvery: TimeInterval = 24 * 3600,
                    downloadHost: String? = "storage.googleapis.com") {
            self.home = home
            self.list = list
            self.platform = platform
            self.checkEvery = checkEvery
            self.downloadHost = downloadHost
        }
    }

    public enum Problem: Error, LocalizedError, Equatable {
        case offline(String)
        case noBuild(String)
        case badDownload(String)
        case unpack(String)

        public var errorDescription: String? {
            switch self {
            case .offline(let why): return "Murmur couldn’t download its browser (\(why)). It’ll try again when it’s next needed."
            case .noBuild(let platform): return "There’s no build of Murmur’s browser for this computer (\(platform))."
            case .badDownload(let why): return "The download of Murmur’s browser didn’t arrive whole (\(why)). It’ll try again."
            case .unpack(let why): return "Murmur’s browser couldn’t be unpacked (\(why))."
            }
        }
    }

    public struct Installed: Sendable, Equatable {
        public let version: String
        public let executable: String
    }

    public static var thisPlatform: String {
        #if os(macOS)
        #if arch(arm64)
        return "mac-arm64"
        #else
        return "mac-x64"
        #endif
        #else
        #if arch(arm64)
        return "linux-arm64"
        #else
        return "linux64"
        #endif
        #endif
    }

    private let settings: Settings
    private let log: @Sendable (String) -> Void
    private var installing: Task<Installed, Error>?
    /// How far the download is, 0 to 1, while one is under way.
    public private(set) var downloaded: Double?

    public init(settings: Settings, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.settings = settings
        self.log = log
    }

    public var isInstalling: Bool { installing != nil }

    private var versions: URL { settings.home.appendingPathComponent("versions") }

    // MARK: what's there

    static func numbers(_ version: String) -> [Int] { version.split(separator: ".").map { Int($0) ?? 0 } }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = numbers(a), y = numbers(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The program inside an unpacked build.
    static func executable(in folder: URL, platform: String) -> String? {
        let candidates = [
            "chrome-\(platform)/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
            "chrome-\(platform)/chrome",
        ]
        return candidates.map { folder.appendingPathComponent($0).path }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The newest build that finished installing; nil when there's none yet.
    public nonisolated func installed() -> Installed? {
        let folder = settings.home.appendingPathComponent("versions")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".partial") }
            .sorted { Self.newer($0, than: $1) }
            .lazy.compactMap { name -> Installed? in
                let home = folder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: home.appendingPathComponent(".installed").path),
                      let executable = Self.executable(in: home, platform: self.settings.platform) else { return nil }
                return Installed(version: name, executable: executable)
            }.first
    }

    // MARK: getting it

    /// Where the browser to run is: the one installed, or, the first time, the newest one, installed now.
    public func executable() async throws -> String {
        if let installed = installed() { return installed.executable }
        return try await install(politely: false).executable
    }

    /// Looks for a newer build when it's been a while since the last look, and installs it beside the one in use
    /// (which the next start of the browser then leaves for it). Quiet: a failure is tried again another time, and
    /// nothing is downloaded over a connection marked as costly or in Low Data Mode (that waits for a task to need it).
    public func refresh() async {
        let stamp = settings.home.appendingPathComponent("last-check")
        if installed() != nil, let when = (try? FileManager.default.attributesOfItem(atPath: stamp.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(when) < settings.checkEvery { return }
        do {
            let now = try await install(politely: true)
            log("browser: Murmur's browser is \(now.version)")
        } catch {
            log("browser: couldn't check for Murmur's browser: \(error.localizedDescription)")
        }
    }

    /// Removes the builds older than the newest installed one, and anything half-done. For when the browser isn't running.
    public func cleanUp() {
        guard installing == nil, let keep = installed()?.version else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? [] where name != keep {
            try? FileManager.default.removeItem(at: versions.appendingPathComponent(name))
        }
        try? FileManager.default.removeItem(at: settings.home.appendingPathComponent("downloads"))
    }

    private func install(politely: Bool) async throws -> Installed {
        if let installing { return try await installing.value }
        let task = Task { try await self.installNow(politely: politely) }
        installing = task
        defer {
            installing = nil
            downloaded = nil
        }
        return try await task.value
    }

    private func set(downloaded fraction: Double) { downloaded = fraction }

    private func installNow(politely: Bool) async throws -> Installed {
        let settings = self.settings
        // 1. Which build.
        let listed: Data
        do {
            var request = URLRequest(url: settings.list)
            request.timeoutInterval = 30
            request.cachePolicy = .reloadIgnoringLocalCacheData
            listed = try await Self.fetch(request)
        } catch {
            if let have = installed() { return have }
            throw Problem.offline(Self.why(error))
        }
        guard let root = try? JSONSerialization.jsonObject(with: listed) as? [String: Any],
              let stable = (root["channels"] as? [String: Any])?["Stable"] as? [String: Any],
              let version = stable["version"] as? String, !Self.numbers(version).isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }),
              let builds = (stable["downloads"] as? [String: Any])?["chrome"] as? [[String: Any]] else {
            if let have = installed() { return have }
            throw Problem.badDownload("the list of builds couldn't be read")
        }
        try? FileManager.default.createDirectory(at: settings.home, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: settings.home.appendingPathComponent("last-check").path, contents: Data())
        if let have = installed(), !Self.newer(version, than: have.version) { return have }
        guard let address = builds.first(where: { $0["platform"] as? String == settings.platform })?["url"] as? String,
              let url = URL(string: address) else {
            throw Problem.noBuild(settings.platform)
        }
        if let host = settings.downloadHost {
            guard url.scheme == "https", url.host?.lowercased() == host, url.path.hasPrefix("/chrome-for-testing-public/") else {
                throw Problem.badDownload("the list points somewhere other than Google’s storage")
            }
        }

        // 2. Download.
        let downloads = settings.home.appendingPathComponent("downloads")
        try? FileManager.default.removeItem(at: downloads)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let zip = downloads.appendingPathComponent("\(version).zip")
        log("browser: downloading Murmur's browser \(version) (\(settings.platform))")
        let began = Date()
        let response: HTTPURLResponse
        do {
            response = try await Download.run(url, to: zip, politely: politely) { [weak self] fraction in
                Task { await self?.set(downloaded: fraction) }
            }
        } catch {
            try? FileManager.default.removeItem(at: downloads)
            throw Problem.offline(Self.why(error))
        }
        defer { try? FileManager.default.removeItem(at: downloads) }
        guard response.statusCode == 200 else { throw Problem.badDownload("the server answered \(response.statusCode)") }
        let size = ((try? FileManager.default.attributesOfItem(atPath: zip.path))?[.size] as? NSNumber)?.int64Value ?? 0
        if response.expectedContentLength > 0, size != response.expectedContentLength {
            throw Problem.badDownload("\(size) of \(response.expectedContentLength) bytes")
        }
        guard size > 100 else { throw Problem.badDownload("it's empty") }
        // Google's storage says the file's MD5: the same here, or it didn't arrive as sent.
        let hashes = (response.value(forHTTPHeaderField: "x-goog-hash") ?? "").components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if let wanted = hashes.first(where: { $0.hasPrefix("md5=") })?.dropFirst(4),
           let data = Data(base64Encoded: String(wanted)), let have = Self.md5(of: zip) {
            guard have == data.map({ String(format: "%02x", $0) }).joined() else { throw Problem.badDownload("its checksum is wrong") }
        } else if settings.downloadHost != nil {
            // From Google's storage there is always one: without it the download isn't trusted.
            throw Problem.badDownload("it came without a checksum")
        }
        guard settings.downloadHost == nil || response.url?.host?.lowercased() == settings.downloadHost else {
            throw Problem.badDownload("it was sent on from somewhere else")
        }
        log("browser: downloaded \(size / 1_000_000) MB in \(Int(Date().timeIntervalSince(began))) s")

        // 3. Unpack beside the others, and only then call it installed.
        let partial = versions.appendingPathComponent("\(version).partial")
        let home = versions.appendingPathComponent(version)
        try? FileManager.default.removeItem(at: partial)
        try? FileManager.default.removeItem(at: home)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        #if os(macOS)
        let unpack = ("/usr/bin/ditto", ["-x", "-k", zip.path, partial.path])
        #else
        let unpack = ("/usr/bin/unzip", ["-q", "-o", zip.path, "-d", partial.path])
        #endif
        let (status, said) = await Self.run(unpack.0, unpack.1)
        guard status == 0, Self.executable(in: partial, platform: settings.platform) != nil else {
            try? FileManager.default.removeItem(at: partial)
            throw Problem.unpack(said.isEmpty ? "the archive isn't what was expected" : String(said.prefix(160)))
        }
        #if os(macOS)
        // Murmur's own downloads carry no "from the internet" mark; if one is there all the same, it goes.
        _ = await Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", partial.path])
        #endif
        try FileManager.default.moveItem(at: partial, to: home)
        _ = FileManager.default.createFile(atPath: home.appendingPathComponent(".installed").path, contents: Data(version.utf8))
        guard let executable = Self.executable(in: home, platform: settings.platform) else { throw Problem.unpack("its program is missing") }
        log("browser: installed Murmur's browser \(version)")
        return Installed(version: version, executable: executable)
    }

    // MARK: helpers

    static func why(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed: return "no internet"
            case NSURLErrorTimedOut: return "the download timed out"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed: return "Google’s download server couldn’t be reached"
            default: break
            }
        }
        return error.localizedDescription
    }

    static func fetch(_ request: URLRequest) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error { return continuation.resume(throwing: error) }
                guard let data, (response as? HTTPURLResponse)?.statusCode ?? 200 == 200 else {
                    return continuation.resume(throwing: Problem.badDownload("the server answered \((response as? HTTPURLResponse)?.statusCode ?? 0)"))
                }
                continuation.resume(returning: data)
            }.resume()
        }
    }

    static func md5(of file: URL) -> String? {
        #if canImport(CryptoKit)
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = Insecure.MD5()
        while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/md5sum")
        process.arguments = [file.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: " ").first.map(String.init)
        #endif
    }

    static func run(_ program: String, _ arguments: [String]) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = arguments
                let errors = Pipe()
                process.standardOutput = FileHandle.nullDevice
                process.standardError = errors
                do { try process.run() } catch { return continuation.resume(returning: (-1, error.localizedDescription)) }
                let said = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: (process.terminationStatus, String(decoding: said, as: UTF8.self)))
            }
        }
    }
}

/// One file downloaded to disk, saying how far it is.
private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let target: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var moved: Error?
    private var last = Date.distantPast

    private init(target: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.progress = progress
    }

    static func run(_ url: URL, to target: URL, politely: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        let delegate = Download(target: target, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        #if os(macOS)
        if politely {
            configuration.allowsExpensiveNetworkAccess = false
            configuration.allowsConstrainedNetworkAccess = false
        }
        #endif
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 30 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0, Date().timeIntervalSince(last) > 0.25 else { return }
        last = Date()
        progress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone when this returns: moved now.
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            moved = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let error = error ?? moved { return continuation.resume(throwing: error) }
        guard let response = task.response as? HTTPURLResponse else {
            return continuation.resume(throwing: BrowserInstaller.Problem.badDownload("no answer from the server"))
        }
        progress(1)
        continuation.resume(returning: response)
    }
}
#endif
