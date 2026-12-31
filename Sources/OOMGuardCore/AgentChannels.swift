import Darwin
import Foundation

/// One way to reach a coding agent. A channel knows how, never when or what to say.
///
/// Another way to reach agents, such as another multiplexer, is another channel in `AgentMessages.standard`.
/// A channel does not ask for an agent's name; what differs between agents is in `KnownAgent`.
protocol AgentChannel {
    /// Warns the agent about its job, which still runs. Returns how, or nil if this channel cannot
    /// reach this agent, so that the next one is tried.
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery?

    /// Leaves the reason for a kill where the agent finds it. Called while the job is stopped, not yet dead.
    func explainKill(of job: Job, _ message: String)
}

extension AgentChannel {
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? { nil }
    func explainKill(of job: Job, _ message: String) {}
}

struct Delivery: Equatable {
    /// For the log: "typed into tmux pane %3".
    let how: String
    var tmuxPane: String?
}

// MARK: channels

/// Types the warning into the agent's tmux pane, as its user would.
struct TmuxPane: AgentChannel {
    /// Empty means search the usual places.
    let binary: String

    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard let tmux, let tty = agent.tty, let pane = pane(tty, tmux) else { return nil }
        System.run(tmux, ["send-keys", "-t", pane, "-l", AgentMessages.typeable(message)])
        Thread.sleep(forTimeInterval: 0.3)
        System.run(tmux, ["send-keys", "-t", pane, "Enter"])
        return Delivery(how: "typed into tmux pane \(pane)", tmuxPane: pane)
    }

    private var tmux: String? {
        let candidates = binary.isEmpty ? ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] : [binary]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func pane(_ tty: String, _ tmux: String) -> String? {
        System.run(tmux, ["list-panes", "-a", "-F", "#{pane_tty} #{pane_id}"]).split(separator: "\n").lazy.compactMap { line -> String? in
            let parts = line.split(separator: " ")
            return parts.count == 2 && parts[0] == "/dev/\(tty)" ? String(parts[1]) : nil
        }.first
    }
}

/// Uses the output of the command that the agent ran, for agents that send it to a file, as Claude
/// Code does in a terminal and in its desktop app.
///
/// An agent reads that output when the command ends, which is too late for a warning. So a warning
/// ends the command early: the shell that the agent waits for is killed, and the job runs on without it.
struct CommandOutput: AgentChannel {
    let mayDetach: Bool

    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard mayDetach, KnownAgent.detachable.contains(agent.name),
              let shell = Self.shell(of: job, agent: agent.pid, processes: System.processes()),
              System.arguments(shell).dropFirst().contains("-c"),
              let output = System.standardErrorFile(shell),
              // Its number may belong to another process by now.
              let now = System.bsdInfo(shell), Int32(now.pbi_ppid) == agent.pid else { return nil }
        System.append("\n\(AgentMessages.typeable(message)) \(Self.detached(job))\n", to: output)
        kill(shell, SIGKILL)
        return Delivery(how: "written to its command's output; detached the job from shell \(shell)")
    }

    func explainKill(of job: Job, _ message: String) {
        guard let output = System.standardErrorFile(job.livePid ?? job.pgid) else { return }
        System.append("\n\(message)\n", to: output)
    }

    /// The shell the agent started to run this job, unless that shell is all there is of the job.
    static func shell(of job: Job, agent: Int32, processes: [ProcessInfoRecord]) -> Int32? {
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for member in processes where member.pgid == job.pgid && member.ppid != agent {
            var current = member, hops = 0
            while let parent = byPid[current.ppid], hops < 64 {
                if parent.ppid == agent { return AgentOwnership.shells.contains(parent.name) ? parent.pid : nil }
                current = parent
                hops += 1
            }
        }
        return nil
    }

    static func detached(_ job: Job) -> String {
        "Your command was detached so that you can act: the job itself still runs, but steps after it will not, "
            + "and its further output may be lost. Stop it with "
            + "`kill -- \(job.signalTargets.map(String.init).joined(separator: " "))`, or let it finish."
    }
}

/// For agents that give each command a tool call id, as Codex does: messages wait under that id for
/// `oomguard codex-hook`. Codex reads a command's output from a pipe, which nothing else can write to.
struct ToolCallHook: AgentChannel {
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard let toolCall = job.toolCall, CodexNotes.isAwaited(toolCall) else { return nil }
        CodexNotes.leave(AgentMessages.typeable(message), .warning, toolCall: toolCall)
        return Delivery(how: "handed to its hook")
    }

    func explainKill(of job: Job, _ message: String) {
        if let toolCall = job.toolCall { CodexNotes.leave(message, .reason, toolCall: toolCall) }
    }
}
