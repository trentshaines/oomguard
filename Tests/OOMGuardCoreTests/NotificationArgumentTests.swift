import Testing
@testable import OOMGuardCore

@Suite struct NotificationArgumentTests {
    @Test func aQuoteAndABackslashStayOutOfTheScript() {
        let plain = Runner.notification("Killed python3 train.py (52.0GB).")
        let hostile = Runner.notification(#"Killed x" & do shell script "id" \ (52.0GB)."#)

        #expect(hostile.dropLast() == plain.dropLast())
        #expect(hostile.last == #"Killed x" & do shell script "id" \ (52.0GB)."#)
        #expect(hostile[hostile.count - 2] == "--")
        #expect(!hostile.dropLast().contains { $0.contains("do shell script") })
    }
}
