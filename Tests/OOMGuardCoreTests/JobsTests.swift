import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

let GB: UInt64 = 1_073_741_824

func proc(_ pid: Int32, ppid: Int32, pgid: Int32, _ name: String, gb: Double = 0.01, tty: String? = nil) -> ProcessInfoRecord {
    ProcessInfoRecord(pid: pid, ppid: ppid, pgid: pgid, uid: 501, name: name, tty: tty, footprint: UInt64(gb * Double(GB)))
}

/// The 2026-10-10 crash: a Claude session ran `timeout python3 make_dataset.py`, which
/// started ten ~5GB workers in their own process group.
let crash: [ProcessInfoRecord] = [
    proc(100, ppid: 1, pgid: 100, "tmux"),
    proc(200, ppid: 100, pgid: 200, "fish", tty: "ttys004"),
    proc(300, ppid: 200, pgid: 300, "2.1.296", gb: 0.4, tty: "ttys004"),  // Claude Code reports its version as its name
    proc(301, ppid: 300, pgid: 300, "node", gb: 0.2, tty: "ttys004"),     // its MCP server
    proc(400, ppid: 300, pgid: 400, "zsh", tty: "ttys004"),
    proc(401, ppid: 400, pgid: 401, "gtimeout", tty: "ttys004"),
    proc(402, ppid: 401, pgid: 401, "Python", gb: 0.1, tty: "ttys004"),
] + (0..<10).map { proc(410 + $0, ppid: 402, pgid: 401, "Python", gb: 5.2, tty: "ttys004") }
    + [proc(900, ppid: 1, pgid: 900, "OrbStack Helper", gb: 6)]

let argv: [Int32: [String]] = [
    300: ["claude", "--resume", "abc"],
    401: ["timeout", "3000", "python3", "make_dataset.py"],
    900: ["/Applications/OrbStack.app/Contents/MacOS/OrbStack Helper", "vmgr"],
]

func build(_ processes: [ProcessInfoRecord], _ config: Config = Config(), minGB: Double = 2) -> [Job] {
    Jobs.build(processes: processes, ownPgid: 1, minBytes: UInt64(minGB * Double(GB)), rules: Rules(config),
               names: ["claude", "codex"], programs: { AgentNames.programs(in: argv[$0.pid] ?? []) }) { argv[$0] ?? [] }
}

@Test func groupsWorkerPoolIntoOneJobAboveTheAgent() throws {
    let jobs = build(crash)
    #expect(jobs.map(\.pgid) == [401, 900])
    let pool = try #require(jobs.first)
    #expect(pool.processes == 12)
    #expect(pool.bytes > 52 * GB)
    #expect(pool.command == "timeout 3000 python3 make_dataset.py")
}

@Test func findsTheOwningAgentByArgv() throws {
    let pool = try #require(build(crash).first)
    let agent = Jobs.agent(for: pool, processes: crash, names: ["claude", "codex"]) { argv[$0] ?? [] }
    #expect(agent == Agent(pid: 300, name: "claude", tty: "ttys004"))
    let orb = build(crash)[1]
    #expect(Jobs.agent(for: orb, processes: crash, names: ["claude"]) { argv[$0] ?? [] } == nil)
}

@Test func preferAvoidAndNeverReorderCandidates() {
    var config = Config()
    config.victimBias = 1000  // a strict order
    config.avoid = ["make_dataset"]
    #expect(build(crash, config).map(\.pgid) == [900, 401])  // avoided job goes last despite its size

    config = Config()
    config.victimBias = 1000
    config.prefer = ["OrbStack"]
    #expect(build(crash, config).first?.pgid == 900)

    config = Config()
    config.never = ["^gtimeout$"]
    #expect(build(crash, config).map(\.pgid) == [900])
}

@Test func defaultNeverListSparesTmuxAndSmallJobs() {
    let processes = [proc(10, ppid: 1, pgid: 10, "tmux", gb: 3), proc(20, ppid: 1, pgid: 20, "small", gb: 1)]
    #expect(build(processes).isEmpty)
}

@Test func ownGroupIsNeverACandidate() {
    let processes = [proc(10, ppid: 1, pgid: 10, "oomguard-dev", gb: 3)]
    #expect(Jobs.build(processes: processes, ownPgid: 10, minBytes: 0, rules: Rules(Config()), names: [], programs: { _ in [] }) { _ in [] }.isEmpty)
}

// MARK: jobs started by agents

/// 2026-12-25, a 24GB Mac: a script run by a Claude Code session started eight ~2GB Python
/// processes at once. macOS killed 3,400 idle daemons and suspended apps, but no worker.
let session: [ProcessInfoRecord] = [
    proc(300, ppid: 50, pgid: 300, "claude", gb: 0.2),
    proc(400, ppid: 300, pgid: 400, "zsh"),
    proc(401, ppid: 400, pgid: 400, "bash"),
    proc(50, ppid: 1, pgid: 50, "Claude", gb: 1),
    proc(900, ppid: 1, pgid: 900, "WeChat", gb: 20),
] + (0..<8).map { proc(410 + $0, ppid: 401, pgid: 400, "python3.13", gb: 2) }

func agentJobs(_ processes: [ProcessInfoRecord], _ config: Config = Config(), marked: Set<Int32> = []) -> [Job] {
    Jobs.startedByAgents(processes: processes, ownPgid: 1, rules: Rules(config), names: ["claude", "codex"],
                         launch: { Launch(executable: argv[$0.pid]?.first ?? "", programs: AgentNames.programs(in: argv[$0.pid] ?? []), markedByAgent: marked.contains($0.pid)) },
                         arguments: { argv[$0] ?? [] })
}

@Test func onlyWhatAnAgentStartedIsAnAgentJob() throws {
    let jobs = agentJobs(session)
    let job = try #require(jobs.first)
    #expect(jobs.count == 1)  // not the bigger app, the agent, or the agent's own group
    #expect(job.pgid == 400)
    #expect(job.processes == 10)
    #expect(job.leader == "python3.13")
    #expect(job.agent == Agent(pid: 300, name: "claude", tty: nil))
}

@Test func aCommandIncludesDescendantsInOtherGroups() throws {
    let processes = session + [proc(500, ppid: 401, pgid: 500, "worker", gb: 3), proc(501, ppid: 500, pgid: 501, "worker", gb: 3)]
    let job = try #require(agentJobs(processes).first)
    #expect(job.targets == [-501, -500, -400])
    #expect(job.bytes > 22 * GB)
}

@Test func orphansAreFoundByTheirEnvironment() {
    let orphans = [proc(600, ppid: 1, pgid: 600, "python3.13", gb: 5), proc(700, ppid: 1, pgid: 700, "python3.13", gb: 5)]
    #expect(agentJobs(orphans, marked: [600]).map(\.pgid) == [600])
    #expect(agentJobs(orphans, marked: [600]).first?.agent == nil)

    let leaderless = [proc(601, ppid: 1, pgid: 600, "worker", gb: 1), proc(602, ppid: 1, pgid: 600, "worker", gb: 2)]
    #expect(agentJobs(leaderless, marked: [601, 602]).map(\.livePid) == [602])
}

@Test func anAgentStartedByAnAgentIsNotAJobButItsCommandsAre() {
    let nested = [
        proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "zsh"),
        proc(401, ppid: 400, pgid: 400, "codex", gb: 8), proc(402, ppid: 401, pgid: 402, "make", gb: 2),
    ]
    #expect(agentJobs(nested, marked: [400, 401, 402]).map(\.targets) == [[-402]])
}

@Test func neverRulesApplyToAgentJobs() {
    var config = Config()
    config.never = ["^zsh$"]
    #expect(agentJobs(session, config).isEmpty)
}

@Test func readsTheLaunchOfARealProcess() {
    let launch = System.launch(getpid())
    #expect(launch.executable == CommandLine.arguments.first)
    let strings = System.startStrings(getpid())
    #expect(strings.arguments == CommandLine.arguments)
    #expect(strings.environment.contains { $0.hasPrefix("PATH=") })
}

@Test func whatSharesAGroupWithAnAgentIsKilledByProcess() {
    // `claude -p ... | big-job`, run by an outer agent: neither agent nor the shell may be hit.
    let pipeline = [
        proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "zsh"),
        proc(401, ppid: 400, pgid: 400, "claude"), proc(402, ppid: 400, pgid: 400, "big-job", gb: 8),
        proc(403, ppid: 402, pgid: 400, "worker", gb: 4),
    ]
    let jobs = agentJobs(pipeline)
    #expect(jobs.map(\.targets) == [[402, 403]])
    #expect(jobs.map(\.pgid) == [402])  // never the agent's group, not even in the log or the hooks
}

@Test func anAgentsServerAndItsHelperAreOneJobWithoutTheAgent() {
    // The MCP server (301) shares the agent's group; its runaway helper has a group of its own.
    let processes = session.filter { $0.pgid != 400 }
        + [proc(301, ppid: 300, pgid: 300, "node"), proc(302, ppid: 301, pgid: 302, "indexer", gb: 40)]
    #expect(agentJobs(processes).map(\.targets) == [[-302, 301]])
}

@Test func aPipelineTypedByTheUserIsNotAnAgentJob() {
    let typed = [
        proc(200, ppid: 1, pgid: 200, "zsh"), proc(300, ppid: 200, pgid: 300, "claude"),
        proc(301, ppid: 200, pgid: 300, "big-job", gb: 8),
    ]
    #expect(agentJobs(typed).isEmpty)
}

@Test func aJobThatLostItsAgentIsKnownByItsEnvironment() {
    let pool = [proc(401, ppid: 1, pgid: 400, "python3.13", gb: 5), proc(402, ppid: 401, pgid: 400, "python3.13", gb: 5)]
    func lost(_ processes: [ProcessInfoRecord], marked: Set<Int32>) -> Bool {
        Jobs.lostTheirAgent(pool, processes: processes, launch: { Launch(markedByAgent: marked.contains($0.pid)) })
    }
    #expect(lost(pool, marked: [401]))
    #expect(!lost(pool, marked: []))
    // tmux hands its own environment to every pane, so the variable proves nothing there.
    let inTmux = [proc(50, ppid: 1, pgid: 50, "tmux"), proc(401, ppid: 50, pgid: 400, "python3.13", gb: 5)]
    #expect(!Jobs.lostTheirAgent([inTmux[1]], processes: inTmux, launch: { _ in Launch(markedByAgent: true) }))
}

@Test func anOrphanDoesNotClaimTheRestOfItsGroup() {
    // `claude -p ... | big-job`, typed by the user; the agent has exited and left a helper behind.
    let group = [proc(301, ppid: 200, pgid: 300, "big-job", gb: 8), proc(302, ppid: 1, pgid: 300, "helper")]
    #expect(agentJobs(group, marked: [302]).map(\.targets) == [[302]])
}

@Test func anOrphansChildrenBelongToItEvenWithoutTheVariables() {
    let family = [proc(600, ppid: 1, pgid: 600, "python3.13"), proc(601, ppid: 600, pgid: 601, "worker", gb: 4),
                  proc(602, ppid: 600, pgid: 602, "worker", gb: 4)]
    #expect(agentJobs(family, marked: [600]).map(\.targets) == [[-602, -601, -600]])
}

@Test func aLeaderlessGroupIsJudgedByItsBiggestProcess() {
    var config = Config()
    config.never = ["^protected$"]
    let group = [proc(601, ppid: 1, pgid: 600, "helper"), proc(602, ppid: 1, pgid: 600, "protected", gb: 8)]
    #expect(agentJobs(group, config, marked: [601, 602]).isEmpty)
    #expect(agentJobs(group.reversed(), config, marked: [601, 602]).isEmpty)
}

@Test func aCommandThatStartsAnAgentIsStillAJob() {
    let harness = [
        proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "zsh"),
        proc(401, ppid: 400, pgid: 400, "python3.13", gb: 30), proc(402, ppid: 401, pgid: 400, "claude"),
    ]
    #expect(agentJobs(harness).map(\.targets) == [[401]])  // neither agent, nor the outer one's shell
}

@Test func panesOfATmuxServerStartedByAnAgentAreTheUsers() {
    let panes = [
        proc(100, ppid: 1, pgid: 100, "tmux"), proc(200, ppid: 100, pgid: 200, "fish"),
        proc(201, ppid: 200, pgid: 201, "typed", gb: 8), proc(300, ppid: 200, pgid: 300, "claude"),
        proc(400, ppid: 300, pgid: 400, "started", gb: 2), proc(500, ppid: 1, pgid: 500, "orphan", gb: 1),
    ]
    #expect(agentJobs(panes, marked: [100, 200, 201, 300, 400, 500]).map(\.targets) == [[-400], [-500]])
}

@Test func killNotesReachOnlyTheToolCallThatWasKilled() throws {
    let id = "call_test\(getpid())"
    CodexNotes.leave("too big", .reason, toolCall: id)
    #expect(CodexNotes.answer(hookInput: Data(#"{"tool_use_id":"call_other"}"#.utf8)) == nil)
    let input = Data(#"{"tool_use_id":"\#(id)"}"#.utf8)
    #expect(try #require(CodexNotes.answer(hookInput: input)).contains(#""additionalContext":"too big""#))
    #expect(CodexNotes.answer(hookInput: input) == nil)  // told once
    #expect(CodexNotes.path("../../etc/passwd", .reason) == nil)
}

@Test func aWrappedCommandIsNamedByTheProgramThatUsesTheMemory() {
    let arguments: [Int32: [String]] = [
        500: ["/bin/zsh", "-c", "source snapshot.sh && eval 'python3 train.py --workers 8'"],
        501: ["python3", "train.py", "--workers", "8"],
        600: ["/bin/zsh", "build.sh"], 601: ["cc1"],
    ]
    let jobs = Jobs.build(
        processes: [proc(500, ppid: 300, pgid: 500, "zsh"), proc(501, ppid: 500, pgid: 500, "Python", gb: 5),
                    proc(600, ppid: 300, pgid: 600, "zsh"), proc(601, ppid: 600, pgid: 600, "cc1", gb: 3)],
        ownPgid: 1, minBytes: 2 * GB, rules: Rules(Config()), names: [], programs: { _ in [] }) { arguments[$0] ?? [] }
    #expect(jobs.map(\.command) == ["python3 train.py --workers 8", "/bin/zsh build.sh"])
}

// MARK: the job before the agent, system-wide

@Test func aJobInTheAgentsGroupIsKilledWithoutTheAgent() throws {
    // The MCP server (301) shares Claude's process group and leaks.
    let processes = [proc(200, ppid: 1, pgid: 200, "fish"), proc(300, ppid: 200, pgid: 300, "claude", gb: 0.4),
                     proc(301, ppid: 300, pgid: 300, "node", gb: 30), proc(302, ppid: 301, pgid: 300, "helper", gb: 1)]
    let job = try #require(build(processes).first)
    #expect(job.targets == [301, 302])
    #expect(job.pgid == 301)  // never the agent's group, not even in the log or the hooks
    #expect(job.bytes == 31 * GB)
}

@Test func rulesWeighTheSizeOfAJob() {
    func order(_ sizes: (Double, Double), _ change: (inout Config) -> Void) -> [Int32] {
        var config = Config()
        change(&config)
        return build([proc(10, ppid: 1, pgid: 10, "ruled", gb: sizes.0), proc(20, ppid: 1, pgid: 20, "other", gb: sizes.1)], config).map(\.pgid)
    }
    #expect(order((6, 3)) { $0.avoid = ["ruled"] } == [20, 10])
    #expect(order((40, 3)) { $0.avoid = ["ruled"] } == [10, 20])  // too big to spare
    #expect(order((3, 10)) { $0.prefer = ["ruled"] } == [10, 20])
    #expect(order((3, 40)) { $0.prefer = ["ruled"] } == [20, 10])
    #expect(order((6, 3)) { $0.avoid = ["ruled"]; $0.victimBias = 1 } == [10, 20])
}

@Test func anAgentCountsAsAvoid() {
    let leaking = [proc(300, ppid: 1, pgid: 300, "claude", gb: 10), proc(900, ppid: 1, pgid: 900, "small", gb: 3)]
    #expect(build(leaking).map(\.pgid) == [900, 300])
    #expect(build([leaking[0]]).map(\.targets) == [[]])  // alone, it goes as a group

    var config = Config()
    config.prefer = ["^claude$"]
    #expect(build(leaking, config).first?.pgid == 300)  // unless the user says otherwise
    config = Config()
    config.never = ["^claude$"]
    #expect(build(leaking, config).map(\.pgid) == [900])
}

@Test func whatStartsAnAgentInItsOwnGroupIsAJob() {
    let harness = [proc(400, ppid: 1, pgid: 400, "zsh"), proc(401, ppid: 400, pgid: 400, "python3.13", gb: 30),
                   proc(402, ppid: 401, pgid: 400, "claude", gb: 3)]
    #expect(build(harness).map(\.targets) == [[401], [400, 402]])
}

@Test func neverRulesHoldForEachProcessBesideAnAgent() {
    var config = Config()
    config.never = ["^protected$"]
    let group = [proc(300, ppid: 1, pgid: 300, "claude"), proc(301, ppid: 300, pgid: 300, "protected", gb: 9),
                 proc(302, ppid: 300, pgid: 300, "node", gb: 5)]
    #expect(build(group, config).map(\.targets) == [[302]])
}

@Test func bothWaysOfFindingJobsSpareTheAgentAlike() {
    let group = [proc(300, ppid: 1, pgid: 300, "claude", gb: 1), proc(301, ppid: 300, pgid: 300, "node", gb: 30)]
    #expect(build(group).map(\.targets) == agentJobs(group).map(\.targets))
}
