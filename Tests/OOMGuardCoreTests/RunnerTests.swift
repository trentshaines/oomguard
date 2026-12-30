import Foundation
import Testing
@testable import OOMGuardCore

@Test func aSampleFreesWhatItAutoreleases() {
    var config = Config()
    config.dryRun = true
    config.recorderEnabled = false
    config.notifications = false
    weak var leftover: NSObject?
    let runner = Runner(config: config) { signals in
        signals = Signals(time: 0, segments: 0, pages: 0, swapUsed: 0, headroom: 100 << 30, ram: 16 << 30)
        let object = NSObject()
        leftover = object
        _ = Unmanaged.passRetained(object).autorelease()
    }
    // An outer pool keeps the object alive unless the sample drains its own.
    autoreleasepool {
        runner.sample()
        #expect(leftover == nil)
    }
}

@Test func aMessageCannotPressKeysInTheAgentsPane() {
    #expect(Runner.typeable("python -c 'a\nb\r\nc\td' \u{1B}[A \u{03} é 日本") == "python -c 'a b c d'  [A   é 日本")
}

@Test func oneMessageTellsTheAgentAboutLowMemoryAndAboutALimit() {
    var config = Config()
    config.recorderEnabled = false
    let owned = job(gb: 5)
    var runner = Runner(config: config, directory: temporaryDirectory())
    #expect(runner.agentMessage(owned).hasPrefix("[oomguard] This Mac is running low on memory. Manage the job you started or it will be killed."))
    #expect(runner.agentMessage(owned, limit: "agent job over 6GB").contains("Close to a memory limit: agent job over 6GB."))

    config.agentMessage = "{reason}|{size}|{pgid}|{command}"
    runner = Runner(config: config, directory: temporaryDirectory())
    #expect(runner.agentMessage(owned) == "This Mac is running low on memory|5.0GB|401|timeout python3 make_dataset.py")
}
