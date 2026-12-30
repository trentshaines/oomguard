<h1 align="center">oomguard</h1>

<p align="center"><b>The agent-native OOM killer for macOS.</b><br>Stops your coding agent from freezing your Mac.</p>

<p align="center">
  <a href="https://github.com/trentshaines/oomguard/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/trentshaines/oomguard?style=flat-square&color=1e7a48&label=release"></a>
  <a href="https://github.com/trentshaines/oomguard/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/trentshaines/oomguard/ci.yml?branch=main&style=flat-square&label=tests"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-1e7a48?style=flat-square"></a>
</p>

<p align="center">
  <a href="assets/demo.mp4"><img alt="Claude Code runs the same job on two 8 GB Macs. Without oomguard, memory climbs to 26.5 GB and the Mac freezes. With oomguard, Claude is warned, stops the job, restarts it with 1 worker, and the training finishes." src="assets/demo.gif" width="100%"></a>
</p>

Coding agents start big jobs and don't watch your memory. macOS won't stop those jobs either: it swaps,
stalls, then freezes. oomguard runs in the background, **warns the agent while it can still fix things, and
kills the job if it doesn't.**

```sh
brew install trentshaines/tap/oomguard
brew services start oomguard
```

## What it does

1. **Watches what macOS really runs out of:** compressor space and room for swap, once a second.
2. **Warns the agent that started the job.** Claude Code and Codex get this in their tmux pane
   ([add other agents](docs/CONFIGURATION.md#other-agents) by name):
   > [oomguard] This Mac is running low on memory. Manage the job you started or it will be killed. Put the
   > Mac's memory first; keep the work going if practical.
3. **Kills the biggest job if memory keeps filling,** with all its workers, and leaves the agent running.
   Claude Code sees why in the command's output; Codex needs [a small hook](docs/CONFIGURATION.md#limit-only-what-coding-agents-start).

It isn't only for agents: any runaway job of yours is covered. It runs as you, never as root, and leaves
terminals, tmux, Finder and the Dock alone.

> [!NOTE]
> The warning needs tmux. Anywhere else, including desktop apps, oomguard still kills the job, but the agent
> gets no warning first.

## Let your agent install it

Paste this into Claude Code, Codex or any other coding agent:

```text
Install oomguard on this Mac. It kills runaway jobs before memory runs out.
Docs: https://github.com/trentshaines/oomguard

1. Run `brew install trentshaines/tap/oomguard`. If Homebrew or Swift 6 is
   missing, tell me what is needed and stop.
2. Run `oomguard status` and show me which job it would kill right now. If I
   would not want that one killed, suggest a `never_extra` or `avoid` rule for
   ~/.config/oomguard/config.toml.
3. Run `oomguard config`. If it lists `agents.job_max_gb`, ask whether I want a
   memory limit on what coding agents start, and suggest one that fits this
   Mac's RAM.
4. Show me any config change before you write it, keep what is already in the
   file, and check the result with `oomguard config`.
5. Run `brew services start oomguard`, then confirm that `oomguard status` says
   the guard is running.

Do not use sudo, and do not fill memory to test it.
```

## Try it before trusting it

```sh
oomguard status          # readings, biggest jobs, and which one would be killed
oomguard run --dry-run   # watch for real, but only log what would be killed
oomguard log             # recent warnings and kills
```

## Make it yours

The defaults need no config. To change them, edit `~/.config/oomguard/config.toml`:

```toml
[agents]
job_max_gb = 6                 # memory limit for each command an agent starts
message = "[oomguard] {reason}. Use less memory: {command}"   # warn in your own words

[victim]
avoid = ["OrbStack"]           # Docker goes last
```

## Under the hood

**Why macOS lets this happen.** When memory runs out, macOS compresses it, grows swap and pauses your apps.
Its own killer only takes a process that alone holds over half of all compressed memory, so a job spread
over ten workers is never chosen. The Mac freezes, and may stay that way until you
hold the power button or a watchdog reboots it.

**Why not just watch memory pressure?** Because it ignores swap. On our 24 GB test Mac it read *normal* with
12.8 GB of swap in use. oomguard reads what the kernel itself gives up on: at 98% of the memory compressor's
limit it declares memory exhausted, and crash logs say `100% of segments limit (BAD)`.

```
warn    occupancy ≥ 60%, full in < 5 min, headroom < RAM size,
        or critical pressure for 2 seconds
        → notification, and a message in the agent's tmux pane

kill    occupancy ≥ 92% or headroom < 2 GB                     immediately
        occupancy ≥ 85%, full in < 60 s, or headroom < 4 GB    after 2 seconds
        critical pressure                                      after 10 seconds in all
        → SIGSTOP then SIGKILL the biggest job, let memory settle

occupancy = how full the compressor is; headroom = room left for swap
occupancy and "full in" count only while memory is tight
```

- **A job is a process group.** A ten-worker pool is one job, separate from the agent that launched it. One
  signal reaches every worker, so a pool can't respawn its way past the kill.
- **Strikes leak, they don't reset.** A bad reading adds a strike and a clean one removes half, so a
  flickering signal still adds up. An earlier version wanted continuous pressure, and the Mac froze with the
  guard watching.
- **It gets out of the kernel's way.** oomguard is a small native Swift binary that reads the kernel directly
  and moves itself out of the priority band macOS kills first.

Every reading and trigger is in [How it works](docs/HOW-IT-WORKS.md). The kernel source, crash reports and
measurements behind them are in [the research notes](docs/RESEARCH.md).

## Inspiration and credit

| | Idea | In oomguard |
|---|---|---|
| Linux kernel OOM killer | badness score, `oom_score_adj` | `prefer` / `avoid` / `never` tiers |
| [earlyoom] | act before the kernel does; `--prefer` / `--avoid`; kill the process group | the whole premise |
| [systemd-oomd], [oomd] | measure the cost of the shortage, kill a whole group | process groups, fill-rate trigger |
| [nohang] | config file, notifications, hooks, compressed-swap awareness | TOML config, hooks, occupancy |
| Android lmkd | short windows, wait for the victim before killing again | 1 s sampling, settle period |
| [macos-oom-guard] | months of field notes on how a macOS guard fails | leaky-bucket strikes, group kills, SIGKILL, logging |

## Learn more

- [**Configuration**](docs/CONFIGURATION.md): agent limits, hooks, rules, hard caps, installing from source
- [**How it works**](docs/HOW-IT-WORKS.md): every reading and trigger, and what oomguard can't do
- [**Research**](docs/RESEARCH.md): what actually crashes a Mac that is out of memory, with measurements
- [**Contributing**](CONTRIBUTING.md) · [**Changelog**](CHANGELOG.md)

<details>
<summary><b>How the demo was made</b></summary>
<br>

Two real Claude Code sessions with the same request, in macOS 15 virtual machines with 8 GB of memory,
recorded one after the other. oomguard 0.3.0 ran on its default settings. Activity Monitor is filmed; the
terminal is redrawn from its recorded text. The job is a test script built to use a lot of memory, and with
1 worker instead of 8 it does less work.

We recorded this version with oomguard twice. Claude stopped the job and finished it smaller both times.
Agents vary, though: in one of four recordings of an earlier build, Claude was too slow and oomguard killed
the job. The Mac stayed up in all of them.
</details>

MIT licensed.

[earlyoom]: https://github.com/rfjakob/earlyoom
[systemd-oomd]: https://www.freedesktop.org/software/systemd/man/latest/systemd-oomd.service.html
[oomd]: https://github.com/facebookincubator/oomd
[nohang]: https://github.com/hakavlad/nohang
[macos-oom-guard]: https://github.com/fl4p/macos-oom-guard
