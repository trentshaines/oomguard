import Darwin
import Foundation

/// Messages from the guard to one Codex tool call, picked up by `oomguard codex-hook`.
///
/// Codex runs that hook before each command, in the background, and after it. The first waits here for
/// a warning, which Codex reads the next time it looks at the running command. The second ends that wait
/// and asks why the command was killed.
public enum CodexNotes {
    enum Kind: String { case warning, reason, waiting }

    static var directory: String { (Config.stateDirectory as NSString).appendingPathComponent("codex") }

    /// Tool call ids come from another process's environment, so only plain names become paths.
    static func path(_ toolCall: String, _ kind: Kind) -> String? {
        let plain = toolCall.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        guard plain, (1...200).contains(toolCall.count) else { return nil }
        return (directory as NSString).appendingPathComponent("\(toolCall).\(kind.rawValue)")
    }

    static func leave(_ message: String, _ kind: Kind, toolCall: String) {
        guard let path = path(toolCall, kind) else { return }
        PrivateFiles.directory(directory)
        try? message.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func take(_ kind: Kind, toolCall: String) -> String? {
        guard let path = path(toolCall, kind), let message = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(atPath: path)
        return message
    }

    /// Whether a hook waits for a warning about this tool call.
    static func isAwaited(_ toolCall: String) -> Bool {
        guard let path = path(toolCall, .waiting), let text = try? String(contentsOfFile: path, encoding: .utf8),
              let hook = Int32(text) else { return false }
        return System.alive(hook)
    }

    // MARK: the hook

    /// Answers a Codex hook, which for `PreToolUse` takes as long as the command runs.
    public static func answer(hookInput: Data) -> String? {
        guard let input = try? JSONSerialization.jsonObject(with: hookInput) as? [String: Any],
              let toolCall = input["tool_use_id"] as? String else { return nil }
        let event = input["hook_event_name"] as? String ?? "PostToolUse"
        guard let message = event == "PreToolUse" ? awaitWarning(toolCall) : finish(toolCall) else { return nil }
        let output = ["hookSpecificOutput": ["hookEventName": event, "additionalContext": message]]
        return (try? JSONSerialization.data(withJSONObject: output)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Codex runs its second hook when the command has ended, not while it is in the background.
    static func finish(_ toolCall: String) -> String? {
        for kind in [Kind.waiting, .warning] { _ = take(kind, toolCall: toolCall) }
        return take(.reason, toolCall: toolCall)
    }

    /// Returns when there is a warning or, with nil, when the command or Codex is gone.
    ///
    /// The second hook says when the command is over. It does not run for one that was denied or
    /// interrupted, so this also gives up on a command not seen for `unseenLimit` seconds. That is long,
    /// because a command may wait for approval, and macOS hides the environment of its own programs.
    static func awaitWarning(
        _ toolCall: String, every interval: Double = 0.25, checkCommandEvery: Double = 30, unseenLimit: Double = 3600,
        isRunning: (String) -> Bool = CodexNotes.isRunning
    ) -> String? {
        leave(String(getpid()), .waiting, toolCall: toolCall)
        defer { _ = take(.waiting, toolCall: toolCall) }
        var checked = Date(), seen = Date()
        while getppid() != 1, isAwaited(toolCall) {
            if let warning = take(.warning, toolCall: toolCall) { return warning }
            if Date().timeIntervalSince(checked) >= checkCommandEvery {
                checked = Date()
                if isRunning(toolCall) { seen = checked }
                if checked.timeIntervalSince(seen) >= unseenLimit { return nil }
            }
            Thread.sleep(forTimeInterval: interval)
        }
        return nil
    }

    static func isRunning(_ toolCall: String) -> Bool {
        System.processes().contains { System.launch($0.pid).toolCall == toolCall }
    }
}
