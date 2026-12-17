// Port of starling/live/fake.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): scripted live backend for tests and offline benches (no network).
//
// It behaves like a realtime model from the outside: it listens to the audio it is sent (energy VAD), and when an
// utterance ends (`silence_ms` of quiet after speech) it waits `think_s` and calls the next scripted tool. Everything
// around it is real: audio path, frame pacing, tools, AX resolver, safety gate, client execution. Use it to measure
// Starling's own overhead; model latency must come from a real backend.
//
// Spec: `fake:fixture` (the FixtureApp request: search for Jev, then open the second result) or `fake:<anything>`
// with a script passed in code.

import Foundation
import StarlingCore

/// Module-level names of starling/live/fake.py.
public enum STLiveFake {
    /// FIXTURE_SCRIPT
    public static let fixtureScript: [[(String, PyValue)]] = [
        [("act", ["lines": [#"click @"search field""#, #"type "Jev""#, "press enter"]])],
        [("act", ["lines": [#"click @"second result""#]]), ("check", ["question": "Is the second result opened?"])],
    ]

    /// `create(model, config, silence_ms=300)`
    public static func create(_ model: String, silenceMs: Int = 300) -> FakeLiveBackend {
        FakeLiveBackend(model.isEmpty ? "fixture" : model, silenceMs: silenceMs)
    }
}

public final class FakeLiveBackend: LiveBackend, @unchecked Sendable {
    public let model: String
    public let name: String
    public let script: [[(String, PyValue)]]
    public let silenceS: Double
    public let thinkS: Double
    public let audioRate = 24_000
    public let prefersCrops = false

    private let lock = NSLock()
    private var queue: [LiveEvent] = []
    private var waiter: CheckedContinuation<LiveEvent, Never>?
    private var _maxFps = 1.0
    private var _framesSent = 0
    private var _results: [(String, PyValue)] = []
    private var _system = ""
    private var _tools: [String] = []
    private var speaking = false
    private var quietS = 0.0
    private var utterance = 0
    private var calls = 0

    public init(_ model: String = "fixture", script: [[(String, PyValue)]]? = nil, silenceMs: Int = 300,
                thinkS: Double = 0.0)
    {
        self.model = model.isEmpty ? "fixture" : model
        self.name = "fake:\(self.model)"
        self.script = script ?? STLiveFake.fixtureScript
        self.silenceS = Double(silenceMs) / 1000
        self.thinkS = thinkS
    }

    private func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    public var maxFps: Double {
        get { locked { _maxFps } }
        set { locked { _maxFps = newValue } }
    }
    public var framesSent: Int { locked { _framesSent } }
    public var reconnects: Int { 0 }
    /// (tool name, result) for every tool result sent back.
    public var results: [(String, PyValue)] { locked { _results } }
    public var system: String { locked { _system } }
    public var tools: [String] { locked { _tools } }

    /// `await backend.q.put(ev)`
    public func put(_ ev: LiveEvent) {
        lock.lock()
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: ev)
        } else {
            queue.append(ev)
            lock.unlock()
        }
    }

    /// What is queued and not yet read by `events()`.
    public func drain() -> [LiveEvent] {
        locked {
            let q = queue
            queue = []
            return q
        }
    }

    private func get() async -> LiveEvent {
        await withCheckedContinuation { (c: CheckedContinuation<LiveEvent, Never>) in
            lock.lock()
            if !queue.isEmpty {
                let ev = queue.removeFirst()
                lock.unlock()
                c.resume(returning: ev)
            } else {
                waiter = c
                lock.unlock()
            }
        }
    }

    public func connect(_ system: String, _ tools: [ToolSpec]) async throws {
        locked {
            _system = system
            _tools = tools.map(\.name)
        }
    }

    public func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws {
        let dur = Double(pcm.count) / 2 / Double(rate)
        let isVoiced = STLiveAgent.voiced(pcm)
        let (events, respond): ([LiveEvent], [(String, PyValue)]?) = locked {
            if isVoiced {
                let start = !speaking
                speaking = true
                quietS = 0
                return (start ? [LiveEvent("activity", active: true)] : [], nil)
            }
            if !speaking { return ([], nil) }
            quietS += dur
            guard quietS >= silenceS else { return ([], nil) }
            speaking = false
            let events = [LiveEvent("activity", active: false),
                          LiveEvent("transcript_in", text: "(utterance \(utterance + 1))", final: true)]
            let respond = utterance < script.count ? script[utterance] : nil
            utterance += 1
            return (events, respond)
        }
        for ev in events { put(ev) }
        if let respond {
            Task {
                if self.thinkS > 0 { await STLiveAsync.sleep(self.thinkS) }
                for (name, args) in respond {
                    let n = self.locked { self.calls += 1; return self.calls }
                    self.put(LiveEvent("tool_call", callId: "call_\(n)", name: name, args: args))
                }
                self.put(LiveEvent("turn_complete"))
            }
        }
    }

    public func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool {
        locked { _framesSent += 1 }
        return true
    }

    public func sendText(_ text: String) async throws {
        put(LiveEvent("transcript_out", text: "ok"))
        put(LiveEvent("turn_complete"))
    }

    public func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws {
        locked { _results.append((name, result)) }
        put(LiveEvent("usage", usage: Usage()))
    }

    public func events() -> AsyncThrowingStream<LiveEvent, Error> {
        var done = false
        return AsyncThrowingStream(unfolding: {
            if done { return nil }
            let ev = await self.get()
            if ev.kind == "closed" { done = true }
            return ev
        })
    }

    public func close() async throws {
        put(LiveEvent("closed"))
    }
}
