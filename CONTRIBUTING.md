# Contributing

```sh
make test          # unit tests (Swift Testing)
scripts/e2e.sh     # real signals, tmux and hooks against a throwaway 3GB job (needs tmux and clang)
scripts/e2e-agents.sh  # the agent limits, against small throwaway jobs (needs clang)
make build         # release binary in .build/release/oomguard
```

The policy lives in `Engine` and is a pure function of time, pressure and the current
candidate, so escalation changes should come with a fake-clock test in `EngineTests`.
`Jobs` turns a process table into candidates and is tested against a recorded crash
(`JobsTests.crash`). Only `System`, `Runner` and the channels in `AgentChannels` touch the machine.

The [principles](docs/HOW-IT-WORKS.md#principles) say what the guard should and should not do.

- **To support another agent,** add a line to `KnownAgent.all`: the name of its program or script and, if it
  sets any, the environment variables that mark its commands.
- **To support another way of reaching agents** (another multiplexer, say), add an `AgentChannel` and list it in
  `AgentMessages.standard`. It should not ask which agent it is talking to.

## Test it the way people hit it

The tests above check the rules. They do not show whether a Mac survives, or what an agent does
when it is warned. Before releasing a change to triggers, warnings or kills, also try it for real:

1. **With a real agent.** Run Claude Code or Codex in tmux, have it start a job that outgrows a
   small `agents.job_max_gb` (2 GB is enough), and read the whole session. Did the warning arrive
   in time, did the agent understand it, and what did it do next?
2. **With a Mac that really runs out.** Run the same runaway job with and without oomguard, on its
   default settings and the kernel's own readings (no `--simulate`), and compare. Use a macOS
   virtual machine with little memory (8 GB), never a Mac with work open.

Protect everything but the test job with a `never` rule, and check it with `oomguard status` first:
other agents may be running on the same Mac. Note the times of the warning, the agent's reaction and
the kill. Agents vary from run to run, so do not conclude much from one.

The first run with a real agent is a good example. The warning came 12 seconds before the kill, and
Claude spent them measuring whether the job was still growing. Every rule had worked, and the job
still died. With slower growth and a prompt that allowed fewer workers, Claude stopped the job about
5 seconds after the warning showed up and restarted it smaller.
