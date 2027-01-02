#!/usr/bin/env zsh
# Nothing is typed into a pane in a tmux mode, such as copy mode or the tree of
# choose-tree (issue #179). codex's own cases are in apex-codex-pane.test.sh.
#
# tmux is real, on a server of its own, with a client attached to it from a second
# one: only then does a key that is bound to a prompt make send-keys wait. The
# agent is a pane that shows Claude Code's input box and records what reaches it.
#
# Run: tests/apex-pane-mode.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apm.XXXXXX")

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

REAL_TMUX=$(whence -p tmux)
SOCK="$TMPROOT/s" OUTER="$TMPROOT/o"
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
chmod +x "$BIN/tmux"
export PATH="$BIN:$PATH" XDG_CACHE_HOME="$TMPROOT/cache" LC_ALL=C.UTF-8
outer() { "$REAL_TMUX" -S "$OUTER" -f /dev/null "$@" }

# The client stays on this session, whatever becomes of the agent's.
tmux new-session -d -s keep -x 120 -y 40 "sleep 600"
trap 'outer kill-server 2>/dev/null; tmux kill-server 2>/dev/null; rm -rf "${TMPROOT:?}"' EXIT
export TMUX="$SOCK,0,0"
tmux set-option -g @tmux_delta_apex_agent_cmds cat

RULE=────────────────────────────────────────
print -r -- "printf '\\033[2J\\033[H%s\\n❯ \\n%s\\n' '$RULE' '$RULE'
stty raw -echo; exec cat -v > '$TMPROOT/got'" > "$TMPROOT/box.sh"
# box — a fresh agent pane, as $P in session A.
box() {
	tmux kill-session -t '=A' 2>/dev/null
	command rm -f "$TMPROOT/got"
	tmux new-session -d -s A -x 120 -y 40 "sh '$TMPROOT/box.sh'"
	P=$(tmux display-message -p -t A '#{pane_id}')
	tmux set-option -t A @agent_pane $P
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ $(tmux display-message -p -t $P '#{pane_current_command}') == cat ]] && return 0
		sleep 0.1
	done
	print -u2 -- "the agent pane never came up"
}
# attach — a client looking at A. detach — none.
attach() {
	outer new-session -d -s O -x 130 -y 45 "env -u TMUX '$REAL_TMUX' -S '$SOCK' attach -t A"
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ -n $(tmux list-clients -t '=A') ]] && return 0
		sleep 0.1
	done
	print -u2 -- "no client attached"
}
detach() { outer kill-server 2>/dev/null; sleep 0.2 }
got() { sleep 0.3; cat "$TMPROOT/got" }
mode() { tmux display-message -p -t $P '#{pane_in_mode}' }

# Letters that copy mode has prompts on, with emacs keys (f, t, g) and vi keys.
MSG='fix the typo in g: now'

print "send, to a pane in no mode"
box; attach
out=$(timeout 20 "$SCRIPTS/tmux-apex.sh" send A "$MSG" 2>&1); rc=$?
eq "is delivered" 0 $rc
contains "…as typed text and an Enter" "$MSG^M" "$(got)"
detach

for keys client in emacs yes vi yes emacs no; do
	for enter in copy-mode choose-tree; do
		what="$enter, $keys keys, client $client"
		print "send, $what"
		box
		tmux set-option -g mode-keys $keys
		[[ $client == no ]] || attach
		tmux $enter -t $P
		start=$SECONDS
		out=$(timeout 20 "$SCRIPTS/tmux-apex.sh" send A "$MSG" 2>&1); rc=$?
		eq "is refused, and does not wait" 1 $rc
		contains "…saying why" "that pane is in copy mode or another tmux mode" "$out"
		eq "…nothing arrives" "" "$(got)"
		eq "…and the mode is left to whoever reads there" 1 "$(mode)"
		detach
	done
done
tmux set-option -g mode-keys emacs

# send_at <when> <mode command> — _send_to_pane's answer, for a pane that gets into
# the mode after the look and before the text, or after the text.
send_at() {
	timeout 20 zsh -c 's=$1 pane=$2 when=$3 enter=$4 msg=$5; set --; source "$s" >/dev/null 2>&1
		tmux() {
			local rc=0
			[[ $when != look || $1 != load-buffer ]] || command tmux $enter -t $pane
			command tmux "$@" || rc=$?
			[[ $when != text || $1 != load-buffer ]] || command tmux $enter -t $pane
			return $rc
		}
		APEX_SEND_SETTLE_TICKS=1 _send_to_pane $pane "$msg" claude 2>/dev/null; print $?' \
		_ "$SCRIPTS/tmux-apex.sh" $P "$1" "$2" "$MSG"
}
for enter in copy-mode choose-tree; do
	print "$enter comes up during a send"
	box; attach
	eq "after the look: refused" 3 "$(send_at look $enter)"
	eq "…nothing arrives" "" "$(got)"
	eq "…and no buffer is left" "" "$(tmux list-buffers)"
	detach
	box; attach
	eq "after the text: not submitted" 2 "$(send_at text $enter)"
	eq "…the text is there and no Enter" "$MSG" "$(got)"
	eq "…and the mode is left" 1 "$(mode)"
	detach
done

# What apex has on record for the pane, as `send`, a relay, the watcher and
# recover pass it on. codex is in apex-codex-pane.test.sh.
print "whatever agent the pane is recorded as"
box; attach; tmux copy-mode -t $P
for agent in claude pi gemini opencode ''; do
	rc=$(timeout 20 zsh -c 's=$1 pane=$2 agent=$3 msg=$4; set --; source "$s" >/dev/null 2>&1
		_send_to_pane $pane "$msg" "$agent" 2>/dev/null; print $?' \
		_ "$SCRIPTS/tmux-apex.sh" $P "$agent" "$MSG")
	eq "'$agent': refused" 3 "$rc"
done
eq "…and nothing has arrived" "" "$(got)"
detach

print "clearing a draft"
box; attach; tmux copy-mode -t $P
timeout 20 zsh -c 's=$1 agent_pane=$2; set --; source "$s" >/dev/null 2>&1
	_clear_pane_input $pane >/dev/null' _ "$SCRIPTS/tmux-apex.sh" $P
eq "comes back" 0 $?
eq "…with no key sent" "" "$(got)"
detach

# The watcher, with an event that is pending for the manager A.
tick() {
	timeout 20 zsh -c 's=$1 agent_pane=$2; set --; source "$s" >/dev/null 2>&1
		_apex_watch_gone() { : }
		_apex_pending_sig() { print -r -- pending }
		_apex_pending_markable() { : }
		_agent_pane() { print -r -- $agent_pane }
		APEX_SEND_SETTLE_TICKS=1 _apex_watch_tick A' _ "$SCRIPTS/tmux-apex.sh" $P 2>&1
}
mkdir -p "$XDG_CACHE_HOME/tmux-delta/apex/A"
print -r -- '{"agent":"claude"}' > "$XDG_CACHE_HOME/tmux-delta/apex/A.json"
print "the watcher's nudge"
box; attach; tmux copy-mode -t $P
contains "waits while the manager's pane is in a mode" "deferring" "$(tick)"
eq "…with nothing typed" "" "$(got)"
tmux send-keys -t $P -X cancel
contains "…and is typed by a later tick" "nudged A" "$(tick)"
contains "…and arrives" "a member just changed state" "$(got)"
detach

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
