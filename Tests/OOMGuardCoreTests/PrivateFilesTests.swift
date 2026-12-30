import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

func temporaryDirectory() -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("oomguard-tests-\(UUID().uuidString)")
}

func mode(_ path: String) -> mode_t {
    var info = stat()
    return stat(path, &info) == 0 ? info.st_mode & 0o777 : 0
}

func sample(_ signals: Signals = reading(0)) -> Sample {
    Sample(signals: signals, eta: .infinity, swapinsPerSecond: 0, lag: 1, tight: false)
}

@Suite struct PrivateFilesTests {
    @Test func aLooseUmaskStillGivesOwnerOnlyFiles() {
        let previous = umask(0o022)
        defer { umask(previous) }
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        Recorder(enabled: true, maxMB: 1, directory: directory).record(sample(), top: job())

        #expect(mode(directory) == 0o700)
        #expect(mode(directory + "/samples.tsv") == 0o600)
        #expect(mode(directory + "/events.log") == 0o600)
    }

    @Test func filesOfAnEarlierVersionAreClosedToOthers() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        chmod(directory, 0o755)
        FileManager.default.createFile(atPath: directory + "/events.log", contents: Data("old\n".utf8))
        chmod(directory + "/events.log", 0o644)

        _ = Recorder(enabled: true, maxMB: 1, directory: directory)

        #expect(mode(directory) == 0o700)
        #expect(mode(directory + "/events.log") == 0o600)
    }

    @Test func aSampleLineHoldsTheSizeAndTheGroupButNoCommand() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let secret = Job(pgid: 401, bytes: 52 * GB, processes: 12, leader: "curl",
                         command: "curl -H 'Authorization: Bearer SECRET-TOKEN' example.com", tier: .normal, agent: nil)

        Recorder(enabled: true, maxMB: 1, directory: directory).record(sample(), top: secret)

        let lines = try String(contentsOfFile: directory + "/samples.tsv", encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("\ttop_gb\ttop_pgid"))
        #expect(lines[1].hasSuffix("\t52.0\t401"))
        #expect(!lines[1].contains("SECRET-TOKEN"))
        #expect(!lines[1].contains("curl"))
    }

    @Test func aRestartAddsNoSecondHeader() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        for _ in 1...2 { Recorder(enabled: true, maxMB: 1, directory: directory).record(sample(), top: nil) }

        let text = try String(contentsOfFile: directory + "/samples.tsv", encoding: .utf8)
        #expect(text.components(separatedBy: Recorder.header).count == 2)
        #expect(text.split(separator: "\n").count == 3)
    }

    @Test func aSamplesFileWithOtherColumnsIsSetAside() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let old = "time\tsegments\ttop_command\n2026-01-01T00:00:00\t0.1\tsecret command\n"
        FileManager.default.createFile(atPath: directory + "/samples.tsv", contents: Data(old.utf8))

        Recorder(enabled: true, maxMB: 1, directory: directory).record(sample(), top: nil)

        #expect(try String(contentsOfFile: directory + "/samples.tsv.1", encoding: .utf8) == old)
        let current = try String(contentsOfFile: directory + "/samples.tsv", encoding: .utf8)
        #expect(current.hasPrefix(Recorder.header))
        #expect(!current.contains("secret command"))
    }
}
