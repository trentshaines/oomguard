# Configuring oomguard

- [The config file](#the-config-file)
- [Limit only what coding agents start](#limit-only-what-coding-agents-start)
- [Other agents](#other-agents)
- [Prevent instead of kill](#prevent-instead-of-kill)
- [Install from source](#install-from-source)

## The config file

Optional, at `~/.config/oomguard/config.toml`. Every key and its default is in
[`config.example.toml`](../config.example.toml). For example:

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

![Claude Code starts a training job with 8 workers. oomguard kills it at 4.6 GB, over its 4 GB limit. Claude reads why and finishes the job with 3 workers.](../assets/agent-limit.gif)

<sub>A real Claude Code session running a test script that fills memory, at 1.5× speed with pauses.
oomguard runs in the background and has no window; the lower panel is drawn from its readings. `job_max_gb`
was 4.</sub>

Usage is sampled once a second, so a job can pass its limit briefly. Without `only`, the limits work
alongside the system-wide triggers.

## Other agents

oomguard knows Claude Code and Codex. For Antigravity or any other command-line agent, add the name of its
program. The list replaces the default, so keep the two that are there:

```toml
[agents]
names = ["claude", "codex", "antigravity"]
```

- **The name is the program that runs,** not the command you type: `agy` starts a program called
  `antigravity`. `ps -axo pid,comm,args` shows it.
- **Agents that are scripts** can show up as `node` or `python`, and are then not recognised. Don't add
  those names: everything they run would count as an agent's.
- **Warnings** are typed into the agent's tmux pane and submitted with Enter, so its prompt has to accept that.
- **After a kill,** the reason goes to the command's standard error if that is a file, as in Claude Code.

Jobs of agents that are not listed are still killed when memory runs out, but without a warning.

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
