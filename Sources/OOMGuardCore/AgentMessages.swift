import Foundation

/// Everything oomguard says to a coding agent, and how it gets there.
///
/// How a message travels depends on where the agent runs, not on which agent it is, so nothing here
/// asks for its name. Another way to reach agents belongs here, next to tmux.
struct AgentMessages {
    let config: Config

    // MARK: before a kill

    /// `limit` is the agent limit the job is near; nil when the whole Mac is short of memory.
    func warning(_ job: Job, limit: String? = nil) -> String {
        // The command goes in last: it may hold anything, including a placeholder.
        config.agentMessage
            .replacingOccurrences(of: "{reason}", with: limit.map { "Close to a memory limit: \($0)" } ?? "This Mac is running low on memory")
            .replacingOccurrences(of: "{size}", with: gb(job.bytes))
            .replacingOccurrences(of: "{pgid}", with: String(job.pgid))
            .replacingOccurrences(of: "{command}", with: String(job.command.prefix(200)))
    }

    /// The tmux pane an agent runs in, if it does.
    func pane(of agent: Agent) -> String? {
        guard let tty = agent.tty, let tmux else { return nil }
        let out = System.run(tmux, ["list-panes", "-a", "-F", "#{pane_tty} #{pane_id}"])
        return out.split(separator: "\n").lazy.compactMap { line -> String? in
            let parts = line.split(separator: " ")
            return parts.count == 2 && parts[0] == "/dev/\(tty)" ? String(parts[1]) : nil
        }.first
    }

    func type(_ message: String, into pane: String) {
        guard let tmux else { return }
        System.run(tmux, ["send-keys", "-t", pane, "-l", Self.typeable(message)])
        Thread.sleep(forTimeInterval: 0.3)
        System.run(tmux, ["send-keys", "-t", pane, "Enter"])
    }

    private var tmux: String? {
        let candidates = config.tmuxPath.isEmpty ? ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] : [config.tmuxPath]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A job's command line is part of the message, and may hold anything: a line break would submit
    /// half of it, an escape would interrupt the agent.
    static func typeable(_ message: String) -> String {
        String(message.map { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) ? " " : $0 })
    }

    // MARK: at a kill

    /// Tells the agent why its command died, or it only sees a failed command and may well run it
    /// again. The reason goes to the command's standard error if that is a file, as with Claude Code,
    /// and is kept for the agent's hook if the command has a tool call id, as with Codex.
    func explainKill(of job: Job, reasons: String) {
        guard job.startedByAgent || job.agent != nil else { return }
        let message = Self.explanation(job, reasons: reasons)
        if let toolCall = job.toolCall { KillNotes.leave(message, toolCall: toolCall) }
        guard let file = System.standardErrorFile(job.livePid ?? job.pgid) else { return }
        System.append("\n\(message)\n", to: file)
    }

    /// The job's command line is part of the note, and may hold anything: it stays on one line.
    static func explanation(_ job: Job, reasons: String) -> String {
        "[oomguard] killed this command: \(reasons). It used \(gb(job.bytes)) in \(job.processes) processes, most of it in: "
            + "\(typeable(String(job.command.prefix(160)))). Do not rerun it as is; use fewer parallel workers or less memory."
    }
}
