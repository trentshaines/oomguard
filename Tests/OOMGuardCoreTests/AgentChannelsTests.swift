import Foundation
import Testing
@testable import OOMGuardCore

private final class Spy: AgentChannel {
    let reaches: Bool
    var warnings: [String] = [], reasons: [String] = []
    init(reaches: Bool) { self.reaches = reaches }
    func warn(_ agent: Agent, about job: Job, _ message: String) -> Delivery? {
        warnings.append(message)
        return reaches ? Delivery(how: "spy") : nil
    }
    func explainKill(of job: Job, _ message: String) { reasons.append(message) }
}

private let claude = Agent(pid: 300, name: "claude", tty: nil)

@Test func aWarningTakesTheFirstChannelThatWorksAndAKillAllOfThem() {
    let spies = [Spy(reaches: false), Spy(reaches: true), Spy(reaches: true)]
    let messages = AgentMessages(config: Config(), channels: spies)
    #expect(messages.warn(claude, about: job(gb: 5), "low") == Delivery(how: "spy"))
    #expect(spies.map(\.warnings.count) == [1, 1, 0])
    var own = job(gb: 5)
    messages.explainKill(of: own, reasons: "too big")
    #expect(spies.allSatisfy { $0.reasons.isEmpty })  // no agent started it
    own.startedByAgent = true
    messages.explainKill(of: own, reasons: "too big")
    #expect(spies.allSatisfy { $0.reasons == [AgentMessages.explanation(own, reasons: "too big")] })
    #expect(AgentMessages(config: Config(), channels: [spies[0]]).warn(claude, about: job(gb: 5), "low") == nil)
}

@Test func findsTheShellThatTheAgentWaitsFor() throws {
    let pool = try #require(build(session, minGB: 10).first { $0.pgid == 400 })
    #expect(CommandOutput.shell(of: pool, agent: 300, processes: session) == 400)

    // The agent started the program itself: ending that would end the job.
    let direct = [proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "python3", gb: 5), proc(401, ppid: 400, pgid: 400, "python3", gb: 5)]
    #expect(CommandOutput.shell(of: try #require(build(direct).first), agent: 300, processes: direct) == nil)
    // Only the shell is left of the job.
    let alone = [proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "zsh", gb: 5)]
    #expect(CommandOutput.shell(of: try #require(build(alone).first), agent: 300, processes: alone) == nil)
}

@Test func onlyClaudeCodeIsDetachedAndOnlyIfAllowed() {
    let own = job(gb: 5)
    #expect(CommandOutput(mayDetach: false).warn(claude, about: own, "low") == nil)
    #expect(CommandOutput(mayDetach: true).warn(Agent(pid: 300, name: "opencode", tty: nil), about: own, "low") == nil)
    var config = Config()
    config.dryRun = true
    #expect(AgentMessages.standard(config).allSatisfy { ($0 as? CommandOutput)?.mayDetach != true })
}

/// A hook is a process that sleeps while it waits. In a task it would hold one of the few threads all tests share.
private func onItsOwnThread(_ body: @escaping @Sendable () -> String?) async -> String? {
    await withCheckedContinuation { done in Thread.detachNewThread { done.resume(returning: body()) } }
}

@Test func codexIsWarnedOnlyWhileItsHookWaits() async {
    let id = "call_\(UUID().uuidString)"
    var own = job(gb: 5)
    own.toolCall = id
    let codex = Agent(pid: 300, name: "codex", tty: nil)
    #expect(ToolCallHook().warn(codex, about: own, "low") == nil)

    async let hook = onItsOwnThread { CodexNotes.awaitWarning(id, every: 0.01, isRunning: { _ in true }) }
    while !CodexNotes.isAwaited(id) { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(ToolCallHook().warn(codex, about: own, "low\nnow") == Delivery(how: "handed to its hook"))
    #expect(await hook == "low now")
    #expect(!CodexNotes.isAwaited(id))
    // Codex, or its second hook, never said that the command is over.
    #expect(CodexNotes.awaitWarning(id, every: 0.01, checkCommandEvery: 0, unseenLimit: 0, isRunning: { _ in false }) == nil)
}

@Test func theHookWaitsForACommandItCannotSeeUntilTheCommandEnds() async throws {
    let id = "call_\(UUID().uuidString)"
    async let hook = onItsOwnThread { CodexNotes.awaitWarning(id, every: 0.01, checkCommandEvery: 0, isRunning: { _ in false }) }
    while !CodexNotes.isAwaited(id) { try await Task.sleep(for: .milliseconds(5)) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(CodexNotes.isAwaited(id))
    #expect(CodexNotes.answer(hookInput: Data(#"{"tool_use_id":"\#(id)","hook_event_name":"PostToolUse"}"#.utf8)) == nil)
    #expect(await hook == nil)
    #expect(!CodexNotes.isAwaited(id))
}

@Test func theWarningSaysHowToStopEveryPartOfTheJob() {
    var own = job(gb: 5)
    #expect(CommandOutput.detached(own).contains("`kill -- -401`"))
    own.targets = [-501, -400, 77]
    #expect(CommandOutput.detached(own).contains("`kill -- -501 -400 77`"))
}
