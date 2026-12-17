// Port of starling/clock.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): the monotonic session clock and the six per-action clocks.
//
// The six clocks for one action (all milliseconds):
//
//   observation   frame captured -> request sent (age of the newest frame the model sees, includes encode time)
//   transport     request sent -> response headers received
//   inference     response headers -> first token of this command's line (for the first command of a turn this is
//                 time to first token)
//   dispatch      line complete -> OS event posted (or mapped, in dry-run); includes the safety gate and any risk decision
//   app_response  event posted -> first changed frame after it (screen reacted)
//   feedback      that changed frame -> next planner request that includes it
//
// `line_ms` (first token of the line -> newline) is also recorded because it shows how long the model took to write the
// command itself.

import Foundation
import StarlingCore

/// Module-level names of starling/clock.py.
public enum STClock {
    /// CLOCKS
    public static let clocks = ["observation", "transport", "inference", "dispatch", "app_response", "feedback"]

    /// `time.monotonic()`
    public static func monotonic() -> Double { ProcessInfo.processInfo.systemUptime }

    /// `time.time()`
    public static func time() -> Double { Date().timeIntervalSince1970 }

    /// `ms(a, b)`: milliseconds from a to b, one decimal; nil when either is missing.
    public static func ms(_ a: Double?, _ b: Double?) -> Double? {
        guard let a, let b else { return nil }
        return STPy.round((b - a) * 1000.0, 1)
    }
}

/// Seconds since session start on the monotonic clock. Open, as tests replace `now()` (a coarse clock).
open class SessionClock: @unchecked Sendable {
    public let t0Mono: Double
    public let t0Wall: Double
    private let monotonic: @Sendable () -> Double

    public init(monotonic: @escaping @Sendable () -> Double = { STClock.monotonic() },
                wall: @escaping @Sendable () -> Double = { STClock.time() })
    {
        self.monotonic = monotonic
        t0Mono = monotonic()
        t0Wall = wall()
    }

    open func now() -> Double { monotonic() - t0Mono }

    public func fromMono(_ mono: Double) -> Double { mono - t0Mono }

    public func wall(_ t: Double) -> Double { t0Wall + t }
}

/// Session-clock marks (seconds) for one command. Derived ms via `clocks()`. A class: the loop fills marks in as they
/// happen, on the same object it logged.
public final class ActionTiming: @unchecked Sendable {
    public var turn: Int
    public var index: Int
    public var command: String
    public var frameT: Double?
    public var requestT: Double?
    public var headersT: Double?
    public var lineStartT: Double?
    public var lineDoneT: Double?
    public var dispatchedT: Double?
    public var appResponseT: Double?
    public var feedbackT: Double?
    public var extra: STPyDict

    public init(turn: Int, index: Int, command: String, frameT: Double? = nil, requestT: Double? = nil,
                headersT: Double? = nil, lineStartT: Double? = nil, lineDoneT: Double? = nil,
                dispatchedT: Double? = nil, appResponseT: Double? = nil, feedbackT: Double? = nil,
                extra: STPyDict = STPyDict())
    {
        self.turn = turn
        self.index = index
        self.command = command
        self.frameT = frameT
        self.requestT = requestT
        self.headersT = headersT
        self.lineStartT = lineStartT
        self.lineDoneT = lineDoneT
        self.dispatchedT = dispatchedT
        self.appResponseT = appResponseT
        self.feedbackT = feedbackT
        self.extra = extra
    }

    /// The clock names `clocks()` gives, in order.
    public static let clockNames = ["observation", "transport", "inference", "dispatch", "app_response", "feedback",
                                    "line", "total"]

    /// `clocks()`: ms per clock (nil where a mark is missing).
    public func clocks() -> [String: Double?] {
        Dictionary(uniqueKeysWithValues: clockList())
    }

    /// `clocks()` in its order.
    public func clockList() -> [(String, Double?)] {
        let headers = headersT ?? requestT
        return [
            ("observation", STClock.ms(frameT, requestT)),
            ("transport", STClock.ms(requestT, headersT)),
            ("inference", STClock.ms(headers, lineStartT)),
            ("dispatch", STClock.ms(lineDoneT, dispatchedT)),
            ("app_response", STClock.ms(dispatchedT, appResponseT)),
            ("feedback", STClock.ms(appResponseT, feedbackT)),
            ("line", STClock.ms(lineStartT, lineDoneT)),
            ("total", STClock.ms(frameT, dispatchedT)),
        ]
    }

    /// `format()`: "obs=12 net=80 inf=300 line=40 disp=5 app=- fb=- total=437 ms".
    public func format() -> String {
        let c = clocks()
        func f(_ name: String, _ short: String) -> String {
            guard let v = c[name] ?? nil else { return "\(short)=-" }
            return "\(short)=\(STPy.formatFixed(v, 0))"
        }
        return [
            f("observation", "obs"), f("transport", "net"), f("inference", "inf"), f("line", "line"),
            f("dispatch", "disp"), f("app_response", "app"), f("feedback", "fb"), f("total", "total"),
        ].joined(separator: " ") + " ms"
    }

    /// `to_dict()`: the fields (Python names, in order) and `clocks`.
    public func toDict() -> STPyDict {
        func num(_ v: Double?) -> STPyJSON { v.map { .float($0) } ?? .null }
        var d = STPyDict()
        d["turn"] = .int(turn)
        d["index"] = .int(index)
        d["command"] = .string(command)
        d["frame_t"] = num(frameT)
        d["request_t"] = num(requestT)
        d["headers_t"] = num(headersT)
        d["line_start_t"] = num(lineStartT)
        d["line_done_t"] = num(lineDoneT)
        d["dispatched_t"] = num(dispatchedT)
        d["app_response_t"] = num(appResponseT)
        d["feedback_t"] = num(feedbackT)
        d["extra"] = .object(extra)
        d["clocks"] = .object(STPyDict(clockList().map { ($0.0, num($0.1)) }))
        return d
    }
}
