import Foundation

/// The coding agent (Claude Code, Codex, ...) whose shell started a job.
public struct Agent: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let tty: String?
}

/// A process group: the kernel's notion of a job. Shells, Claude and Codex start every
/// command in its own group, so a worker pool is one job and the agent that launched it
/// is another. Killing a group is one `killpg`, which also reaches detached children.
public struct Job: Equatable, Sendable {
    public let pgid: Int32
    public let bytes: UInt64
    public let processes: Int
    public let leader: String
    public let command: String
    public var tier: Tier
    public var agent: Agent?
    /// What to signal, as `kill` takes it: a negative number is a process group, a positive one a
    /// single process whose group is not all the job's. Empty means the group `pgid`.
    public var targets: [Int32] = []
    var signalTargets: [Int32] { targets.isEmpty ? [-pgid] : targets }
    /// The process or group that makes this the same job from one sample to the next, if not `pgid`.
    public var root: Int32?
    public var id: Int32 { root ?? pgid }
    /// Found by `startedByAgents`. Its `agent` is nil if it is an orphan.
    public var startedByAgent = false
    /// A process of the job that was running when it was found; the group's leader may be long gone.
    public var livePid: Int32?
    /// The agent's id for the tool call that ran this job, if it passes one on.
    public var toolCall: String?

    /// What the rules say about a job: `oom_score_adj` in three words instead of a number.
    public enum Tier: Sendable { case avoid, normal, prefer }
}

public struct Rules: Sendable {
    let prefer: [NSRegularExpression]
    let avoid: [NSRegularExpression]
    let never: [NSRegularExpression]
    let bias: Double

    public init(_ config: Config) {
        func compile(_ patterns: [String]) -> [NSRegularExpression] { patterns.compactMap { try? NSRegularExpression(pattern: $0) } }
        prefer = compile(config.prefer)
        avoid = compile(config.avoid)
        never = compile(config.never)
        bias = config.victimBias
    }

    /// The badness score; the highest is killed. It is the job's size, multiplied by `bias` for
    /// `prefer` and divided by it for `avoid`, so that a rule can be outweighed by enough memory.
    public func score(_ job: Job) -> Double {
        switch job.tier {
        case .prefer: Double(job.bytes) * bias
        case .normal: Double(job.bytes)
        case .avoid: Double(job.bytes) / bias
        }
    }

    /// nil means never kill.
    public func tier(leader: String, command: String) -> Job.Tier? {
        func matches(_ list: [NSRegularExpression], _ text: String) -> Bool {
            list.contains { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        }
        if matches(never, leader) || matches(never, command) { return nil }
        if matches(prefer, command) || matches(prefer, leader) { return .prefer }
        if matches(avoid, command) || matches(avoid, leader) { return .avoid }
        return .normal
    }
}

public enum Jobs {
    /// Groups `processes` into jobs at least `minBytes` big, highest score first.
    ///
    /// A coding agent (one of `names`) is a job of its own. Whatever shares its process group, such as
    /// an MCP server, is another. An agent counts as `avoid` unless a rule names it.
    ///
    /// `programs` and `arguments` are only called for groups of that size, so a scan stays cheap.
    public static func build(
        processes: [ProcessInfoRecord], ownPgid: Int32, minBytes: UInt64, rules: Rules, names: [String],
        programs: (ProcessInfoRecord) -> [String], arguments: (Int32) -> [String]
    ) -> [Job] {
        func size(_ members: [ProcessInfoRecord]) -> UInt64 { members.reduce(0) { $0 + $1.footprint } }
        func tier(_ process: ProcessInfoRecord) -> Job.Tier? {
            let argv = arguments(process.pid)
            return rules.tier(leader: process.name, command: argv.isEmpty ? process.name : argv.joined(separator: " "))
        }
        /// `whole` means that the members are all of their process group.
        func job(_ members: [ProcessInfoRecord], leader: ProcessInfoRecord, tier: Job.Tier, whole: Bool) -> Job {
            var argv = arguments(leader.pid)
            // Agents wrap commands in a long `zsh -c ...`; the program that uses the memory says more.
            if argv.count > 1, argv[1] == "-c", AgentOwnership.shells.contains(leader.name),
               let biggest = members.max(by: { $0.footprint < $1.footprint }), biggest.pid != leader.pid {
                let program = arguments(biggest.pid)
                if !program.isEmpty { argv = program }
            }
            return Job(pgid: whole ? leader.pgid : leader.pid, bytes: size(members), processes: members.count, leader: leader.name,
                       command: argv.isEmpty ? leader.name : argv.joined(separator: " "), tier: tier, agent: nil,
                       targets: whole ? [] : members.map(\.pid).sorted(), livePid: leader.pid)
        }

        var jobs: [Job] = []
        for (pgid, group) in Dictionary(grouping: processes, by: \.pgid) where pgid != ownPgid && pgid > 1 && size(group) >= minBytes {
            let ownership = AgentOwnership(
                processes: group, isAgent: { AgentNames.match(names, process: $0.name, programs: programs($0)) != nil }, marked: { _ in false })
            let agent = group.filter(ownership.isAgentItself)
            if agent.isEmpty {
                let leader = leader(of: group, pgid: pgid)
                if let tier = tier(leader) { jobs.append(job(group, leader: leader, tier: tier, whole: true)) }
                continue
            }
            if size(agent) >= minBytes {
                let leader = agent.max { $0.footprint < $1.footprint }!
                if let tier = tier(leader) {
                    jobs.append(job(agent, leader: leader, tier: tier == .normal ? .avoid : tier, whole: agent.count == group.count))
                }
            }
            // These are signalled one by one, so `never` rules hold for each. The oldest speaks for
            // them: it stays the same from one sample to the next.
            let rest = group.filter { !ownership.isAgentItself($0) && tier($0) != nil }
            if size(rest) >= minBytes, let leader = rest.min(by: { ($0.started, $0.pid) < ($1.started, $1.pid) }), let tier = tier(leader) {
                jobs.append(job(rest, leader: leader, tier: tier, whole: false))
            }
        }
        return jobs.sorted { rules.score($0) > rules.score($1) }
    }

    /// The process that speaks for a group in the rules: its leader or, once that has exited, the biggest.
    static func leader(of group: [ProcessInfoRecord], pgid: Int32) -> ProcessInfoRecord {
        group.first { $0.pid == pgid } ?? group.max { $0.footprint < $1.footprint }!
    }

    /// The nearest ancestor of the job's leader that is a coding agent.
    public static func agent(
        for job: Job, processes: [ProcessInfoRecord], names: [String], arguments: (Int32) -> [String]
    ) -> Agent? {
        guard !names.isEmpty else { return nil }
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var current = byPid[job.pgid]?.ppid ?? processes.first { $0.pgid == job.pgid }?.ppid
        var hops = 0
        while let pid = current, pid > 1, let record = byPid[pid], hops < 32 {
            if let name = AgentNames.match(names, process: record.name, programs: AgentNames.programs(in: arguments(pid))) {
                return Agent(pid: pid, name: name, tty: record.tty)
            }
            current = record.ppid
            hops += 1
        }
        return nil
    }
}
