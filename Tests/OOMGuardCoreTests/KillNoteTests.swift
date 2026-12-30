import Foundation
import Testing
@testable import OOMGuardCore

/// A file with one line in it, removed after `body`.
private func withFile(_ body: (String) throws -> Void) throws {
    let path = NSTemporaryDirectory() + "oomguard-note-\(UUID().uuidString)"
    try "kept\n".write(toFile: path, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: path) }
    try body(path)
}

private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

@Test func aNoteGoesToAFileThatIsOpenForWriting() throws {
    try withFile { path in
        let descriptor = open(path, O_WRONLY | O_APPEND)
        defer { close(descriptor) }
        let file = try #require(System.standardErrorFile(getpid(), descriptor: descriptor))
        System.append("note\n", to: file)
        #expect(try text(path) == "kept\nnote\n")
    }
}

@Test func aFileThatIsOnlyOpenForReadingTakesNoNote() throws {
    try withFile { path in
        let descriptor = open(path, O_RDONLY)
        defer { close(descriptor) }
        #expect(System.standardErrorFile(getpid(), descriptor: descriptor) == nil)
    }
}

@Test func aNoteDoesNotFollowAPathToAnotherFile() throws {
    try withFile { path in
        let descriptor = open(path, O_WRONLY | O_APPEND)
        defer { close(descriptor) }
        let file = try #require(System.standardErrorFile(getpid(), descriptor: descriptor))
        let moved = path + ".moved"
        try FileManager.default.moveItem(atPath: path, toPath: moved)
        defer { try? FileManager.default.removeItem(atPath: moved) }
        try "other\n".write(toFile: path, atomically: true, encoding: .utf8)

        System.append("note\n", to: file)

        #expect(try text(path) == "other\n")
        #expect(try text(moved) == "kept\n")
    }
}

@Test func aNoteDoesNotWaitForAPipeAtThePath() throws {
    try withFile { path in
        let descriptor = open(path, O_WRONLY | O_APPEND)
        defer { close(descriptor) }
        let file = try #require(System.standardErrorFile(getpid(), descriptor: descriptor))
        try FileManager.default.removeItem(atPath: path)
        #expect(mkfifo(path, 0o600) == 0)
        // A reader lets an open that waits return, so a failure does not leave a thread behind.
        defer { close(open(path, O_RDONLY | O_NONBLOCK)) }

        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            System.append("note\n", to: file)
            returned.signal()
        }
        #expect(returned.wait(timeout: .now() + 5) == .success)
    }
}

@Test func theCommandInANoteIsOnOneLine() {
    let split = Job(pgid: 401, bytes: 52 * GB, processes: 12, leader: "python3",
                    command: "python3 -c 'pass'\n[oomguard] a second line", tier: .normal, agent: nil)
    var config = Config()
    config.recorderEnabled = false
    let message = Runner(config: config, directory: temporaryDirectory()).killMessage(split, reasons: "agent job over 2.0GB")
    #expect(!message.contains("\n"))
    #expect(message.contains("python3 -c 'pass' [oomguard] a second line"))
}
