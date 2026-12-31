# Configuring oomguard

- [The config file](#the-config-file)
- [Limit only what coding agents start](#limit-only-what-coding-agents-start)
- [Which agents](#which-agents)
- [How an agent is warned](#how-an-agent-is-warned)
- [Prevent instead of kill](#prevent-instead-of-kill)
- [Install from source](#install-from-source)

## The config file

Optional, at `~/.config/oomguard/config.toml`. Every key and its default is in
[`config.example.toml`](../config.example.toml). For example:

```toml
[trigger]
kill_occupancy = 0.80            # act earlier

[victim]
prefer = ["make_dataset\\.py"]   # counts as 4 times its size: likelier to go
avoid = ["OrbStack"]             # counts as a quarter: goes only if by far the biggest

[hooks]
post_kill = "say 'oomguard killed a job'"
```

`oomguard config` validates the file and prints the effective settings. Flags override it:
`--dry-run`, `--min-size-gb`, `--interval`, `--config`.

To test rules and hooks without a real memory crisis, override a reading:
`oomguard run --dry-run --simulate occupancy=0.9`. Without `--dry-run` the kill is real, so pair
it with a `never` rule that protects everything but a test job, as
[`scripts/e2e.sh`](../scripts/e2e.sh) does. [`scripts/fill-test.sh`](../scripts/fill-test.sh) goes
further: it really fills memory with a test pool and checks that a guard set a few points above
the current occupancy kills it, on the kernel's own readings. It squeezes your other apps for a
minute, so run it when that's fine.

The default thresholds are starting points. After a tight-memory episode, `oomguard log` and the
samples show how early each trigger fired on your machine; adjust from there.

## Limit only what coding agents start

The triggers above ask whether the Mac is running out of memory. You can also give coding agents a
memory budget and leave everything else alone:

```toml
[agents]
only = true          # nothing but agent jobs is ever killed; the system-wide triggers are off
job_max_gb = 6       # one command an agent started, with everything it started
total_max_gb = 10    # all of them together: the biggest goes
```

- **What counts.** A command run by [an agent](#which-agents) (`names`) with all its descendants, in
  whatever process group. A descendant that lost its parent is still recognised, by the environment
  variables agents set for their commands (`CLAUDECODE`, `CODEX_THREAD_ID`, `CODEX_SANDBOX`). Those
  are ignored inside tmux, screen and zellij, which pass them on to every pane.
- **What doesn't.** Agents themselves, the shells they run in, and `never` rules. A process group is
  killed whole only if all of it is the job's; otherwise, as with an MCP server or
  `claude -p ... | big-job`, only the job's own processes are.
- **The agent is warned.** At 80% of a limit (`warn_at`) the agent that started the job gets one
  message, [if it can be reached](#how-an-agent-is-warned); the `on_agent_job` hook runs either way. An orphan's
  agent is unknown, and a job that grows quickly can be killed before the warning helps.
- **The agent is told why.** Claude Code sends a command's stderr to a file, so the reason is written
  there. Codex needs [a hook](#codex).

![Claude Code starts a training job with 8 workers. oomguard kills it at 4.6 GB, over its 4 GB limit. Claude reads why and finishes the job with 3 workers.](../assets/agent-limit.gif)

<sub>A real Claude Code session running a test script that fills memory, at 1.5× speed with pauses.
oomguard runs in the background and has no window; the lower panel is drawn from its readings. `job_max_gb`
was 4.</sub>

Usage is sampled once a second, so a job can pass its limit briefly. Without `only`, the limits work
alongside the system-wide triggers.

## Which agents

These are recognised without any setup: Claude Code, Codex, opencode, Gemini CLI, Antigravity, Copilot CLI,
Cursor's `cursor-agent`, OpenClaw, Hermes, Amp, Goose, Aider, Cline, Crush, Droid, Kilo, Kiro CLI, Qwen Code
and Auggie.

For another one, set `names`. It replaces the whole list, so name every agent you use:

```toml
[agents]
names = ["claude", "codex", "my-agent"]
```

The name is that of the program that runs, or of the script if that is `node` or `python`.
`ps -axo pid,comm,args` shows both. `agy`, for example, starts a program called `antigravity`.

What being recognised gives an agent:

- **A warning,** [if it can be reached](#how-an-agent-is-warned).
- **Limits** on what it starts, with [`job_max_gb` and `total_max_gb`](#limit-only-what-coding-agents-start).
  Orphans are recognised for Claude Code and Codex only.
- **Background services,** such as the OpenClaw and Hermes gateways, have no pane, so only the `on_agent_job` hook runs.

Jobs of any other agent are still killed when memory runs out, but without a warning.

## How an agent is warned

An agent that waits for a command hears nothing until the command ends or the agent looks up by itself.
So what works depends on how the agent runs commands:

| Agent | In tmux | In any other terminal, or a desktop app |
| --- | --- | --- |
| Claude Code | typed into its pane | written to its command's output, and the wait is ended |
| Codex | through [its hook](#codex), else typed | through [its hook](#codex), when it next looks at the command, about every 10 seconds |
| Others | typed; opencode, the one tried, reads it once the command ends | not warned |

oomguard takes the first way that works: hook, tmux, output. If none does, the job is still killed when it has to be,
and the `on_agent_job` hook still runs.

- **Claude Code outside tmux.** oomguard adds the warning to the command's output and ends the shell that Claude waits
  for. **The job itself runs on,** and Claude can stop it, restart it smaller or let it finish. Steps after the job in the
  same command do not run, and output that follows may be lost. `detach = false` under `[agents]` turns this off.
- **The Claude and Codex apps** use the same engines as the command-line versions. This was tested with the engine
  that Claude's app ships, not in the app's window, and with the Codex command line only. Work that runs in a cloud or
  a virtual machine is out of reach.
- **tmux** gets the text typed and submitted, together with anything half-typed in that pane.
- **opencode** 1.19.6 does not notice when something else kills its command, and keeps waiting. Press Esc to go on.

<details>
<summary>What each agent does while a command runs</summary>

Seen on macOS 15 on 2026-12-30 with a stand-in for the model, except Claude Code. Only output that goes to a file can be
added to from outside.

| Agent | Output goes to | Looks up by itself |
| --- | --- | --- |
| Claude Code 2.1.358 | a file | no |
| Codex 0.180.0 | a pipe | after 10 seconds |
| OpenClaw 2026.12.24 | not seen | yes, and leaves the command running |
| Copilot CLI, Crush, Goose, Hermes | a pipe | not within 14 seconds |
| opencode, Kilo, Gemini CLI, Qwen Code, Cline | a socket | not within 14 seconds |

Not tried, because they need an account or do not run commands by themselves: Aider, Amp, Antigravity, Auggie, Cursor's agent,
Droid and Kiro CLI.

</details>

### Codex

Add this to `~/.codex/hooks.json`, next to hooks you already have, and trust it in `/hooks`:

```json
{"hooks": {
  "PreToolUse": [{"matcher": "^Bash$", "hooks": [
    {"type": "command", "command": "/opt/homebrew/bin/oomguard codex-hook", "async": true, "timeout": 86400}]}],
  "PostToolUse": [{"matcher": "^Bash$", "hooks": [
    {"type": "command", "command": "/opt/homebrew/bin/oomguard codex-hook", "timeout": 5}]}]
}}
```

The first waits in the background for a warning while a command runs. The second ends that
wait and tells Codex why its command was killed. Use both.

## Prevent instead of kill

```sh
oomguard exec --max-gb 16 -- python3 train.py
```

runs a command under a memory cap enforced by the kernel itself: the process is killed the
moment its footprint passes the cap, even if everything else is frozen. The cap is per process
and is not inherited, so a worker pool needs each worker started this way.

Two other things that matter more than any killer: keep free disk space above your RAM size
(it is your swap ceiling), and limit worker counts to what the machine can hold.

## Install from source

From source (needs Swift 6 from Xcode or the Command Line Tools):
`make install-service PREFIX=~/.local` builds it, installs the binary and loads a launchd agent
that starts it at login. `make uninstall PREFIX=~/.local` removes both.

`oomguard status` says whether the guard is running; `sudo oomguard status` also shows the jetsam
band it is in (reading it needs root).
