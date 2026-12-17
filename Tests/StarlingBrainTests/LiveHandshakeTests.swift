// Murmur: what Live mode says when the realtime WebSocket's handshake is refused (URLSessionLiveWs.waitOpen).

import Foundation
import XCTest
@testable import StarlingBrain

final class LiveHandshakeTests: XCTestCase {
    struct Failed: Error {}

    func testEachRefusalSaysWhatToDo() {
        let host = "api.openai.com"
        XCTAssertEqual(URLSessionLiveWs.refusal(host, 401, Failed()),
                       "api.openai.com didn't accept the key (HTTP 401). Check it, or make a new one.")
        XCTAssertTrue(URLSessionLiveWs.refusal(host, 403, Failed()).contains("HTTP 403"))
        XCTAssertTrue(URLSessionLiveWs.refusal(host, 404, Failed()).contains("doesn't offer this realtime model"))
        XCTAssertTrue(URLSessionLiveWs.refusal(host, 429, Failed()).contains("out of credit"))
        XCTAssertEqual(URLSessionLiveWs.refusal(host, 500, Failed()), "api.openai.com refused the connection (HTTP 500).")
        XCTAssertTrue(URLSessionLiveWs.refusal(host, nil, Failed()).hasPrefix("Couldn't connect to api.openai.com: "))
        // No refusal names the key itself.
        for code in [401, 403, 404, 429, 500] {
            XCTAssertFalse(URLSessionLiveWs.refusal(host, code, Failed()).contains("sk-"))
        }
    }

    /// A server that accepts the WebSocket and never answers pings (as OpenAI's doesn't): open at once.
    /// Runs when MURMUR_WS_TEST_PORT names such a server (the test scripts start one).
    func testAnAcceptedSocketOpensWithoutAPing() async throws {
        guard let port = ProcessInfo.processInfo.environment["MURMUR_WS_TEST_PORT"] else {
            throw XCTSkip("no local WebSocket server")
        }
        let ws = try URLSessionLiveWs(LiveWsRequest(url: "ws://127.0.0.1:\(port)/realtime", headers: [],
                                                    maxSize: 1 << 20, proxy: nil))
        let t0 = Date()
        do {
            try await ws.waitOpen(5)
        } catch let e as PyException where e.message.contains("not supported by libcurl") {
            throw XCTSkip("this Foundation has no WebSockets (Linux): run on the Mac")
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 2)
        let first = try await ws.recv()
        XCTAssertTrue(first.contains("session.created"), first)
        await ws.close()
    }

    /// A port nobody listens on: the handshake fails at once, with words rather than silence.
    func testARefusedConnectionFailsWithAReason() async throws {
        let ws = try URLSessionLiveWs(LiveWsRequest(url: "ws://127.0.0.1:9/realtime", headers: [], maxSize: 1 << 20,
                                                    proxy: nil))
        do {
            try await ws.waitOpen(5)
            XCTFail("a closed port opened")
        } catch let e as PyException {
            XCTAssertTrue(["ConnectionError", "TimeoutError"].contains(e.typeName), e.typeName)
            XCTAssertTrue(e.message.contains("127.0.0.1"), e.message)
        }
        await ws.close()
    }
}
