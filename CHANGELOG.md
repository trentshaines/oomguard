# Changelog

## 0.4.0 (2026-12-31)

- **Claude Code is warned without tmux,** in any terminal. The warning goes to its command's output, and the wait for the
  command is ended; the job runs on. `agents.detach = false` turns this off.
- **Codex is warned without tmux,** through `oomguard codex-hook` as a `PreToolUse` hook.
- A job that outlives its agent, or that Claude Code was freed from waiting for, also says in its output why a
  system-wide kill took it.
- With that hook, Codex is also told why its command was killed when the whole Mac was low on memory, not only at a limit.
- **Fixed: a system-wide kill could take the coding agent with the job** when both were in one process group, as
  with an MCP server. The agent and its shell are now left out, and `never` rules hold for each
  process beside an agent.
- **Changed: `prefer` and `avoid` weigh a job's size instead of overriding it.** A `prefer` job counts as 4 times
  its size and an `avoid` job as a quarter, so a 3 GB job is no longer killed before a 40 GB one you would
  rather keep. `victim.bias` sets the factor; 1000 gives the old strict order. `never` is unchanged.
- A coding agent itself counts as `avoid`, unless a `prefer` or `never` rule names it.
- The notification after a kill gives the reason. It used to say that the Mac was running out of memory even
  when a job had passed an agent limit.

## 0.3.1 (2026-12-30)

- 17 more coding agents are recognised by default, among them opencode, Gemini CLI, Antigravity, Copilot
  CLI, Cursor's agent, OpenClaw and Hermes. It used to be Claude Code and Codex only.
- Agents that are `node` or `python` scripts are recognised by the name of the script, also when they
  run as a background service.

## 0.3.0 (2026-12-30)

- **Fixed: on macOS 15 the compressor always read 0% full**, so the occupancy and time-to-full
  triggers never fired; only the swap and pressure triggers worked. That macOS uses other names for
  the readings, and a failed reading counted as 0. Segments in use, which it does not report, are
  estimated. If no reading is available, the guard and `oomguard status` now say so.
- Critical memory pressure now warns, two readings in; it used to kill after 10 seconds without a word
  to the agent that started the job.
- The warning to an agent is shorter: manage the job or it will be killed, put the Mac's memory first, and
  keep the work going if practical. `agents.message` sets the text, now for warnings about a limit too, with `{reason}`.
- Messages about a job run through `zsh -c ...`, as agents do, name the program that uses the memory.
- `agents.job_max_gb` and `agents.total_max_gb` limit what coding agents start, whatever the rest of
  the Mac is doing; `agents.only` turns every other trigger off. Orphans are recognised by their
  environment, and the agent is told why: in the command's output for Claude Code, through
  `oomguard codex-hook` for Codex.
- An agent whose job reaches 80% of one of those limits (`agents.warn_at`) is told so in its tmux
  pane, and through the `on_agent_job` hook.
- When any trigger kills a job that a coding agent started, the reason is also written to the job's
  standard error, if that is a file the job has open for writing. The command in it is on one line.
  The guard checks that it is still the same file (by Sean Brandt).
- By Sean Brandt: when the room for swap cannot be read (a failed `statfs` of the VM volume or a failed
  `vm.swapusage`), the swap headroom triggers and the warning stay off, where a failed reading
  used to count as a full disk and fire on each sample. The log says once that the room is unknown
  and once that it is back, `samples.tsv` leaves `headroom_gb` empty, and `status` says so.

Thanks to Sean Brandt ([@seanb4t](https://github.com/seanb4t)), who wrote these changes in the seanb4t/oomguard fork:

- The state directory and its files are readable only by their owner, because command lines can hold
  tokens. `samples.tsv` no longer has a `top_command` column; an existing file with the old columns
  is moved to `samples.tsv.1`.
- `--config PATH` is an error when the file does not exist, instead of running with the defaults.
- Notification text is passed to `osascript` as an argument, never as part of the script.
- CI no longer uses the macOS 14 runner, which GitHub has retired.

## 0.2.1 (2026-10-25)

- Occupancy and time-to-full triggers count only while memory is tight (free memory at or below
  `trigger.tight_free_ram`, default 40%, or pressure above normal). Found with a real memory fill:
  the kernel keeps empty compressor segments around, so occupancy stays high after a crunch while
  RAM is free again, which would have led to kills of innocent jobs.
- `scripts/fill-test.sh`: a real memory fill against a test guard, on the kernel's own readings.
- The private `posix_spawnattr_setjetsam_ext` is looked up at run time: on a macOS without it the
  guard still runs (and logs that it could not change its band) instead of failing to launch.
- The guard logs the jetsam band it ended up in. `oomguard status` shows whether a guard is
  running and, as root, its band.
- `--simulate free-ram=N`; `--simulate occupancy=N` also simulates low free memory.
- CI on macOS 14, macOS 15 and Intel, including the end-to-end test.
- Homebrew formula no longer requires full Xcode.

## 0.2.0 (2026-10-12)

First release: compressor occupancy, swap headroom, time to full and pressure triggers with
leaky-bucket strikes; process-group kills; agent warnings through tmux; hooks; recorder;
`oomguard exec --max-gb`.
