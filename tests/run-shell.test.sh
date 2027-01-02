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

source "$REPO/scripts/lib/tmux-literal.sh"
source "$REPO/scripts/lib/run-shell.sh"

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

# ── a watcher whose manager leaves apex mode ─────────────────────────
print "watcher whose manager leaves apex mode"
APEX_WATCH_INTERVAL=0.2 "$APEX" watch m >/dev/null 2>&1
watcher=$(cat "$DIR/watch.pid")
tmux set-option -t m -u @apex_role
for i in {1..50}; do kill -0 $watcher 2>/dev/null || break; sleep 0.1; done
[[ ! -e $DIR/watch.pid ]] && ok "it takes its pid file with it" || bad "it takes its pid file with it" "$(cat "$DIR/watch.pid")"
tmux set-option -t m @apex_role manager
# But not another watcher's.
APEX_WATCH_INTERVAL=0.2 "$APEX" watch m >/dev/null 2>&1
watcher=$(cat "$DIR/watch.pid")
print 1 > "$DIR/watch.pid"
tmux set-option -t m -u @apex_role
for i in {1..50}; do kill -0 $watcher 2>/dev/null || break; sleep 0.1; done
eq "another's pid file stays" 1 "$(cat "$DIR/watch.pid" 2>&1)"
rm -f "${DIR:?}/watch.pid"
tmux set-option -t m @apex_role manager
# And one that is hung up on.
APEX_WATCH_INTERVAL=0.2 "$APEX" watch m >/dev/null 2>&1
watcher=$(cat "$DIR/watch.pid")
kill -HUP $watcher
for i in {1..50}; do kill -0 $watcher 2>/dev/null || break; sleep 0.1; done
[[ ! -e $DIR/watch.pid ]] && ok "nor after a hangup" || bad "nor after a hangup" "$(cat "$DIR/watch.pid")"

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
: > "$TMPROOT/file"
tmux run-shell -b "$(delta_quiet "$TMPROOT/file/log" x "touch ${(q)TMPROOT}/ran; false")"
sleep 0.5
[[ -e $TMPROOT/ran ]] && ok "an unwritable log does not stop the command" \
	|| bad "an unwritable log does not stop the command" "not run"
eq "nor open view mode" "" "$(shown)"

# ── a log that grows ─────────────────────────────────────────────────
print "the size limit"
BIG="$TMPROOT/big dir/run.log"
mkdir -p "${BIG:h}"
fill() { head -c 1100000 /dev/zero | tr '\0' x > "$BIG"; print >> "$BIG" }
size() { wc -c < "$1" | tr -d ' ' }
# quietly <command> — one write, as run-shell would make it.
quietly() { sh -c "$(delta_quiet "$BIG" x "$1")" }
fill; quietly 'echo after'
eq "a log over the limit is moved aside at the next write" after "$(cat "$BIG")"
(( $(size "$BIG.old") > 1000000 )) && ok "and kept as .old" || bad "and kept as .old" "$(size "$BIG.old")"
quietly 'echo again'
eq "a log under it is left alone" $'after\nagain' "$(cat "$BIG")"
# One that runs across a rotation, as a watcher does.
quietly "head -c 1100000 /dev/zero >> $(delta_sh_quote "$BIG"); $(delta_quiet "$BIG" y true); false"
has_line() { grep -q -- "$1" "$BIG" }
has_line "x failed with status 1" && ok "a failure after a rotation is in the log of now" \
	|| bad "a failure after a rotation is in the log of now" "$(tail -c 200 "$BIG")"

# Writers at once, round after round: none waits, no line of a round is lost.
lost=0
for round in {1..15}; do
	rm -f "${BIG:?}" "${BIG:?}.old"; fill
	for w in {1..8}; do quietly "echo line-$w" & done
	wait
	(( $(cat "$BIG" "$BIG.old" | grep -c '^line-') == 8 )) || (( lost++ ))
	(( $(size "$BIG.old") > 1000000 )) || (( lost++ ))
done
eq "8 writers, 15 times: every line and the old log are there" 0 $lost
[[ ! -e $BIG.lock ]] && ok "and no lock is left" || bad "and no lock is left" "$BIG.lock"

mkdir "$BIG.lock"; fill; quietly 'echo locked'
(( $(size "$BIG") > 1000000 )) && grep -q '^locked' "$BIG" && ok "a held lock is not waited for" \
	|| bad "a held lock is not waited for" "$(size "$BIG")"
touch -t 200001010000 "$BIG.lock"
quietly true; quietly 'echo freed'
eq "one a minute old is taken for left behind" freed "$(cat "$BIG")"

# ── the PR daemon ────────────────────────────────────────────────────
print "the PR daemon and a rotation"
D="$TMPROOT/daemon"
mkdir -p "$D/scripts/lib" "$D/bin" "$D/home"
cp "$REPO/scripts/tmux-pr-status-bg.sh" "$D/scripts/"
cp "$REPO/scripts/lib/run-shell.sh" "$REPO/scripts/lib/tmux-literal.sh" "$D/scripts/lib/"
print -r -- '#!/bin/sh
echo refreshed' > "$D/scripts/tmux-pr-status-refresh.sh"
# Its 60 seconds.
print -r -- "#!/bin/sh
exec $(whence -p sleep) 0.2" > "$D/bin/sleep"
chmod +x "$D/scripts"/*.sh "$D/bin/sleep"
LOG="$D/cache/tmux-delta/run-shell.log"
HOME="$D/home" XDG_CACHE_HOME="$D/cache" PATH="$D/bin:$PATH" \
	sh -c "$(delta_quiet "$LOG" tmux-pr-status-bg.sh "$(delta_sh_quote "$D/scripts/tmux-pr-status-bg.sh")")" &
wrapper=$!
wait_for refreshed "$LOG" && ok "what the refresh says is logged" || bad "what the refresh says is logged" "$(cat "$LOG" 2>&1)"
daemon=$(cat "$D/home/.cache/tmux-pr-status/.daemon.pid")
if [[ -d /proc/$daemon/fd ]]; then
	sleep 0.5
	eq "the daemon holds no log open between refreshes" "" "$(ls -l /proc/$daemon/fd | grep -F "$LOG" | grep -v -- '-> .*sleep' )"
fi
# Twice, so that the file it was started with is gone.
for i in 1 2; do
	head -c 1100000 /dev/zero >> "$LOG"
	for j in {1..50}; do (( $(size "$LOG") < 1000000 )) && break; sleep 0.1; done
done
wait_for refreshed "$LOG" && ok "after two rotations it writes to the log of now" \
	|| bad "after two rotations it writes to the log of now" "$(size "$LOG")"
kill -9 $daemon
wait $wrapper
has_line_in() { grep -q -- "$1" "$2" }
has_line_in "tmux-pr-status-bg.sh failed with status 137" "$LOG" && ok "and its failure line is there" \
	|| bad "and its failure line is there" "$(tail -n 3 "$LOG")"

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
