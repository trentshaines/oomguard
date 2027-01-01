#!/usr/bin/env bash
# End-to-end test with real signals, tmux and hooks, without a real memory crisis.
#
# A fake agent (a shell whose argv[0] is "claude") runs in a tmux pane and starts a
# 3-process, 3GB test job in its own process group. oomguard then runs against simulated
# readings, with a `never` rule that protects every job except the test job.
#
#   1. occupancy 65%  -> warn hook, message typed into the agent's pane, no kill
#   2. occupancy 86%  -> the test job is killed, pre/post hooks run, the agent survives
#   3. the same for a job that shares the agent's process group: the agent survives
#   4. the same for a job that lost its agent: its output says why it was killed
#   5. `oomguard exec --max-gb` -> the kernel kills a process that passes its cap
#
# Needs tmux and clang. State goes to a temp dir, not ~/.local/state.
set -euo pipefail

# Run from inside an agent, its variables would mark every job here and hide a failure.
unset CLAUDECODE CODEX_THREAD_ID CODEX_SANDBOX CODEX_TOOL_CALL_ID
OOMGUARD=${OOMGUARD:-$(cd "$(dirname "$0")/.." && pwd)/.build/debug/oomguard}
WORK=$(mktemp -d)
SESSION=oomguard-e2e-$$
NAME=oomguard-e2e-$$-pool  # unique, so two runs at once cannot kill each other's jobs
GUARD=
export XDG_STATE_HOME=$WORK/state
trap '[ -z "$GUARD" ] || kill "$GUARD" 2>/dev/null || true; tmux kill-session -t "$SESSION" 2>/dev/null || true; pkill -f "$NAME" 2>/dev/null || true; rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $1"; cat "$WORK"/*.log 2>/dev/null || true; exit 1; }
# Like GNU timeout, which macOS lacks: SIGTERM after N seconds (exit status 143 if it fired).
timeout() {
    local seconds=$1; shift
    "$@" & local pid=$!
    ( sleep "$seconds"; kill -TERM "$pid" 2>/dev/null ) & local watcher=$!
    local status=0; wait "$pid" || status=$?
    kill "$watcher" 2>/dev/null || true
    return "$status"
}

# Waits for a condition instead of guessing how long it takes: a CI runner can be very slow.
eventually() { for _ in $(seq 300); do "$@" && return 0; sleep 0.1; done; return 1; }
logged() { grep -qs -- "$1" "$2"; }
running() { pgrep -f "^$WORK/$NAME" >/dev/null; }
gone() { ! running; }
told() { tmux capture-pane -p -t "$SESSION" | grep -q "\[oomguard\]"; }
guard() { "$OOMGUARD" run -c "$WORK/config.toml" --simulate "$1" > "$2" & GUARD=$!; }
stop_guard() { kill "$GUARD" 2>/dev/null || true; wait "$GUARD" 2>/dev/null || true; GUARD=; }

cat > "$WORK/pool.c" <<'EOF'
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int processes = argc > 1 ? atoi(argv[1]) : 3;
    size_t mb = argc > 2 ? atoi(argv[2]) : 1024;
    for (int i = 1; i < processes; i++) if (fork() == 0) break;
    char *p = malloc(mb << 20); memset(p, 1, mb << 20);   /* touch it so it counts */
    sleep(600);
    return 0;
}
EOF
clang -O0 -o "$WORK/$NAME" "$WORK/pool.c"

cat > "$WORK/config.toml" <<EOF
[victim]
min_size_gb = 1
never = ["^(?!.*$NAME)"]
[notify]
enabled = false
[hooks]
on_warn = "echo warn >> $WORK/hooks.log"
on_agent_job = "echo agent \$OOMGUARD_AGENT_NAME >> $WORK/hooks.log"
pre_kill = "echo pre_kill >> $WORK/hooks.log"
post_kill = "echo post_kill >> $WORK/hooks.log"
EOF

tmux new-session -d -s "$SESSION" -c "$WORK" "bash -c 'exec -a claude bash -c \"set -m; $WORK/$NAME & cat\"'"
for _ in $(seq 30); do
    "$OOMGUARD" status -c "$WORK/config.toml" | grep -q "started by claude" && break
    sleep 1
done
"$OOMGUARD" status -c "$WORK/config.toml" | grep -q "started by claude" || fail "test job never became the candidate"

# 1. Warning stage: the agent is told, nothing is killed.
guard occupancy=0.65 "$WORK/warn.log"
eventually logged "WARN compressor 65% full" "$WORK/warn.log" || fail "no warning at 65% occupancy"
eventually logged "AGENT claude" "$WORK/warn.log" || fail "agent was not messaged"
eventually told || fail "message did not reach the agent's pane"
eventually logged "agent claude" "$WORK/hooks.log" || fail "the agent hook did not run"
sleep 3  # a few more samples, none of which may kill
stop_guard
grep -q "KILL" "$WORK/warn.log" && fail "killed at the warning stage"
running || fail "test job died at the warning stage"

# 2. Kill stage.
guard occupancy=0.86 "$WORK/kill.log"
eventually logged "KILL .*$NAME \[occupancy >= 85%" "$WORK/kill.log" || fail "test job was not killed at 86% occupancy"
eventually gone || fail "test job survived"
eventually logged "post_kill" "$WORK/hooks.log" || fail "the post_kill hook did not run"
stop_guard
tmux has-session -t "$SESSION" 2>/dev/null || fail "agent pane died with the job"
# Each run is a fresh guard, so the kill run warns again before its two strikes are up. The warn and
# agent hooks start together, so their order is not fixed.
[ "$(LC_ALL=C sort "$WORK/hooks.log" | tr '\n' ' ')" = "agent claude agent claude post_kill pre_kill warn warn " ] || fail "hooks: $(tr '\n' ' ' < "$WORK/hooks.log")"
[ "$(grep -x -e pre_kill -e post_kill "$WORK/hooks.log" | tr '\n' ' ')" = "pre_kill post_kill " ] || fail "hook order: $(tr '\n' ' ' < "$WORK/hooks.log")"
[ "$(grep -c . "$XDG_STATE_HOME/oomguard/samples.tsv")" -ge 5 ] || fail "recorder wrote too few samples"
grep -q "KILL" "$XDG_STATE_HOME/oomguard/events.log" || fail "kill missing from the event log"

# 3. No job control, as with an MCP server: the job is in the agent's own process group.
# Fake agents get a session without a terminal, or the guard would type into the pane this runs in.
/usr/bin/perl -MPOSIX -e 'setsid; exec @ARGV' bash -c 'exec -a claude bash -c "\"$1\" 1 1200 & wait; echo survived >> \"$2\"; sleep 600"' _ "$WORK/$NAME" "$WORK/agent.out" 2>/dev/null &
AGENT=$!
filled() { [ "$(pgrep -f "^$WORK/$NAME" | xargs ps -o rss= -p 2>/dev/null | awk '{ s += $1 } END { print int(s / 1024) }')" -ge 1100 ]; }
eventually filled || fail "the job beside the agent did not start"
# The agent's process is called bash: unless the rule lets that name through, it protects the group.
sed -i '' 's/(?!/(?!bash$|/' "$WORK/config.toml"
guard occupancy=0.86 "$WORK/beside.log"
eventually logged "KILL .*$NAME" "$WORK/beside.log" || fail "the job beside the agent was not killed"
eventually gone || fail "the job beside the agent survived"
stop_guard
eventually logged survived "$WORK/agent.out" || fail "the agent died with the job in its process group"
kill -KILL -- "-$AGENT" 2>/dev/null || true

# 4. A job that lost its agent, as after Claude Code was freed from waiting for it: its output says why it died.
CLAUDECODE=1 /usr/bin/perl -e 'fork and exit; setpgrp; exec @ARGV' "$WORK/$NAME" 1 1200 2>"$WORK/orphan.out"
eventually filled || fail "the orphaned job did not start"
guard occupancy=0.86 "$WORK/orphan.log"
eventually logged "KILL .*$NAME" "$WORK/orphan.log" || fail "the orphaned job was not killed"
eventually gone || fail "the orphaned job survived"
stop_guard
logged "killed this command: occupancy >= 85%" "$WORK/orphan.out" || fail "the orphaned job's output does not say why it was killed"

# 5. Kernel-enforced cap: 300MB under a 100MB cap dies by SIGKILL; under a 1GB cap it lives.
set +e
"$OOMGUARD" exec --max-gb 0.1 -- "$WORK/$NAME" 1 300 2>/dev/null; capped=$?
timeout 3 "$OOMGUARD" exec --max-gb 1 -- "$WORK/$NAME" 1 300 2>/dev/null; roomy=$?
set -e
[ "$capped" = 137 ] || fail "process over its cap exited $capped, expected 137 (SIGKILL)"
[ "$roomy" = 143 ] || fail "process under its cap exited $roomy, expected 143 (still running at timeout)"

echo "PASS: warned and messaged the agent, killed the test job at the threshold, ran all hooks,"
echo "      recorded samples and events, agent survived both times, and the kernel enforced exec --max-gb"
