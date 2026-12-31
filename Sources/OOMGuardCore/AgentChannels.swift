import Darwin
import Foundation

/// One way to reach a coding agent. A channel knows how, never when or what to say.
///
/// To support another agent, or another way to reach one, add a channel to `AgentMessenger.standard`.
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

/// All the ways to reach an agent. A warning takes the first that works; a kill is explained through all.
struct AgentMessenger {
    let channels: [any AgentChannel]

    /// The hook comes before tmux, where a warning would submit what the user was typing. tmux comes
    /// before the output: there Claude Code keeps track of the job itself.
    static func standard(_ config: Config) -> AgentMessenger {
        AgentMessenger(channels: [
            CodexHook(),
            TmuxPane(binary: config.tmuxPath),
            CommandOutput(mayDetach: config.agentDetach && !config.dryRun),
        ])
    }

    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        // Not `lazy.compactMap.first`, which would warn twice.
        for channel in channels {
            if let delivery = channel.warn(agent, about: job, message) { return delivery }
        }
        return nil
    }

    func explainKill(of job: Job, _ message: String) {
        for channel in channels { channel.explainKill(of: job, message) }
    }
}

// MARK: channels

/// Types the warning into the agent's tmux pane, as its user would.
struct TmuxPane: AgentChannel {
    /// Empty means search the usual places.
    let binary: String

    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard let tmux, let tty = agent.tty, let pane = pane(tty, tmux) else { return nil }
        _ = Shell.output(tmux, ["send-keys", "-t", pane, "-l", oneLine(message)])
        Thread.sleep(forTimeInterval: 0.3)
        _ = Shell.output(tmux, ["send-keys", "-t", pane, "Enter"])
        return Delivery(how: "typed into tmux pane \(pane)", tmuxPane: pane)
    }

    private var tmux: String? {
        let candidates = binary.isEmpty ? ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] : [binary]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func pane(_ tty: String, _ tmux: String) -> String? {
        Shell.output(tmux, ["list-panes", "-a", "-F", "#{pane_tty} #{pane_id}"]).split(separator: "\n").lazy.compactMap { line -> String? in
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
    /// Agents seen to take a killed shell for the end of the command. opencode 1.19.6 waits forever.
    static let detachable: Set<String> = ["claude"]

    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard mayDetach, Self.detachable.contains(agent.name),
              let shell = Self.shell(of: job, agent: agent.pid, processes: System.processes()),
              System.arguments(shell).dropFirst().contains("-c"),
              let output = System.standardErrorFile(shell),
              // Its number may belong to another process by now.
              let now = System.bsdInfo(shell), Int32(now.pbi_ppid) == agent.pid else { return nil }
        System.append("\n\(oneLine(message)) \(Self.detached(job))\n", to: output)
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

/// Codex reads a command's output from a pipe, so messages wait for `oomguard codex-hook`.
struct CodexHook: AgentChannel {
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        guard let toolCall = job.toolCall, CodexNotes.isAwaited(toolCall) else { return nil }
        CodexNotes.leave(oneLine(message), .warning, toolCall: toolCall)
        return Delivery(how: "handed to its hook")
    }

    func explainKill(of job: Job, _ message: String) {
        if let toolCall = job.toolCall { CodexNotes.leave(message, .reason, toolCall: toolCall) }
    }
}

// MARK: helpers

/// A job's command line is part of most messages, and may hold anything: a line break would submit
/// half of it, an escape would interrupt the agent.
func oneLine(_ message: String) -> String {
    String(message.map { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) ? " " : $0 })
}

enum Shell {
    /// What a program printed; empty if it could not run.
    static func output(_ path: String, _ arguments: [String], wait: Bool = true) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil, wait else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
