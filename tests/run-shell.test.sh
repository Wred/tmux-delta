#!/usr/bin/env zsh
# Nothing run-shell starts may put a pane into view mode (issue #174). All of it
# against a real tmux server, as only tmux decides what it shows.
#
# Run: tests/run-shell.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

REPO="${0:A:h:h}"
APEX="$REPO/scripts/tmux-apex.sh"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

REAL_TMUX=$(command -v tmux) || { bad "tmux is installed" "not on PATH"; exit 1 }

TMPROOT=$(mktemp -d "$TMPDIR/rs.XXXXXX") || exit 1
[[ $TMPROOT == "$TMPDIR"/rs.* ]] || exit 1
mkdir -p "$TMPROOT/bin" || exit 1
SOCK="$TMPROOT/s"

# Every tmux call, run-shell jobs' included, lands on this suite's server. With
# BARRIER set, a run-shell waits until two callers are at it: both have then
# found no watcher running, so both watchers really are started.
cat > "$TMPROOT/bin/tmux" <<EOF
#!/bin/sh
if [ -n "\${BARRIER:-}" ] && [ "\$1" = run-shell ]; then
	: > "\$BARRIER/\$\$"
	i=0
	while [ "\$(ls "\$BARRIER" | wc -l)" -lt 2 ] && [ \$i -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done
fi
exec "$REAL_TMUX" -S "$SOCK" "\$@"
EOF
chmod +x "$TMPROOT/bin/tmux"
export PATH="$TMPROOT/bin:$PATH" XDG_CACHE_HOME="$TMPROOT/cache"

# shortcut: a watcher outlives the server by up to one interval; stop it first.
cleanup() { "$APEX" watch --stop m >/dev/null 2>&1; tmux kill-server 2>/dev/null; rm -rf "${TMPROOT:?}" }
trap cleanup EXIT

tmux -f /dev/null new-session -d -s m -x 120 -y 30 'sleep 300'
tmux new-session -d -s w -x 120 -y 30 'sleep 300'
tmux set-option -t m @apex_role manager
export TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0"
export TMUX_PANE=$(tmux display-message -p -t w: '#{pane_id}')
DIR="$XDG_CACHE_HOME/tmux-delta/apex/m"

# Panes in a mode, with what they show. Leaves them out of it.
shown() {
	local p
	for p in ${(f)"$(tmux list-panes -a -F '#{pane_in_mode} #{pane_id}')"}; do
		[[ $p == 1* ]] || continue
		tmux capture-pane -p -M -t ${p#* } | grep .
		tmux send-keys -t ${p#* } -X cancel
	done
}

# wait_for <pattern> <file>
wait_for() { local i; for i in {1..100}; do grep -q -- "$1" "$2" 2>/dev/null && return 0; sleep 0.1; done; return 1 }

# ── tmux itself ──────────────────────────────────────────────────────
print "the premise"
tmux run-shell -b 'echo printed'; sleep 0.5
contains "output opens view mode" printed "$(shown)"
tmux run-shell -b 'exit 3'; sleep 0.5
contains "so does a failure" "returned 3" "$(shown)"

# ── two starts at once ───────────────────────────────────────────────
print "watcher started twice at the same moment"
mkdir -p "$TMPROOT/barrier"
BARRIER="$TMPROOT/barrier" "$APEX" watch m > "$TMPROOT/one" 2>&1 &
first=$!
BARRIER="$TMPROOT/barrier" "$APEX" watch m > "$TMPROOT/two" 2>&1 &
wait $first $!
eq "both callers started a watcher" 2 "$(ls "$TMPROOT/barrier" | wc -l | tr -d ' ')"
wait_for "already running" "$DIR/watch.log" && ok "the loser's message is in the log" \
	|| bad "the loser's message is in the log" "$(cat "$DIR/watch.log" 2>&1)"
sleep 0.5
eq "no pane is in view mode" "" "$(shown)"

# A watcher that is killed, as by the OOM killer.
pid=$(cat "$DIR/watch.pid")
kill -9 $pid
wait_for "failed with status 137" "$DIR/watch.log" && ok "a killed watcher is logged" \
	|| bad "a killed watcher is logged" "$(cat "$DIR/watch.log")"
sleep 0.5
eq "and puts no pane into view mode" "" "$(shown)"
contains "watch --status says why" "failed with status 137" "$("$APEX" watch --status m 2>&1)"

# ── a watcher that is stopped ────────────────────────────────────────
print "watcher that is stopped"
"$APEX" watch m >/dev/null 2>&1
wait_for "watch: running (pid $(cat "$DIR/watch.pid"))" "$DIR/watch.log"
"$APEX" watch --stop m >/dev/null 2>&1
wait_for "watch: stopped" "$DIR/watch.log" && ok "the log says so" || bad "the log says so" "$(cat "$DIR/watch.log")"
eq "once" 1 "$(grep -c 'watch: stopped' "$DIR/watch.log")"
contains "and it is the last line --status quotes" "watch: stopped" "$("$APEX" watch --status m 2>&1 | tail -n 1)"

# ── a watcher that cannot start ──────────────────────────────────────
print "watcher that cannot start"
rm -f "${DIR:?}/watch.pid"
mkdir "$DIR/watch.pid"
out=$("$APEX" watch m 2>&1)
contains "watch says why" "could not claim" "$out"
contains "watch --status says why" "could not claim" "$("$APEX" watch --status m 2>&1)"
contains "doctor says why" "could not claim" "$(APEX_SESSION=m TMUX_PANE=$(tmux display-message -p -t m: '#{pane_id}') "$APEX" doctor 2>&1)"
eq "no pane is in view mode" "" "$(shown)"
rmdir "$DIR/watch.pid"

# ── the plugin's own run-shell calls ─────────────────────────────────
print "tmux-delta.tmux, with every script printing and failing"
PLUGIN="$TMPROOT/plugin"
mkdir -p "$PLUGIN/scripts/lib"
cp "$REPO/tmux-delta.tmux" "$PLUGIN/"
cp "$REPO/scripts/lib/run-shell.sh" "$REPO/scripts/lib/tmux-literal.sh" "$PLUGIN/scripts/lib/"
for s in agent-icons-refresh tmux-pr-status-bg install-agent-hooks \
	tmux-kube-status-refresh tmux-git-status-refresh tmux-pr-status-refresh; do
	print -r -- "#!/bin/sh
echo \"out of $s \$*\"; echo \"err of $s\" >&2; exit 7" > "$PLUGIN/scripts/$s.sh"
	chmod +x "$PLUGIN/scripts/$s.sh"
done
LOG="$XDG_CACHE_HOME/tmux-delta/run-shell.log"
"$PLUGIN/tmux-delta.tmux" >/dev/null 2>&1
for s in agent-icons-refresh tmux-pr-status-bg install-agent-hooks; do
	wait_for "$s.sh failed with status 7" "$LOG" && ok "on load, $s is logged" \
		|| bad "on load, $s is logged" "$(cat "$LOG" 2>&1)"
done
tmux split-window -t m: 'sleep 300'
tmux select-pane -t m:.0
for s in kube git pr; do
	wait_for "tmux-$s-status-refresh.sh failed with status 7" "$LOG" && ok "the $s hook is logged" \
		|| bad "the $s hook is logged" "$(cat "$LOG" 2>&1)"
done
contains "with what the script printed" "err of tmux-git-status-refresh" "$(cat "$LOG")"

# A session name sh would trip over. The hook needs a client to switch.
odd='a "b" $(c) #d'
tmux new-session -d -s "$odd" 'sleep 300'
{ sleep 2 } | tmux -C attach -t m >/dev/null 2>&1 &
client=$!
for i in {1..50}; do [[ -n $(tmux list-clients) ]] && break; sleep 0.1; done
tmux switch-client -c "$(tmux list-clients -F '#{client_name}')" -t "=$odd"
wait_for "out of agent-icons-refresh --ack a " "$LOG" && ok "the session hook is logged" \
	|| bad "the session hook is logged" "$(cat "$LOG")"
contains "and gets the session name as it is" "out of agent-icons-refresh --ack $(tmux display-message -p -t "=$odd:" '#{session_name}')" "$(cat "$LOG")"
wait $client
sleep 0.5
eq "no pane is in view mode" "" "$(shown)"

# A log that cannot be written must not stop the command.
source "$REPO/scripts/lib/tmux-literal.sh"
source "$REPO/scripts/lib/run-shell.sh"
: > "$TMPROOT/file"
tmux run-shell -b "$(delta_quiet "$TMPROOT/file/log" x "touch ${(q)TMPROOT}/ran; false")"
sleep 0.5
[[ -e $TMPROOT/ran ]] && ok "an unwritable log does not stop the command" \
	|| bad "an unwritable log does not stop the command" "not run"
eq "nor open view mode" "" "$(shown)"

# ── a home folder that needs quoting ─────────────────────────────────
# printf %q writes such a path as $'…' in the C locale, which dash does not
# read, and a single quote ended the hook's argument (round 1 of PR #176).
print "a home folder with a quote and a letter outside ASCII, in the C locale"
tmux kill-server 2>/dev/null
sleep 1.5
odd="$TMPROOT/o'brien jör"
mkdir -p "$odd"
cp -R "$PLUGIN" "$odd/plugin"
(
	export LC_ALL=C HOME="$odd" XDG_CACHE_HOME="$odd/cache"
	unset TMUX TMUX_PANE
	tmux -f /dev/null new-session -d -s m -x 120 -y 30 'sleep 300'
	"$odd/plugin/tmux-delta.tmux" >/dev/null 2>&1
	tmux split-window -t m: 'sleep 300'
	tmux select-pane -t m:.0
)
LOG="$odd/cache/tmux-delta/run-shell.log"
for s in agent-icons-refresh.sh tmux-pr-status-bg.sh install-agent-hooks.sh tmux-git-status-refresh.sh; do
	wait_for "$s failed with status 7" "$LOG" && ok "$s runs and is logged" \
		|| bad "$s runs and is logged" "$(cat "$LOG" 2>&1)"
done
[[ -f $odd/cache/tmux-delta/install-agent-hooks.log ]] && ok "the installer's own log is there" \
	|| bad "the installer's own log is there" "missing"
sleep 0.5
eq "no pane is in view mode" "" "$(shown)"

# ── every call site ──────────────────────────────────────────────────
# A new run-shell has to go through delta_quiet. The popup in apex-confirm.sh
# sends everything to /dev/null itself.
print "call sites"
eq "every run-shell in the scripts is wrapped" "" "$(cd "$REPO" && grep -nE '(tmux run-shell|run-shell -b)' tmux-delta.tmux scripts/*.sh scripts/lib/*.sh \
	| grep -vE ':[0-9]+:[[:space:]]*#' | grep -vE 'quiet|apex-confirm\.sh:[0-9]+:.*outer//')"

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
