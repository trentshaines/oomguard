# oomguard

> **The agent-native OOM killer for macOS.**

Linux-inspired memory protection for agentic development. oomguard warns Claude Code, Codex,
Antigravity, and other configured coding agents, then kills the biggest runaway job before
memory exhaustion freezes your Mac.

![Claude Code runs the same job on two 8 GB Macs. Without oomguard, memory climbs to 26 GB and the Mac freezes. With oomguard, Claude is warned, stops the job itself, and the Mac is fine.](assets/demo.gif)

<sub>Real Claude Code sessions in 8 GB macOS virtual machines, recorded separately and redrawn from their
terminal text and memory readings. The job is a test script built to use a lot of memory. oomguard ran on its
default settings. It warned Claude in all four such runs: Claude stopped the job in time in three, and oomguard
killed it in the fourth.</sub>

When a job asks for more memory than a Mac has, macOS does not kill it. It compresses memory,
grows swap, pauses your apps behind a "Your system has run out of application memory" dialog,
and then freezes until a watchdog reboots it. Its own killer only takes a process that alone
holds over half of all compressed memory, so a job spread over several worker processes is
never chosen.

oomguard watches the thing the kernel actually runs out of and kills the biggest job a few
seconds before that happens. If a coding agent (Claude Code, Codex) started the job, the agent is
warned first, while there is still time for it to fix things itself.

## How it works

Once a second, straight from the kernel (no subprocesses):

| Reading | What it is | Why |
|---|---|---|
| **Occupancy** | How full the memory compressor is: segments or pages used ÷ limit | Counts memory in RAM *and* swap. At 98% the kernel declares memory exhausted; memory-crash panic logs read `100% of segments limit (BAD)`. |
| **Headroom** | Room left for swap: free disk + unused swapfile space, capped at macOS's 100 GB of swapfiles | Swap can't outgrow the disk. A nearly full disk is a much lower ceiling. |
| **Time to full** | Seconds until occupancy reaches 98% at the last 10 s fill rate | Catches a fast fill while occupancy is still moderate. |
| **Pressure level** | The kernel's normal/warn/critical level | Backstop only: it ignores swap and flickers. |
| **Free memory** | `kern.memorystatus_level`, the % of memory available | Gates the compressor triggers: the kernel frees empty segments lazily, so occupancy stays high after a crunch while RAM is free again. |

```
warn    occupancy ≥ 60%, full in < 5 min, headroom < RAM size, or critical pressure for 2 seconds
        → notification, and a message typed into the tmux pane of the agent that owns the biggest job:
          manage it or it will be killed (your own words: `message` under `[agents]`)

        (occupancy and "full in" count only while free memory ≤ 40% or pressure is raised)

kill    occupancy ≥ 92% or headroom < 2 GB                      immediately
        occupancy ≥ 85%, full in < 60 s, or headroom < 4 GB     after 2 seconds
        critical pressure                                        after 10 accumulated seconds
        → SIGSTOP then SIGKILL the biggest job, wait for it to exit, let memory settle
```

- **A job is a process group.** Shells, Claude Code and Codex start every command in its own
  group, so a ten-worker pool is one job, separate from the agent that launched it. One signal
  reaches every worker, including detached ones, so a pool can't respawn its way past the kill.
- **Size is `phys_footprint`**, Activity Monitor's "Memory" column, which still counts pages
  macOS has compressed or swapped out.
- **Strikes leak, they don't reset.** A reading that trips a trigger adds a strike; a clean one
  removes half. A flickering signal still adds up. (Requiring continuous pressure is how a Mac
  froze with an earlier version of this guard watching.)
- **It runs as you, never as root,** and only considers your processes. Terminals, tmux, Finder
  and the Dock are never killed; `prefer`, `avoid` and `never` rules adjust the rest.
- **Everything is recorded.** One line per second in `~/.local/state/oomguard/samples.tsv`, and
  every warning and kill with its reason in `events.log`. A gap in the samples means the guard
  itself was not running.

Why these signals and not "memory pressure" or "free memory": [docs/RESEARCH.md](docs/RESEARCH.md).

## Install

**Let your agent do it.** Paste this into Claude Code, Codex or any other coding agent:

```text
Install oomguard on this Mac. It kills runaway jobs before memory runs out.
Docs: https://github.com/trentshaines/oomguard

1. Run `brew install trentshaines/tap/oomguard`. If Homebrew or Swift 6 is missing, tell me what
   is needed and stop.
2. Run `oomguard status` and show me which job it would kill right now. If that is something I
   would not want killed, suggest a `never_extra` or `avoid` rule for ~/.config/oomguard/config.toml.
3. Run `oomguard config`. If it lists `agents.job_max_gb`, ask whether I want a memory limit on
   what coding agents start, and suggest one that fits this Mac's RAM.
4. Show me any config change before you write it, keep what is already in the file, and check the
   result with `oomguard config`.
5. Run `brew services start oomguard`, then confirm that `oomguard status` says the guard is running.

Do not use sudo, and do not fill memory to test it.
```

**Or run it yourself:**

```sh
brew install trentshaines/tap/oomguard
brew services start oomguard
```

From source (needs Swift 6 from Xcode or the Command Line Tools):
`make install-service PREFIX=~/.local` builds it, installs the binary and loads a launchd agent
that starts it at login. `make uninstall PREFIX=~/.local` removes both.

`oomguard status` says whether the guard is running; `sudo oomguard status` also shows the jetsam
band it is in (reading it needs root).

Try it before trusting it:

```sh
oomguard status          # readings, biggest jobs, and which one would be killed
oomguard run --dry-run   # watch for real, but only log what would be killed
oomguard log             # recent events;  oomguard log --samples  for the per-second readings
```

## Prevent instead of kill

```sh
oomguard exec --max-gb 16 -- python3 train.py
```

runs a command under a memory cap enforced by the kernel itself: the process is killed the
moment its footprint passes the cap, even if everything else is frozen. The cap is per process
and is not inherited, so a worker pool needs each worker started this way.

Two other things that matter more than any killer: keep free disk space above your RAM size
(it is your swap ceiling), and limit worker counts to what the machine can hold.

## Limit only what coding agents start

The triggers above ask whether the Mac is running out of memory. You can also give coding agents a
memory budget and leave everything else alone:

```toml
[agents]
only = true          # nothing but agent jobs is ever killed; the system-wide triggers are off
job_max_gb = 6       # one command an agent started, with everything it started
total_max_gb = 10    # all of them together: the biggest goes
```

- **What counts.** A command run by Claude Code or Codex (`names`) with all its descendants, in
  whatever process group. A descendant that lost its parent is still recognised, by the environment
  variables agents set for their commands (`CLAUDECODE`, `CODEX_THREAD_ID`, `CODEX_SANDBOX`). Those
  are ignored inside tmux, screen and zellij, which pass them on to every pane.
- **What doesn't.** Agents themselves, the shells they run in, and `never` rules. A process group is
  killed whole only if all of it is the job's; otherwise, as with an MCP server or
  `claude -p ... | big-job`, only the job's own processes are.
- **The agent is warned.** At 80% of a limit (`warn_at`) the agent that started the job gets one
  message, typed into its tmux pane; outside tmux, only the `on_agent_job` hook runs. An orphan's
  agent is unknown, and a job that grows quickly can be killed before the warning helps.
- **The agent is told why.** Claude Code sends a command's stderr to a file, so the reason is written
  there. Codex reads a pipe; give it this hook in `~/.codex/hooks.json` and trust it in `/hooks`:

  ```json
  {"hooks": {"PostToolUse": [{"matcher": "^Bash$", "hooks": [
    {"type": "command", "command": "/opt/homebrew/bin/oomguard codex-hook", "timeout": 5}]}]}}
  ```

![Claude Code starts a training job with 8 workers. oomguard kills it at 4.6 GB, over its 4 GB limit. Claude reads why and finishes the job with 3 workers.](assets/agent-limit.gif)

<sub>A real Claude Code session running a test script that fills memory, at 1.5× speed with pauses.
oomguard runs in the background and has no window; the lower panel is drawn from its readings. `job_max_gb`
was 4.</sub>

Usage is sampled once a second, so a job can pass its limit briefly. Without `only`, the limits work
alongside the system-wide triggers.

## Configure

Optional, at `~/.config/oomguard/config.toml`. Every key and its default is in
[`config.example.toml`](config.example.toml). For example:

```toml
[trigger]
kill_occupancy = 0.80            # act earlier

[victim]
prefer = ["make_dataset\\.py"]   # known memory hogs die first
avoid = ["OrbStack"]             # Docker goes last

[hooks]
post_kill = "say 'oomguard killed a job'"
```

`oomguard config` validates the file and prints the effective settings. Flags override it:
`--dry-run`, `--min-size-gb`, `--interval`, `--config`.

To test rules and hooks without a real memory crisis, override a reading:
`oomguard run --dry-run --simulate occupancy=0.9`. Without `--dry-run` the kill is real, so pair
it with a `never` rule that protects everything but a test job, as
[`scripts/e2e.sh`](scripts/e2e.sh) does. [`scripts/fill-test.sh`](scripts/fill-test.sh) goes
further: it really fills memory with a test pool and checks that a guard set a few points above
the current occupancy kills it, on the kernel's own readings. It squeezes your other apps for a
minute, so run it when that's fine.

The default thresholds are starting points. After a tight-memory episode, `oomguard log` and the
samples show how early each trigger fired on your machine; adjust from there.

## Limits

- It cannot kill other users' or root processes, and it cannot free wired GPU memory or kernel
  leaks. Some freezes are not about memory at all.
- Memory spread over many small unrelated jobs, none over `min_size_gb`, leaves nothing to kill.
- Jobs started without job control (e.g. `cmd &` in a non-interactive script) share their
  parent's group; oomguard then kills that whole group.
- The jetsam band move and `oomguard exec --max-gb` use `posix_spawnattr_setjetsam_ext`, a
  private libsystem call that launchd itself uses. It is looked up at run time: if a future macOS
  drops it, oomguard logs that it could not change its band, keeps guarding, and `exec` says it
  cannot cap memory. Everything else uses public interfaces (sysctl, libproc, signals).
- A userspace guard competes for the resource it guards. oomguard is a small native binary that
  acts early and moves itself out of the priority band the kernel's own shortage kill targets,
  but under an extreme fill it can still be starved. `oomguard exec --max-gb` does not have that
  weakness.

## Inspiration and credit

| | Idea | In oomguard |
|---|---|---|
| Linux kernel OOM killer | badness score, `oom_score_adj` | `prefer` / `avoid` / `never` tiers |
| [earlyoom] | act before the kernel does; `--prefer` / `--avoid`; kill the process group | the whole premise |
| [systemd-oomd], [oomd] | measure the cost of the shortage, kill a whole group | process groups, fill-rate trigger |
| [nohang] | config file, notifications, hooks, compressed-swap awareness | TOML config, hooks, occupancy |
| Android lmkd | short windows, wait for the victim before killing again | 1 s sampling, settle period |
| [macos-oom-guard] | months of field notes on how a macOS guard fails | leaky-bucket strikes, group kills, SIGKILL, logging |

## License

MIT

[earlyoom]: https://github.com/rfjakob/earlyoom
[systemd-oomd]: https://www.freedesktop.org/software/systemd/man/latest/systemd-oomd.service.html
[oomd]: https://github.com/facebookincubator/oomd
[nohang]: https://github.com/hakavlad/nohang
[macos-oom-guard]: https://github.com/fl4p/macos-oom-guard
