import Darwin
import Foundation

/// Carries out the engine's actions: sampling, scanning, signals, notifications, tmux and hooks.
public final class Runner {
    let config: Config
    var engine: Engine
    let rules: Rules
    let recorder: Recorder
    let ownPgid = getpgrp()
    /// What each running program was started with. Reading it is the slow part of a scan, so it is
    /// kept once the program has settled: many, agents included, rename themselves while starting.
    var launches: [LaunchKey: Launch] = [:]
    struct LaunchKey: Hashable { let pid: Int32, started: UInt64, name: String }
    static let launchSettlesAfter: Double = 30
    /// True while the last reading gave no room for swap.
    var swapRoomUnknown = false
    /// Overrides applied to every reading (for testing rules and hooks without a memory crisis).
    let simulate: ((inout Signals) -> Void)?

    public init(config: Config, simulate: ((inout Signals) -> Void)? = nil, directory: String = Config.stateDirectory) {
        self.config = config
        self.simulate = simulate
        self.engine = Engine(config: config)
        self.rules = Rules(config)
        self.recorder = Recorder(enabled: config.recorderEnabled, maxMB: config.recorderMaxMB, directory: directory)
    }

    /// `protection` says what happened to the guard's own jetsam band, for the start-up line.
    public func run(protection: String? = nil) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let limits = [(config.agentJobMaxGB, "one agent job over"), (config.agentTotalMaxGB, "the biggest when all agent jobs pass")]
            .filter { $0.0 > 0 }.map { "\($0.1) \($0.0)GB" }.joined(separator: ", ")
        log("oomguard started (pid \(getpid())\(config.dryRun ? ", dry run" : "")); kills "
            + (limits.isEmpty ? "" : limits + (config.agentsOnly ? "; nothing else" : "; ")) + (config.agentsOnly ? "" : "the biggest job over "
            + "\(config.minSizeGB)GB at \(percent(config.killOccupancy)) compressor occupancy, under "
            + "\(Int(config.killEtaSeconds))s to full, or under \(config.killHeadroomGB)GB of swap headroom"))
        if let protection { log(protection) }
        if !config.agentsOnly, !System.signals().compressorReadable {
            log("WARNING: \(Runner.compressorUnreadable)")
            notify("Running with reduced protection: \(Runner.compressorUnreadable)")
        }
        if simulate != nil { log("SIMULATING readings: kills are real unless --dry-run") }
        while true {
            sample()
            Thread.sleep(forTimeInterval: config.intervalSeconds)
        }
    }

    public static let compressorUnreadable = "this macOS does not report how full the memory compressor is, so only "
        + "the swap and pressure triggers work. Please report it at https://github.com/trentshaines/oomguard/issues"

    /// One reading and whatever it calls for. Foundation calls autorelease objects, and `run` never
    /// returns to anything that would free them, so each sample needs its own pool.
    func sample() {
        autoreleasepool {
            var signals = System.signals()
            simulate?(&signals)
            noteSwapRoom(signals)
            let tick = engine.step(signals) { self.candidates().first }
            let eventful = !tick.actions.isEmpty
            recorder.record(tick.sample, top: tick.top, durable: eventful)
            for action in tick.actions { perform(action, sample: tick.sample) }
            if config.limitsAgents {
                let jobs = agentJobs(), time = tick.sample.signals.time
                if let action = engine.overAgentLimit(jobs, at: time) ?? engine.nearAgentLimit(jobs, at: time) {
                    perform(action, sample: tick.sample)
                }
            }
        }
    }

    /// Kill candidates, best first, with the owning agent resolved for the first one.
    public func candidates(minBytes: UInt64? = nil) -> [Job] {
        let processes = System.processes()
        var jobs = Jobs.build(
            processes: processes, ownPgid: ownPgid,
            minBytes: minBytes ?? UInt64(config.minSizeGB * 1_073_741_824), rules: rules,
            arguments: System.arguments)
        if !jobs.isEmpty {
            jobs[0].agent = Jobs.agent(for: jobs[0], processes: processes, names: config.agentNames, arguments: System.arguments)
        }
        return jobs
    }

    /// What coding agents started, biggest first.
    public func agentJobs() -> [Job] {
        let processes = System.processes()
        let now = Date().timeIntervalSince1970
        var current: [LaunchKey: Launch] = [:]
        for p in processes {
            let key = LaunchKey(pid: p.pid, started: p.started, name: p.name)
            let settled = now - Double(p.started) / 1_000_000 > Runner.launchSettlesAfter
            let launch = (settled ? launches[key] : nil) ?? System.launch(p.pid)
            if !launch.executable.isEmpty { current[key] = launch }  // else unreadable for now: try again
        }
        launches = current
        return Jobs.startedByAgents(
            processes: processes, ownPgid: ownPgid, rules: rules, names: config.agentNames,
            launch: { current[LaunchKey(pid: $0.pid, started: $0.started, name: $0.name)] ?? Launch() },
            arguments: System.arguments)
    }

    func log(_ message: String) { recorder.event(message) }

    /// Writes one line when the room for swap stops being readable, and one when it is back.
    func noteSwapRoom(_ signals: Signals) {
        guard (signals.headroom == nil) != swapRoomUnknown else { return }
        swapRoomUnknown.toggle()
        log(swapRoomUnknown ? "the room for swap cannot be read; the swap headroom triggers are off until it can"
                            : "the room for swap can be read again; the swap headroom triggers are on")
    }

    func perform(_ action: Action, sample: Sample) {
        switch action {
        case .log(let message):
            log(message)
        case .warn(let job, let reasons):
            log("WARN \(reasons)" + (job.map { "; biggest job \(describe($0))" } ?? ""))
            notify("Memory is getting tight (\(reasons))." + (job.map { " Biggest job: \(short($0)), \(gb($0.bytes))." } ?? ""))
            if let job { hook(config.onWarn, event: "warn", job: job) }
        case .messageAgent(let job, let nearLimit):
            guard let agent = job.agent else { return }
            let message = nearLimit.map { limitMessage(job, limit: $0) } ?? agentMessage(job)
            let pane = agent.tty.flatMap(tmuxPane)
            log("AGENT \(agent.name) pid \(agent.pid) owns \(describe(job))" + (nearLimit.map { " [near a limit: \($0)]" } ?? "") + "; "
                + (pane.map { "messaging tmux pane \($0)" } ?? "not in tmux, hook only"))
            if let pane { sendToPane(pane, message: message) }
            hook(config.onAgentJob, event: "agent_job", job: job, extra: [
                "OOMGUARD_AGENT_PID": String(agent.pid), "OOMGUARD_AGENT_NAME": agent.name,
                "OOMGUARD_TMUX_PANE": pane ?? "", "OOMGUARD_MESSAGE": message,
            ])
        case .kill(let job, let reasons, let immediate):
            kill(job, reasons: reasons, immediate: immediate, sample: sample)
        }
    }

    func kill(_ job: Job, reasons: String, immediate: Bool, sample: Sample) {
        let s = sample.signals
        let state = "\(reasons); compressor \(percent(s.occupancy)), swap headroom \(s.headroom.map(gb) ?? "unknown"), pressure \(s.pressure)"
        if config.dryRun {
            log("DRY RUN would kill \(describe(job)) [\(state)]")
            notify("Would kill \(short(job)) (\(gb(job.bytes))). Dry run: nothing was killed.")
            return
        }
        // Stop the job growing before anything else: stopping is instant and needs no memory.
        signal(job, SIGSTOP)
        log("KILL \(describe(job)) [\(state)]")
        // Before SIGTERM: a job that exits on it closes its standard error, and the agent reads on.
        tellAgent(job, reasons: reasons)
        if !immediate {
            hook(config.preKill, event: "pre_kill", job: job, wait: true)
            if config.termSeconds > 0 {
                signal(job, SIGTERM)
                signal(job, SIGCONT)  // a stopped process cannot run its SIGTERM handler
                waitForExit(job, seconds: config.termSeconds)
            }
        }
        signal(job, SIGKILL)
        waitForExit(job, seconds: 10)
        if alive(job) { log("group \(job.pgid) still has processes 10s after SIGKILL") }
        notify("Killed \(short(job)) (\(gb(job.bytes))) before this Mac ran out of memory.")
        hook(config.postKill, event: "post_kill", job: job)
    }

    func waitForExit(_ job: Job, seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, alive(job) { Thread.sleep(forTimeInterval: 0.1) }
    }

    func targets(_ job: Job) -> [Int32] { job.targets.isEmpty ? [-job.pgid] : job.targets }

    func signal(_ job: Job, _ number: Int32) { for target in targets(job) { Darwin.kill(target, number) } }

    func alive(_ job: Job) -> Bool { targets(job).contains(where: System.alive) }

    /// Tells the agent why its command died, or it only sees a failed command and may well run it
    /// again. Claude Code sends a command's output to a file, so the reason goes there. Codex reads
    /// a pipe, so the reason is left for `oomguard codex-hook`.
    func tellAgent(_ job: Job, reasons: String) {
        guard job.startedByAgent || job.agent != nil else { return }
        let message = killMessage(job, reasons: reasons)
        if let toolCall = job.toolCall { KillNotes.leave(message, toolCall: toolCall) }
        guard let file = System.standardErrorFile(job.livePid ?? job.pgid) else { return }
        System.append("\n\(message)\n", to: file)
    }

    /// The job's command line is part of the note, and may hold anything: it stays on one line.
    func killMessage(_ job: Job, reasons: String) -> String {
        "[oomguard] killed this command: \(reasons). It used \(gb(job.bytes)) in \(job.processes) processes, most of it in: "
            + "\(Runner.typeable(String(job.command.prefix(160)))). Do not rerun it as is; use fewer parallel workers or less memory."
    }

    // MARK: agents

    func agentMessage(_ job: Job) -> String {
        return config.agentMessage
            .replacingOccurrences(of: "{size}", with: gb(job.bytes))
            .replacingOccurrences(of: "{command}", with: String(job.command.prefix(200)))
            .replacingOccurrences(of: "{pgid}", with: String(job.pgid))
    }

    func limitMessage(_ job: Job, limit: String) -> String {
        "[oomguard] A job you started is using \(gb(job.bytes)) and is close to being killed: \(limit). The job "
            + "(process group \(job.pgid)): \(job.command.prefix(200)). If it will keep growing, stop it or cut its memory "
            + "use now (fewer workers, smaller batches)."
    }

    var tmux: String? {
        let candidates = config.tmuxPath.isEmpty ? ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] : [config.tmuxPath]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The tmux pane whose terminal is `tty`.
    func tmuxPane(_ tty: String) -> String? {
        guard let tmux else { return nil }
        let out = shell(tmux, ["list-panes", "-a", "-F", "#{pane_tty} #{pane_id}"])
        return out.split(separator: "\n").lazy.compactMap { line -> String? in
            let parts = line.split(separator: " ")
            return parts.count == 2 && parts[0] == "/dev/\(tty)" ? String(parts[1]) : nil
        }.first
    }

    /// A job's command line is part of the message, and may hold anything: a line break would submit
    /// half of it, an escape would interrupt the agent.
    static func typeable(_ message: String) -> String {
        String(message.map { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) ? " " : $0 })
    }

    func sendToPane(_ pane: String, message: String) {
        guard let tmux else { return }
        _ = shell(tmux, ["send-keys", "-t", pane, "-l", Runner.typeable(message)])
        Thread.sleep(forTimeInterval: 0.3)
        _ = shell(tmux, ["send-keys", "-t", pane, "Enter"])
    }

    // MARK: side effects

    /// The arguments for osascript. The script is fixed and the text follows it as an argument,
    /// so no text of a job can become part of the script.
    static func notification(_ message: String) -> [String] {
        ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"oomguard\"", "-e", "end run",
         "--", message]
    }

    func notify(_ message: String) {
        guard config.notifications else { return }
        _ = shell("/usr/bin/osascript", Runner.notification(message), wait: false)
    }

    func hook(_ command: String, event: String, job: Job, extra: [String: String] = [:], wait: Bool = false) {
        guard !command.isEmpty else { return }
        var env = ProcessInfo.processInfo.environment
        env["OOMGUARD_EVENT"] = event
        env["OOMGUARD_PGID"] = String(job.pgid)
        env["OOMGUARD_BYTES"] = String(job.bytes)
        env["OOMGUARD_COMMAND"] = job.command
        env["OOMGUARD_DRY_RUN"] = config.dryRun ? "1" : "0"
        env.merge(extra) { _, new in new }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = env
        do {
            try process.run()
        } catch {
            log("hook \(event) failed to start: \(error)")
            return
        }
        guard wait else { return }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            log("hook \(event) still running after 3s; continuing without it")
        }
    }

    @discardableResult
    func shell(_ path: String, _ args: [String], wait: Bool = true) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        guard wait else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

public func gb(_ bytes: UInt64) -> String { String(format: "%.1fGB", Double(bytes) / 1_073_741_824) }

func short(_ job: Job) -> String {
    let words = job.command.split(separator: " ").prefix(3).map { ($0 as NSString).lastPathComponent }
    return String(words.joined(separator: " ").prefix(60))
}

public func describe(_ job: Job) -> String {
    "\(gb(job.bytes)) group \(job.pgid) (\(job.processes) processes): \(job.command.prefix(160))"
}
