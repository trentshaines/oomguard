<h1 align="center">oomguard</h1>

<p align="center"><b>The agent-native OOM killer for macOS.</b><br>Kills runaway jobs before they freeze or crash your Mac. Warns your agent first.</p>

<p align="center">
  <a href="https://github.com/trentshaines/oomguard/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/trentshaines/oomguard?style=flat-square&color=1e7a48&label=release"></a>
  <a href="https://github.com/trentshaines/oomguard/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/trentshaines/oomguard/ci.yml?branch=main&style=flat-square&label=tests"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-1e7a48?style=flat-square"></a>
</p>

<p align="center">
  <a href="assets/demo.mp4"><img alt="Claude Code runs the same job on two 8 GB Macs. Without oomguard, memory climbs to 26.5 GB and the Mac freezes. With oomguard, Claude is warned, stops the job, restarts it with 1 worker, and the training finishes." src="assets/demo.gif" width="100%"></a>
</p>

macOS doesn't stop a job that eats all your memory. It swaps, stalls, then freezes or crashes. oomguard
watches in the background and kills the biggest job before that happens.

If a coding agent started the job, oomguard warns it first, so it can fix the problem and keep working.

It works for everything else too: scripts, builds, apps.

## Install

```sh
brew install trentshaines/tap/oomguard
brew services start oomguard
```

**Or paste this into your coding agent:**

```text
Install oomguard with Homebrew (trentshaines/tap/oomguard), start its service, and
check that `oomguard status` says the guard is running.
Docs: https://github.com/trentshaines/oomguard
```

## Features

**System-wide, for everything you run,** with or without agents:

- **Watches what macOS really runs out of:** compressor space and room for swap, once a second.
- **Notifies you** when memory is getting tight.
- **Kills the biggest job if memory keeps filling,** with all its workers. It runs as you, never as root, and
  leaves terminals, tmux, Finder and the Dock alone. You choose what goes first, last or never.

**And when a coding agent started the job:**

- **Warns the agent first.** Claude Code, Codex, opencode, Gemini CLI, OpenClaw, Hermes and
  [13 more](docs/CONFIGURATION.md#which-agents) are recognised. In tmux, they get this typed into their pane:
  > [oomguard] This Mac is running low on memory. Manage the job you started or it will be killed. Put the
  > Mac's memory first; keep the work going if practical.
- **Kills the job, not the agent,** and says why. Claude Code sees it in the command's output; Codex needs
  [a small hook](docs/CONFIGURATION.md#limit-only-what-coding-agents-start).
- **Limits what agents use,** if you want: per command, or for all of them together.

> [!NOTE]
> Agents can only be warned inside tmux. Elsewhere, including desktop apps, you still get a notification and
> oomguard still kills the job if memory keeps filling, but the agent isn't warned first.

## Usage

```sh
oomguard status          # readings, biggest jobs, and which one would be killed
oomguard run --dry-run   # watch for real, but only log what would be killed
oomguard log             # recent warnings and kills
```

## Configuration

The defaults need no config. To choose what is killed, edit `~/.config/oomguard/config.toml`:

```toml
[victim]
prefer = ["pytest", "vitest"]      # more likely to be killed: test runs are easy to restart
avoid = ["Docker", "OrbStack"]     # less likely: only if it's by far the biggest
never_extra = ["^Xcode$"]          # never killed
```

Memory limits for agents, hooks and everything else are in [Configuration](docs/CONFIGURATION.md).

## How it works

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

## Inspiration and credits

| | Idea | In oomguard |
|---|---|---|
| Linux kernel OOM killer | badness score, `oom_score_adj` | `prefer` / `avoid` / `never` tiers |
| [earlyoom] | act before the kernel does; `--prefer` / `--avoid`; kill the process group | the whole premise |
| [systemd-oomd], [oomd] | measure the cost of the shortage, kill a whole group | process groups, fill-rate trigger |
| [nohang] | config file, notifications, hooks, compressed-swap awareness | TOML config, hooks, occupancy |
| Android lmkd | short windows, wait for the victim before killing again | 1 s sampling, settle period |
| [macos-oom-guard] | months of field notes on how a macOS guard fails | leaky-bucket strikes, group kills, SIGKILL, logging |

## Documentation

- [**Configuration**](docs/CONFIGURATION.md): agent limits, hooks, rules, hard caps, installing from source
- [**How it works**](docs/HOW-IT-WORKS.md): every reading and trigger, and what oomguard can't do
- [**Research**](docs/RESEARCH.md): what actually crashes a Mac that is out of memory, with measurements
- [**Contributing**](CONTRIBUTING.md) · [**Changelog**](CHANGELOG.md)

MIT licensed.

[earlyoom]: https://github.com/rfjakob/earlyoom
[systemd-oomd]: https://www.freedesktop.org/software/systemd/man/latest/systemd-oomd.service.html
[oomd]: https://github.com/facebookincubator/oomd
[nohang]: https://github.com/hakavlad/nohang
[macos-oom-guard]: https://github.com/fl4p/macos-oom-guard
