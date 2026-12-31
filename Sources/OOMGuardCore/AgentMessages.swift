import Foundation

/// What oomguard says to a coding agent. How it gets there is up to the channels.
struct AgentMessages {
    let config: Config
    let channels: [any AgentChannel]

    init(config: Config, channels: [any AgentChannel]? = nil) {
        self.config = config
        self.channels = channels ?? Self.standard(config)
    }

    /// The hook comes before tmux, where a warning would submit what the user was typing. tmux comes
    /// before the output: there Claude Code keeps track of the job itself.
    static func standard(_ config: Config) -> [any AgentChannel] {
        [ToolCallHook(), TmuxPane(binary: config.tmuxPath), CommandOutput(mayDetach: config.agentDetach && !config.dryRun)]
    }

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

    /// Sends a warning through the first channel that reaches the agent; nil if none does.
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        // Not `lazy.compactMap.first`, which would warn twice.
        for channel in channels {
            if let delivery = channel.warn(agent, about: job, message) { return delivery }
        }
        return nil
    }

    // MARK: at a kill

    /// Tells the agent why its command died, through every channel, or it only sees a failed command
    /// and may well run it again.
    func explainKill(of job: Job, reasons: String) {
        guard job.startedByAgent || job.agent != nil else { return }
        let message = Self.explanation(job, reasons: reasons)
        for channel in channels { channel.explainKill(of: job, message) }
    }

    /// The job's command line is part of the note, and may hold anything: it stays on one line.
    static func explanation(_ job: Job, reasons: String) -> String {
        "[oomguard] killed this command: \(reasons). It used \(gb(job.bytes)) in \(job.processes) processes, most of it in: "
            + "\(typeable(String(job.command.prefix(160)))). Do not rerun it as is; use fewer parallel workers or less memory."
    }

    /// A job's command line is part of the message, and may hold anything: a line break would submit
    /// half of it, an escape would interrupt the agent.
    static func typeable(_ message: String) -> String {
        String(message.map { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) ? " " : $0 })
    }
}
