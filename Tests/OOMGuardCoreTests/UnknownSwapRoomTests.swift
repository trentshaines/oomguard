import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

/// A reading whose room for swap the guard could not read.
func noRoomReading(_ t: Double) -> Signals {
    var signals = reading(t)
    signals.headroom = nil
    return signals
}

@Suite struct UnknownSwapRoomTests {
    @Test func aFailedReadingGivesNoRoomAndNotAFullDisk() {
        var swap = xsw_usage()
        swap.xsu_avail = 3 * GB

        #expect(System.swapRoom(diskFree: nil, swap: swap) == nil)
        #expect(System.swapRoom(diskFree: 40 * GB, swap: nil) == nil)
        #expect(System.swapRoom(diskFree: 40 * GB, swap: swap) == 43 * GB)
    }

    @Test func anUnknownRoomStartsNoKillAndNoWarning() {
        let outcome = simulate(seconds: 30, noRoomReading)

        #expect(outcome.kills.isEmpty)
        #expect(outcome.warns == 0)
    }

    @Test func theLogSaysOnceThatTheRoomIsUnknownAndOnceThatItIsBack() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var config = Config()
        config.dryRun = true
        config.notifications = false
        let runner = Runner(config: config, directory: directory)

        for second in 0..<3 { runner.noteSwapRoom(noRoomReading(Double(second))) }
        for second in 3..<6 { runner.noteSwapRoom(reading(Double(second))) }

        let lines = try String(contentsOfFile: directory + "/events.log", encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("the room for swap cannot be read; the swap headroom triggers are off until it can"))
        #expect(lines[1].hasSuffix("the room for swap can be read again; the swap headroom triggers are on"))
    }
}
