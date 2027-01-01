import Foundation

/// Which processes belong to which command that a coding agent started.
///
/// This answers "whose is it?" for one process at a time and knows nothing about signals. Agents,
/// the shells they run in and everything no agent started belong to nobody.
struct AgentOwnership {
    enum Owner: Hashable {
        /// Descends from this process, which an agent started directly.
        case command(Int32)
        /// Lost its agent; known by its environment. Survivors of one process group belong together.
        case orphans(pgid: Int32)

        var id: Int32 {
            switch self { case .command(let pid): pid; case .orphans(let pgid): pgid }
        }
    }

    /// An agent's shell only waits for it, and killing it would take the agent's terminal or pipe.
    /// Any other program that starts an agent is a command like the rest, and may be the big one.
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh"]
    /// These hand the environment they were first started with to every pane, so below them an
    /// agent's variables say nothing about who started a process.
    static let multiplexers: Set<String> = ["tmux", "tmux: server", "screen", "SCREEN", "zellij"]

    private let byPid: [Int32: ProcessInfoRecord]
    private let agents: Set<Int32>
    private var agentShells: Set<Int32> = []
    private let marked: (ProcessInfoRecord) -> Bool

    init(processes: [ProcessInfoRecord], isAgent: (ProcessInfoRecord) -> Bool, marked: @escaping (ProcessInfoRecord) -> Bool) {
        byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        agents = Set(processes.filter(isAgent).map(\.pid))
        self.marked = marked
        for pid in agents {
            agentShells.formUnion(lineage(byPid[pid]!).dropFirst().filter { Self.shells.contains($0.name) }.map(\.pid))
        }
    }

    /// An agent, or a shell that only waits for one.
    func isAgentItself(_ process: ProcessInfoRecord) -> Bool {
        agents.contains(process.pid) || agentShells.contains(process.pid)
    }

    func owner(of process: ProcessInfoRecord) -> Owner? {
        if isAgentItself(process) { return nil }
        let line = lineage(process)
        if let command = line.first(where: { agents.contains($0.ppid) }) { return .command(command.pid) }
        if line.contains(where: { Self.multiplexers.contains($0.name) }) { return nil }
        return line.last(where: marked).map { .orphans(pgid: $0.pgid) }
    }

    /// The agent that started the command; an orphan's is unknown.
    func agent(of owner: Owner) -> ProcessInfoRecord? {
        guard case .command(let pid) = owner else { return nil }
        return byPid[pid].flatMap { byPid[$0.ppid] }
    }

    /// The process, its parent, and so on up to launchd.
    private func lineage(_ process: ProcessInfoRecord) -> [ProcessInfoRecord] {
        var line = [process]
        while line.count < 64, let parent = byPid[line.last!.ppid], parent.pid > 1 { line.append(parent) }
        return line
    }
}

extension Jobs {
    /// An agent started these, but is no longer above them: it ended, or it was freed from waiting for them.
    static func lostTheirAgent(
        _ members: [ProcessInfoRecord], processes: [ProcessInfoRecord], launch: @escaping (ProcessInfoRecord) -> Launch
    ) -> Bool {
        let ownership = AgentOwnership(processes: processes, isAgent: { _ in false }, marked: { launch($0).markedByAgent })
        return members.contains { ownership.owner(of: $0) != nil }
    }

    /// Everything coding agents started, one job per command, biggest first.
    ///
    /// A process group is signalled as a whole only if all of it belongs to one command. In any
    /// other group just the command's own processes are, one by one.
    public static func startedByAgents(
        processes: [ProcessInfoRecord], ownPgid: Int32, rules: Rules, names: [String],
        launch: @escaping (ProcessInfoRecord) -> Launch, arguments: (Int32) -> [String]
    ) -> [Job] {
        func agentName(_ process: ProcessInfoRecord) -> String? {
            AgentNames.match(names, process: process.name, programs: launch(process).programs)
        }
        let ownership = AgentOwnership(
            processes: processes,
            isAgent: { agentName($0) != nil },
            marked: { launch($0).markedByAgent })
        func mayKill(_ leader: ProcessInfoRecord) -> Bool {
            rules.tier(leader: leader.name, command: arguments(leader.pid).joined(separator: " ")) != nil
        }

        var commands: [AgentOwnership.Owner: (members: [ProcessInfoRecord], targets: [Int32])] = [:]
        func add(_ members: [ProcessInfoRecord], target: Int32, to owner: AgentOwnership.Owner) {
            commands[owner, default: ([], [])].members += members
            commands[owner]!.targets.append(target)
        }
        for (pgid, group) in Dictionary(grouping: processes, by: \.pgid) where pgid > 1 && pgid != ownPgid {
            let owners = group.map(ownership.owner(of:))
            if let owner = owners[0], owners.allSatisfy({ $0 == owner }) {
                if mayKill(leader(of: group, pgid: pgid)) { add(group, target: -pgid, to: owner) }
            } else {
                for (process, owner) in zip(group, owners) {
                    if let owner, mayKill(process) { add([process], target: process.pid, to: owner) }
                }
            }
        }
        return commands.map { owner, job in
            // An agent wraps commands in a long shell line; the biggest process says more.
            let biggest = job.members.max { $0.footprint < $1.footprint }!
            let main = job.members.first { $0.pid == owner.id } ?? biggest
            let argv = arguments(biggest.pid)
            let agent = ownership.agent(of: owner).flatMap { p in agentName(p).map { Agent(pid: p.pid, name: $0, tty: p.tty) } }
            return Job(pgid: job.targets.contains(-main.pgid) ? main.pgid : main.pid,
                       bytes: job.members.reduce(0) { $0 + $1.footprint }, processes: job.members.count,
                       leader: biggest.name, command: argv.isEmpty ? biggest.name : argv.joined(separator: " "),
                       tier: .normal, agent: agent, targets: job.targets.sorted(), root: owner.id, startedByAgent: true, livePid: main.pid,
                       toolCall: job.members.compactMap { launch($0).toolCall }.first)
        }.sorted { $0.bytes > $1.bytes }
    }
}
