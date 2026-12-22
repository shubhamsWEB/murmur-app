import Foundation
import Testing
@testable import AgentKit

/// Murmur Cloud: where its requests (and the sign-in token) go, that meetings and memory never use it, and that every
/// refusal or failure is said in words that say what to do.
struct MurmurCloudTests {
    @Test func sarvamEndpointsGoThroughMurmurCloud() {
        let base = MurmurCloud.base.absoluteString
        #expect(MurmurCloud.sarvam("/speech-to-text").absoluteString == base + "/sarvam/speech-to-text")
        #expect(MurmurCloud.sarvam("/v2/chat/completions").absoluteString == base + "/sarvam/v2/chat/completions")
        #expect(ChatCompletions.cloud.endpoint == MurmurCloud.sarvam("/v2/chat/completions"))
        #expect(ChatCompletions.cloud.keyAccount == MurmurCloud.tokenAccount)
    }

    /// The token only ever goes to https, or to http on this Mac for a local test server.
    @Test func theTokenGoesOnlyToMurmurCloud() {
        #expect(MurmurCloud.resolveBase(nil) == MurmurCloud.production)
        #expect(MurmurCloud.resolveBase("") == MurmurCloud.production)
        #expect(MurmurCloud.resolveBase("https://staging.example.com/").absoluteString == "https://staging.example.com")
        #expect(MurmurCloud.resolveBase("http://127.0.0.1:8787").absoluteString == "http://127.0.0.1:8787")
        #expect(MurmurCloud.resolveBase("http://localhost:8787").absoluteString == "http://localhost:8787")
        for bad in ["http://cloud.usemurmur.live", "http://192.168.1.5:8787", "ftp://example.com", "example.com",
                    "https://user:pass@example.com", "https://example.com?x=1", "javascript:alert(1)"] {
            #expect(MurmurCloud.resolveBase(bad) == MurmurCloud.production, "\(bad)")
        }
        #expect(MurmurCloud.production.scheme == "https")
    }

    @Test func privateWorkNeverUsesMurmurCloud() {
        #expect(!RouterChoice.forPrivateWork.contains(.cloud))
        #expect(RouterChoice.forPrivateWork.contains(.local) && RouterChoice.forPrivateWork.contains(.sarvam))
        #expect(!RouterChoice.cloud.allowedForPrivateWork)
    }

    @Test func meetingNotesMayUseMurmurCloud() {
        #expect(RouterChoice.forMeetings.contains(.cloud) && RouterChoice.forMeetings.contains(.local))
    }

    @Test func everyRefusalSaysWhatToDo() {
        typealias P = MurmurCloud.Problem
        let cases: [(Int, String, P.Kind, String)] = [
            (503, "email_not_set_up", .emailNotSetUp, "can't send sign-in emails yet"),
            (503, "not_set_up", .notAvailable, "isn't available yet"),
            (502, "email_failed", .emailFailed, "couldn't send the email"),
            (429, "too_many_codes", .tooManyCodes, "Wait an hour"),
            (429, "too_many_accounts", .tooManyAccounts, "Try again tomorrow"),
            (400, "throwaway_email", .throwawayEmail, "temporary inboxes"),
            (400, "bad_email", .badEmail, "doesn't look like an email"),
            (400, "bad_device", .updateNeeded, "Update Murmur"),
            (400, "code_wrong", .codeWrong, "isn't right"),
            (400, "code_expired", .codeExpired, "expired"),
            (400, "code_tries", .codeTries, "Too many wrong codes"),
            (403, "too_many_devices", .tooManyDevices, "Sign out of Murmur Cloud on one of them"),
            (403, "device_switching", .deviceSwitching, "two Murmur Cloud accounts"),
            (402, "allowance_used", .allowanceUsed, "used up"),
            (503, "busy", .busy, "today's limit"),
            (401, "signed_out", .signedOut, "signed out"),
        ]
        for (status, code, kind, words) in cases {
            let problem = P.from(status: status, code: code, message: "{\"raw\": true}")
            #expect(problem.kind == kind, "\(code)")
            #expect(problem.message.contains(words), "\(code): \(problem.message)")
            #expect(!problem.message.contains("{") && !problem.brief.contains("{"), "\(code)")
            if problem.fallsBackToThisMac { #expect(problem.brief.count <= 60, "\(code): \(problem.brief)") }
        }
        // By status alone (a proxy or an older server).
        #expect(P.from(status: 401, code: nil, message: nil).kind == .signedOut)
        #expect(P.from(status: 402, code: nil, message: nil).kind == .allowanceUsed)
        #expect(P.from(status: 522, code: nil, message: "<html>").kind == .unreachable)
        // Never JSON or HTML; plain words passed on from Sarvam are kept.
        #expect(P.from(status: 500, code: nil, message: "{\"a\":1}").message == "Murmur Cloud had a problem. Try again in a moment.")
        #expect(P.from(status: 400, code: nil, message: "<html><body>").message.hasPrefix("Murmur Cloud had a problem"))
        #expect(P.from(status: 400, code: nil, message: "Audio is too short").message == "Murmur Cloud: Audio is too short")
        let data = Data(#"{"error":{"code":"signed_out","message":"Sign in to Murmur Cloud again."}}"#.utf8)
        #expect(MurmurCloud.problem(in: data, status: 401).kind == .signedOut)
        #expect(MurmurCloud.message(in: data) == "Sign in to Murmur Cloud again.")
    }

    @Test func offlineAndDownAreTold() {
        #expect(MurmurCloud.Problem.network(URLError(.notConnectedToInternet)).kind == .offline)
        for code in [URLError.Code.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut,
                     .secureConnectionFailed, .serverCertificateUntrusted] {
            #expect(MurmurCloud.Problem.network(URLError(code)).kind == .unreachable)
        }
        #expect(MurmurCloud.Problem.unreachable.message.contains("Can't reach Murmur Cloud"))
    }

    /// The allowance and today's limit fall back to this Mac; a wrong code doesn't.
    @Test func whatFallsBackToThisMac() {
        for kind in ["allowance_used", "busy", "signed_out"] {
            #expect(MurmurCloud.Problem.from(status: 0, code: kind, message: nil).fallsBackToThisMac)
        }
        #expect(MurmurCloud.Problem.offline.fallsBackToThisMac && MurmurCloud.Problem.unreachable.fallsBackToThisMac)
        #expect(!MurmurCloud.Problem.from(status: 400, code: "code_wrong", message: nil).fallsBackToThisMac)
    }

    @Test func murmurCloudErrorsReadAsTheyAre() {
        let used = MurmurCloud.Problem.from(status: 402, code: "allowance_used", message: nil)
        #expect(RouterError.http("Murmur Cloud", 402, used.message).localizedDescription == used.message)
        #expect(RouterError.unreachable("Murmur Cloud").localizedDescription == MurmurCloud.Problem.unreachable.message)
        #expect(RouterError.noKey("Murmur Cloud").localizedDescription.hasPrefix("Sign in to Murmur Cloud"))
        // Never mistaken for a rejected API key (which would stop asking the other providers).
        #expect(!RouterDiagnostics.isKeyProblem(used.message))
        #expect(!RouterDiagnostics.isKeyProblem(MurmurCloud.Problem.signedOut.message))
    }

    @Test func theAllowanceReads() throws {
        let allowance = try #require(MurmurCloud.Allowance(["leftPercent": 64, "usedPaise": 5400, "allowancePaise": 15000,
                                                            "speechMinutes": 12, "requests": 140, "renews": "2027-01-01"]))
        #expect(allowance.summary == "64% of this month's free allowance left · renews 1 Jan")
        #expect(allowance.usage == "12 min of dictation · 140 requests this month")
        let used = try #require(MurmurCloud.Allowance(["leftPercent": 0, "renews": "2027-01-01"]))
        #expect(used.usedUp && used.summary.hasPrefix("This month's free allowance is used up"))
        #expect(MurmurCloud.Allowance(["error": "x"]) == nil)
        // Months are India's: 1 Jan 00:30 IST is still the old year in UTC, and January.
        #expect(MurmurCloud.nextRenewal(after: Date(timeIntervalSince1970: 1_798_743_600)) == "2027-02-01")
    }

    @Test func emailShape() {
        #expect(MurmurCloud.looksLikeEmail("name@example.com") && MurmurCloud.looksLikeEmail(" a.b+c@d.co.in "))
        #expect(!MurmurCloud.looksLikeEmail("name@example") && !MurmurCloud.looksLikeEmail("name example.com"))
        #expect(!MurmurCloud.looksLikeEmail("a b@c.com") && !MurmurCloud.looksLikeEmail(""))
    }

    /// The computer's signature: the server's shape ("m1-" and 64 hex digits), the same every time for one computer,
    /// different for another, and never the hardware id itself.
    @Test func theComputerIsSignedNotNamed() {
        let a = MurmurCloud.machineSignature("2B7C1A3E-0000-4000-8000-ABCDEF012345")
        #expect(a.hasPrefix("m1-") && a.count == 67 && a.dropFirst(3).allSatisfy(\.isHexDigit))
        #expect(a == MurmurCloud.machineSignature("2B7C1A3E-0000-4000-8000-ABCDEF012345"))
        #expect(a != MurmurCloud.machineSignature("2B7C1A3E-0000-4000-8000-ABCDEF012346"))
        #expect(!a.contains("2B7C1A3E"))
        // The same as Windows makes it (its test checks the same value).
        #expect(MurmurCloud.machineSignature("abc") == "m1-b5a675383c48c920c267a2ad8ac6183f81216c8910a83b3c931451b5c79b2916")
        let mine = MurmurCloud.machine
        #expect(mine.hasPrefix("m1-") && mine.count == 67)
        #expect(mine == MurmurCloud.machine)
    }
}
