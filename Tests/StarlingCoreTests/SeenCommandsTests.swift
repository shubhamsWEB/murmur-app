import Testing
@testable import StarlingCore

@Suite struct SeenCommandsTests {
    @Test func aCommandDeliveredAgainIsNotTakenTwice() {
        var seen = SeenCommands()
        let taken = ["c_000000000001", "c_000000000002", "c_000000000001", "c_000000000002"].map { seen.take($0) }
        #expect(taken == [true, true, false, false])  // the last two: a resent envelope
        #expect(seen.repeats == 2)
    }

    @Test func aNewSessionNumbersFromOneAgain() {
        var seen = SeenCommands()
        let first = seen.take("c_000000000001")
        seen.reset()
        let again = seen.take("c_000000000001")
        #expect(first && again)
    }

    @Test func memoryIsBoundedOldestFirst() {
        var seen = SeenCommands(capacity: 2)
        let taken = ["a", "b", "c", "c", "b", "a"].map { seen.take($0) }
        // "a" was forgotten when "c" came in: the oldest id left the window.
        #expect(taken == [true, true, true, false, false, true])
    }
}
