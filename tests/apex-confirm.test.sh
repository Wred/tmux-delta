#!/usr/bin/env zsh

# The settings overview apex mode asks a person to accept (github issue #138).
#
# The property under test: the defaults are only preselected. Until someone
# types `yes` in the popup nothing is stored, shown or reported as granted,
# however the popup ends.
#
# Two tmux servers of the suite's own: the one apex runs on, and one whose pane
# holds an attached client of the first, so that the popup is drawn somewhere and
# keys can be typed into it.
#
# Run: tests/apex-confirm.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

ROOT="${0:A:h:h}"
APEX="$ROOT/scripts/tmux-apex.sh"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/ac.XXXXXX") || exit 1

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *"$2"* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

REAL_TMUX=$(whence -p tmux)
IN="$TMPROOT/in"
OUT="$TMPROOT/out"
mkdir -p "$TMPROOT/bin"
print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$IN' \"\$@\"" > "$TMPROOT/bin/tmux"
chmod +x "$TMPROOT/bin/tmux"
export PATH="$TMPROOT/bin:$PATH"
export XDG_CACHE_HOME="$TMPROOT/cache"
export GIT_CONFIG_GLOBAL="$TMPROOT/gitconfig"
export GIT_CONFIG_SYSTEM=/dev/null
export LANG=C.UTF-8
: > "$GIT_CONFIG_GLOBAL"
outer() { "$REAL_TMUX" -S "$OUT" "$@" }

AUTH="$XDG_CACHE_HOME/tmux-delta/apex/authority.json"
KEY=github.com/example/repo
REPO="$TMPROOT/repo"
git init -q "$REPO"
git -C "$REPO" remote add origin git@github.com:example/repo.git

cleanup() {
	[[ -n ${PANE:-} ]] && apex stop >/dev/null 2>&1
	outer kill-server 2>/dev/null
	tmux kill-server 2>/dev/null
	rm -rf "${TMPROOT:?}"
}
trap cleanup EXIT

tmux -f /dev/null new-session -d -s mgr -x 80 -y 24 -c "$REPO" 'sleep 600' || exit 1
PANE=$(tmux display-message -p -t mgr '#{pane_id}')

# apex <args> — as an agent's tool call in the manager's pane runs it: inside
# tmux, and with no terminal.
apex() {
	( cd "$REPO" && TMUX="$IN,0,0" TMUX_PANE="$PANE" "$APEX" "$@" </dev/null 2>&1 )
}

# wait_for <command...> — up to 8s.
wait_for() {
	local i
	for i in {1..80}; do "$@" && return 0; sleep 0.1; done
	return 1
}
screen() { outer capture-pane -p -t o }
shows() { [[ $(screen) == *"$1"* ]] }
popup_gone() { [[ -z $(print -r -- "$XDG_CACHE_HOME"/tmux-delta/apex/.confirm-*(N)) ]] }
attached() { [[ -n $(tmux list-clients -F x 2>/dev/null) ]] }
detached() { ! attached }
attach() {
	outer kill-server 2>/dev/null
	outer -f /dev/null new-session -d -s o -x 80 -y 24 \
		"env -u TMUX TERM=xterm-256color '$REAL_TMUX' -S '$IN' attach -t mgr"
	wait_for attached
}
key() { outer send-keys -t o "$@" }
answer() { outer send-keys -t o -l "$1"; outer send-keys -t o Enter }
field() { jq -r --arg k "$KEY" ".grants[\$k].$1" "$AUTH" 2>/dev/null }
stored() { [[ -s $AUTH ]] && jq -e --arg k "$KEY" '.grants[$k]' "$AUTH" >/dev/null 2>&1 }
# ask — start apex mode and wait for the popup to take input.
ask() {
	rm -f "${AUTH:?}"
	OUTPUT=$(apex init)
	wait_for shows "answer later"
}

print "nobody attached"

OUTPUT=$(apex init)
contains "init says it did not ask" "no terminal is attached" "$OUTPUT"
contains "…and that nothing is granted" "NOT granted" "$OUTPUT"
contains "…nor confirmed" "confirmed: no" "$OUTPUT"
contains "…and reaping is to be asked about" "ask the user before reaping" "$OUTPUT"
eq "…and nothing is stored" 1 "$(stored; print $?)"

print "\nthe question"

attach || { bad "a client attaches" "none did"; exit 1 }
SECONDS=0
ask
eq "init does not wait for the answer" 1 "$(( SECONDS < 7 ))"
contains "init says the question is open" "open on your screen" "$OUTPUT"
contains "…and how to read the answer" "tmux-apex.sh authority" "$OUTPUT"
SCREEN=$(screen)
contains "the popup shows the defaults" "[on ] Auto-merge" "$SCREEN"
contains "…with own review off" "[off] Merge on apex's own review" "$SCREEN"
contains "…and auto-reap on" "[on ] Auto-reap" "$SCREEN"
contains "…the production hint" "production" "$SCREEN"
contains "…and what workers get" "Workers: pi" "$SCREEN"
eq "the preselected answer is not stored" 1 "$(stored; print $?)"
contains "…nor reported as granted" '"merge":false' "$(apex authority --json)"
contains "…by status" "NOT granted" "$(apex status)"
contains "…or doctor" "confirmed: no" "$(apex doctor)"

contains "a second init does not open a second one" "already open" "$(apex init)"
answer ""
sleep 0.5
eq "Enter alone accepts nothing" 1 "$(stored; print $?)"

# The smallest terminal it is meant for, with the longest lines it has.
rm -f "${AUTH:?}"
answer q; wait_for popup_gone
for agent in claude codex opencode; do
	outer resize-window -t o -x 60 -y 18
	OUTPUT=$(CODING_AGENT=$agent apex init)
	wait_for shows "answer later"
	SCREEN=$(screen)
	contains "60x18, $agent: the top shows" "Apex settings for this repo" "$SCREEN"
	contains "…and the bottom" "Nothing is saved or granted." "$SCREEN"
	contains "…and its permissions on one line" "$agent" "${(M)${(f)SCREEN}:#*Permissions:*(flags|bypassPermissions)*}"
	answer x
	wait_for shows "then Enter."
	contains "…and the top still shows under a hint" "Apex settings for this repo" "$(screen)"
	answer q; wait_for popup_gone
done
outer resize-window -t o -x 80 -y 24
ask

print "\naccepting"

answer yes
wait_for stored
eq "merge is granted" true "$(field merge)"
eq "…own review is not" false "$(field self_review)"
eq "…auto-reap is on" true "$(field auto_reap)"
contains "status shows it as confirmed" "confirmed: yes" "$(apex status)"
contains "…in json too" '"auto_reap": "yes"' "$(apex status --json)"
contains "doctor shows it" "auto-reap: ON" "$(apex doctor)"
wait_for popup_gone
OUTPUT=$(apex init)
eq "an answered repo is not asked again" 0 "$(print -r -- "$OUTPUT" | grep -c 'question :')"

print "\nchanging one setting"

ask
key -l 3; key Enter
wait_for shows "[off] Auto-reap"
eq "a change alone stores nothing" 1 "$(stored; print $?)"
answer yes
wait_for stored
eq "the changed setting is stored" false "$(field auto_reap)"
eq "…and the others keep their default" true/false "$(field merge)/$(field self_review)"
contains "…and status says to reap only when asked" "OFF — reap only when the user asks" "$(apex status)"
wait_for popup_gone

print "\ndismissing"

# unanswered <what> — the popup is over and the repo is as if never asked.
unanswered() {
	wait_for popup_gone
	eq "$1 stores nothing" 1 "$(stored; print $?)"
}
ask; answer q; unanswered "q"
ask; key C-c; unanswered "Ctrl-C"
ask; tmux display-popup -C -c "$(tmux list-clients -F '#{client_name}')"; sleep 0.5
eq "closing the popup stores nothing" 1 "$(stored; print $?)"
rm -f "$XDG_CACHE_HOME"/tmux-delta/apex/.confirm-*(N)
ask; kill -KILL "$(cat "$XDG_CACHE_HOME"/tmux-delta/apex/.confirm-*)"; sleep 0.5
eq "a killed popup stores nothing" 1 "$(stored; print $?)"
contains "…and does not stop the next question" "open on your screen" "$(apex init)"
wait_for shows "answer later"; answer q; unanswered "…which q"
ask; tmux detach-client -s mgr; wait_for detached; sleep 0.5
eq "detaching the client stores nothing" 1 "$(stored; print $?)"
rm -f "$XDG_CACHE_HOME"/tmux-delta/apex/.confirm-*(N)
attach

# The person is typing to their agent when the popup takes the keyboard.
rm -f "${AUTH:?}"
apex init >/dev/null
answer yes
wait_for shows "answer later"
sleep 0.3
eq "what was typed before the overview showed is dropped" 1 "$(stored; print $?)"
answer q; wait_for popup_gone

print "\nother ways in"

out=$(apex _confirm-popup mgr "$REPO" pi); rc=$?
eq "a tool call cannot answer through the popup's command" 1 $rc
eq "…and stores nothing" 1 "$(stored; print $?)"

# An answer from before auto-reap was a setting.
mkdir -p "${AUTH:h}"
print -r -- '{"grants":{"'$KEY'":{"merge":false,"self_review":false}}}' > "$AUTH"
OUTPUT=$(apex init)
eq "an older answer is kept" false "$(field merge)"
eq "…without asking" 0 "$(print -r -- "$OUTPUT" | grep -c 'question :')"
contains "…auto-reap counts as on" "auto-reap: ON after a merge (not confirmed" "$OUTPUT"
out=$(apex authority --auto-reap yes); rc=$?
eq "an agent cannot turn auto-reap on" 1 $rc
apex authority --auto-reap no >/dev/null
eq "…but can turn it off" false "$(field auto_reap)"

# A tmux with no display-popup.
rm -f "${AUTH:?}"
print -r -- "#!/bin/sh
[ \"\$1\" = list-commands ] && exit 1
exec '$REAL_TMUX' -S '$IN' \"\$@\"" > "$TMPROOT/bin/tmux"
OUTPUT=$(apex init)
contains "a tmux without popups is not asked" "no popups" "$OUTPUT"
eq "…and stores nothing" 1 "$(stored; print $?)"

print ""
print "  $PASS passed, $FAIL failed"
(( FAIL == 0 )) || exit 1
