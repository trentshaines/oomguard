#!/usr/bin/env bash
# End-to-end test of the agent limits with real processes and signals, under 2GB in all.
#
# A fake agent (a shell whose argv[0] is "claude") and detached processes start small jobs. Only
# jobs named oomguard-e2e-pool can be killed, so other agents on this Mac are safe.
#
#   1. a job over job_max_gb is killed with workers in other groups, and its output says why
#   2. an orphan that only its environment ties to an agent is killed, for Claude Code and Codex
#   3. two jobs under job_max_gb but over total_max_gb together: one is killed
#   4. a job in the same process group as an agent is killed, the agent and its shell are not
#   5. a Codex tool call that was killed is explained to Codex's hook
#   6. an agent whose job is near its limit is told once, and the job lives
#   7. an agent outside tmux is freed from waiting for its command, with the warning; the job lives,
#      and still counts towards the limits
#   8. a bigger process that no agent started is never touched
set -euo pipefail

# Run from inside an agent, its variables would mark every job here and hide a failure.
unset CLAUDECODE CODEX_THREAD_ID CODEX_SANDBOX CODEX_TOOL_CALL_ID
OOMGUARD=${OOMGUARD:-$(cd "$(dirname "$0")/.." && pwd)/.build/debug/oomguard}
WORK=$(mktemp -d)
# The name is unique to this run, so two runs at once cannot kill each other's jobs.
NAME=oomguard-e2e-$$-pool
POOL=$WORK/$NAME
export XDG_STATE_HOME=$WORK/state
GUARD=
cleanup() { [ -z "$GUARD" ] || kill "$GUARD" 2>/dev/null || true; pkill -KILL -f "^$POOL" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $1"; cat "$WORK"/*.log 2>/dev/null || true; exit 1; }
running() { pgrep -f "^$POOL $1 " >/dev/null; }
# Waits for a condition instead of guessing how long it takes: a CI runner can be very slow.
eventually() { for _ in $(seq 300); do "$@" && return 0; sleep 0.1; done; return 1; }
gone() { ! running "$1"; }
logged() { grep -qs -- "$1" "$2"; }
# The log line comes first: a job that has not started yet is not running either.
killed() { eventually logged "KILL .*$POOL $1 " "$WORK/guard.log" && eventually gone "$1"; }
filled() { [ "$(pgrep -f "^$POOL $1 " | xargs ps -o rss= -p 2>/dev/null | awk '{ s += $1 } END { print int(s / 1024) }')" -ge "$2" ]; }

# usage: pool TAG PROCESSES MB [split]; split puts every worker in its own process group
cat > "$WORK/pool.c" <<'EOF2'
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int processes = atoi(argv[2]);
    size_t bytes = (size_t)atoi(argv[3]) << 20;
    for (int i = 1; i < processes; i++) if (fork() == 0) { if (argc > 4) setpgid(0, 0); break; }
    memset(malloc(bytes), 1, bytes);
    sleep(600);
}
EOF2
clang -O0 -o "$POOL" "$WORK/pool.c"
cat > "$WORK/config.toml" <<EOF2
interval_seconds = 0.5
[victim]
# The name or, for a shell, the command line has to hold the name of this run.
never = ["^(?!.*$NAME)(?!bash\$)"]
[agents]
only = true
job_max_gb = 0.35
total_max_gb = 0.5
[kill]
term_seconds = 0.5
[notify]
enabled = false
[hooks]
on_agent_job = "echo \"\$OOMGUARD_AGENT_NAME: \$OOMGUARD_MESSAGE\" >> $WORK/told"
EOF2
# Leaves its own process group and its parent, with exactly the environment given.
detach() { env -i "$@" 2>>"$WORK/detached.log" & wait $!; }
DETACH='fork and exit; setpgrp; exec @ARGV'

detach /usr/bin/perl -e "$DETACH" "$POOL" bystander 1 700
"$OOMGUARD" run -c "$WORK/config.toml" > "$WORK/guard.log" & GUARD=$!

# Fake agents get a session without a terminal, or the guard would type into the pane this runs in.
/usr/bin/perl -MPOSIX -e 'setsid; exec @ARGV' bash -c 'exec -a claude bash -c "set -m; \"$1\" workers 3 150 split 2>>\"$2\" & wait; sleep 1"' _ "$POOL" "$WORK/workers.log" &
killed workers || fail "a job over its limit survived, or part of it did"
grep -q "\[oomguard\] killed this command: agent job over 0.35GB" "$WORK/workers.log" || fail "the job's output does not say why it was killed"

# As in `claude -p ... | big-job`: no job control, so the shell, the inner agent and the job share a
# group (not the guard's own, which it always skips).
cat > "$WORK/pipeline.sh" <<EOF2
bash -c 'exec -a claude sleep 600' & inner=\$!
"$POOL" beside 1 450
kill -0 \$inner && kill \$inner && echo "shell and agent outlived the job"
EOF2
/usr/bin/perl -MPOSIX -e 'setsid; exec @ARGV' bash -c 'exec -a claude bash -c "bash \"$1\"; exit 0"' _ "$WORK/pipeline.sh" > "$WORK/pipeline.out" 2>/dev/null &
killed beside || fail "a job in an agent's process group survived"
eventually logged "outlived" "$WORK/pipeline.out" || fail "the agent or its shell died with the job"

for marker in CLAUDECODE=1 CODEX_THREAD_ID=x; do
    detach "$marker" /usr/bin/perl -e "$DETACH" "$POOL" "orphan-${marker%%[_=]*}" 1 450
    killed "orphan-${marker%%[_=]*}" || fail "an orphan with $marker survived"
done

# The group's leader has exited, so the group's id is no longer a process to ask for its output.
detach CLAUDECODE=1 /usr/bin/perl -e 'fork and exit; setpgrp; fork and exit; exec @ARGV' "$POOL" leaderless 1 450
killed leaderless || fail "an orphan without a group leader survived"
grep -q "most of it in: $POOL leaderless" "$WORK/detached.log" || fail "the leaderless orphan's output does not say why"

detach CODEX_THREAD_ID=x CODEX_TOOL_CALL_ID=call_e2e /usr/bin/perl -e "$DETACH" "$POOL" codex 1 450
killed codex || fail "a Codex job survived"
echo '{"tool_use_id":"call_e2e"}' | "$OOMGUARD" codex-hook | grep -q "additionalContext.*over 0.35GB" || fail "Codex is not told why"

# The bigger job is full before the smaller one starts, so it is the biggest at every sample.
detach CLAUDECODE=1 /usr/bin/perl -e "$DETACH" "$POOL" bigger 1 300
eventually filled bigger 300 || fail "the bigger job did not fill its memory"
detach CLAUDECODE=1 /usr/bin/perl -e "$DETACH" "$POOL" smaller 1 280
killed bigger || fail "jobs over the total survived"
running smaller || fail "the smaller job was killed too"
grep -q "KILL .*agent jobs use .* together, over 0.5GB" "$WORK/guard.log" || fail "the total limit is not in the log"

pkill -KILL -f "^$POOL smaller " || true
eventually gone smaller || fail "the smaller job could not be cleaned up"
/usr/bin/perl -MPOSIX -e 'setsid; exec @ARGV' bash -c 'exec -a claude bash -c "set -m; \"$1\" near 1 300 & wait; true"' _ "$POOL" 2>/dev/null &
eventually logged "claude: .*$POOL near" "$WORK/told" || fail "the agent was not told that its job is near the limit"
sleep 1.5  # three more samples, which must not repeat it
grep "claude: .*Close to a memory limit.*$POOL near" "$WORK/told" | wc -l | grep -qw 1 || fail "the agent was not told once that its job is near the limit"
running near || fail "a job under its limit was killed"

# As Claude Code runs a command: in a shell, in its own group, with the output in a file.
pkill -KILL -f "^$POOL near " || true
eventually gone near || fail "the job near the limit could not be cleaned up"
cat > "$WORK/waits.sh" <<EOF2
set -m
bash -c '"$POOL" detached 1 300; echo step after' > "$WORK/detached-job.log" 2>&1 &
wait \$!
echo "the agent goes on"
sleep 600
EOF2
CLAUDECODE=1 bash -c 'exec -a claude bash "$1"' _ "$WORK/waits.sh" > "$WORK/agent.log" 2>/dev/null & WAITING=$!
eventually logged "the agent goes on" "$WORK/agent.log" || fail "the agent still waits for its command"
grep -q "Close to a memory limit.*still runs.*kill -- -[0-9]" "$WORK/detached-job.log" || fail "the command's output does not hold the warning"
running detached || fail "the job died with the shell that the agent waited for"
kill $WAITING
detach CLAUDECODE=1 /usr/bin/perl -e "$DETACH" "$POOL" another 1 280
killed detached || fail "a detached job no longer counts towards the limits"

running bystander || fail "a process no agent started was killed"
[ "$(grep -c KILL "$WORK/guard.log")" = 8 ] || fail "expected 8 kills"
echo "PASS: job limit with workers in three groups, a job beside an agent, orphans, total limit, reasons"
echo "      for Claude Code and Codex, a warning near the limit, an agent freed from waiting, and a bigger process that no agent started was left alone"
