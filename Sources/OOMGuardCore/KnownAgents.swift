/// What oomguard knows about each coding agent. Supporting another one is a line here; everything
/// else, from finding its jobs to messaging it, is the same for all of them.
struct KnownAgent {
    /// The name of its program or script; see `AgentNames`.
    let name: String
    /// Variables it sets for the commands it runs. They identify a command that has lost its agent.
    var marks: [String] = []
    /// The variable that holds the id of the tool call a command belongs to. For an agent that does
    /// not show the command's standard error, `CodexNotes` keeps messages under this id.
    var toolCall: String?
    /// It takes a killed shell for the end of its command, so it can be freed from waiting to read a
    /// warning. Only for agents seen to do so: opencode 1.19.6 waits forever.
    var detachable = false

    static let all = [
        KnownAgent(name: "claude", marks: ["CLAUDECODE"], detachable: true),
        KnownAgent(name: "codex", marks: ["CODEX_THREAD_ID", "CODEX_SANDBOX"], toolCall: "CODEX_TOOL_CALL_ID"),
    ] + ["opencode", "gemini", "antigravity", "copilot", "cursor-agent", "openclaw", "hermes", "amp", "goose", "aider",
         "cline", "crush", "droid", "kilo", "kiro-cli", "qwen", "auggie"].map { KnownAgent(name: $0) }

    static let marks = Set(all.flatMap(\.marks))
    static let detachable = Set(all.filter(\.detachable).map(\.name))
    static let toolCalls = Set(all.compactMap(\.toolCall))
}
