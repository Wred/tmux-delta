#!/usr/bin/env zsh
# A member whose key changes (issue #119): its session is renamed, its pane is
# moved to another session, or it is recovered or relinked into a new pane. Its
# record, inbox and pair have to go along, with no message lost or given twice.
#
# Against a real tmux server on a private socket, because what is under test is
# what tmux says about a pane after such a change. The agent is a copy of perl
# under the name `claude`, which is all that detection goes by, and it takes its
# messages through the inbox, where they can be counted.
#
# Run: tests/apex-move.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/am.XXXXXX")

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}
contains() {
	if [[ $3 == *$2* ]]; then ok "$1"
	else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}
lacks() {
	if [[ $3 != *$2* ]]; then ok "$1"
	else bad "$1" "expected NOT to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi
}

# ─── a server of our own ─────────────────────────────────────────────

REAL_TMUX=$(whence -p tmux)
SOCK="$TMPROOT/s"
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
# Timers are logged instead of armed, so that a test decides when one fires, and
# $TMPROOT/hook runs once, before the command that matches $TMPROOT/on.
print -r -- "#!/bin/sh
if [ \"\$1\" = run-shell ]; then echo \"\$*\" >> '$TMPROOT/timers'; exit 0; fi
if [ -f '$TMPROOT/on' ]; then
  case \"\$*\" in *\"\$(cat '$TMPROOT/on')\"*) rm '$TMPROOT/on'; . '$TMPROOT/hook' ;; esac
fi
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
# A copy, not a link or a script: the process has to be called claude.
cp "$(whence -p perl)" "$BIN/claude"
print -r -- "#!/bin/sh
exec '$BIN/claude' -e 'sleep 600'" > "$BIN/direnv"
print -r -- "#!/bin/sh
exit 1" > "$BIN/gh"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
export XDG_CACHE_HOME="$TMPROOT/cache"
export APEX_RECOVER_NUDGE=0
# By pid: the server on our own socket, and no other.
stop_server() {
	local pid=$(tmux display-message -p '#{pid}' 2>/dev/null)
	[[ $pid == <-> ]] || return 0
	kill $pid
	while kill -0 $pid 2>/dev/null; do sleep 0.05; done
}
trap 'stop_server; rm -rf "$TMPROOT"' EXIT

APEX_ROOT="$XDG_CACHE_HOME/tmux-delta/apex"
MEMBERS="$APEX_ROOT/mgr/members"
EVENTS="$APEX_ROOT/mgr/events.jsonl"
WT="$TMPROOT/wt"; mkdir -p "$WT" "$MEMBERS"

start_server() {
	TMUX= tmux new-session -d -s mgr -x 200 -y 50 zsh -f
	tmux set-option -g default-shell "$(whence -p zsh)"
	tmux set-option -g default-command "zsh -f"
	tmux set-option -t mgr @apex_role manager
	MGR_PANE=$(tmux display-message -p -t mgr '#{pane_id}')
	export TMUX="$SOCK,0,0" TMUX_PANE="$MGR_PANE"
}
start_server

apex() { "$SCRIPTS/tmux-apex.sh" "$@" }
# lib <code> [args] — run <code> with the script's functions, $1… being the args.
lib() {
	local code="$1"; shift
	zsh -fc 'script=$1 code=$2; shift 2; args=("$@"); set --; source "$script" >/dev/null 2>&1
		set -- "${args[@]}"; eval "$code"' x "$SCRIPTS/tmux-apex.sh" "$code" "$@"
}

wait_cmd() {
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ $(tmux display-message -p -t "$1" '#{pane_current_command}') == "$2" ]] && return 0
		sleep 0.1
	done
	print -u2 -- "pane $1 never ran $2"
	return 1
}
start_agent() {
	tmux send-keys -t "$1" "$BIN/claude -e 'sleep 600'" Enter
	wait_cmd "$1" claude
}
kill_agent() {
	kill -9 $(pgrep -P "$(tmux display-message -p -t "$1" '#{pane_pid}')" -x claude)
	wait_cmd "$1" zsh
}

exists() { [[ -f $MEMBERS/$1.json ]] && print yes || print no }
of() { jq -r "$2" "$MEMBERS/$1.json" }
patch() { jq -c "$2" "$MEMBERS/$1.json" > "$TMPROOT/p" && command mv "$TMPROOT/p" "$MEMBERS/$1.json" }
# records [<session>…] — the keys there is a record for.
records() {
	local -a all=("$MEMBERS"/*.json(N:t:r)) out=()
	local s
	for s in "$@"; do out+=(${(M)all:#$s:*}); done
	print -r -- "${(o)out}"
}
count() { records "$@" | wc -w | tr -d ' ' }
inbox() { print -r -- "$APEX_ROOT/mgr/inbox/$1.jsonl" }
# read_inbox <member> — what its agent gets: each message once.
read_inbox() { apex check "$1" 2>/dev/null | sed 's/^\[apex from:[^]]*\] //' || true }
# hook <pane> <verb> — what the agent in <pane> reports.
hook() { ( cd "$WT" && TMUX_PANE=$1 apex event "$2" >/dev/null 2>&1 ) || true }
tick() { apex watch mgr --once >/dev/null 2>&1 || true }
# settle <key> [<key its record is under>] — a turn of it has ended, and the timer
# armed for <key> fires.
settle() {
	patch "${2:-$1}" '.status = "idle" | .seq += 1'
	apex _settle "$1" mgr "$(of "${2:-$1}" .seq)" >/dev/null 2>&1 || true
}
# fire <text> — run the last timer that has it, as tmux would.
fire() {
	local line=$(grep -F -- "$1" "$TMPROOT/timers" | tail -n 1)
	[[ -n $line ]] || { print -u2 -- "no timer for $1"; return 1 }
	( cd "$WT" && zsh -fc "${line#run-shell -b -d * }" >/dev/null 2>&1 ) || true
}
timers() { grep -cF -- "$1" "$TMPROOT/timers" 2>/dev/null || true }
drop() {
	local s
	for s in "$@"; do tmux kill-session -t "=$s" 2>/dev/null || true; done
	command rm -rf "$MEMBERS"/*.json(N) "$APEX_ROOT"/mgr/{inbox,moved} "$TMPROOT/timers"
}

# register <pane> <role> <conversation> — a member with a running agent, which
# has taken a turn.
register() {
	local issue=1 pr="" task=issue:1
	[[ $2 == worker ]] || { issue="" pr=7 task=pr:7 }
	apex _register-member "$1" mgr "$2" $task "$WT" "" "" autonomous claude "" "$issue" "$pr" "$3" >/dev/null 2>&1 || true
	start_agent "$1"
	tmux set-option -p -t "$1" @apex_native_delivery $$
	patch "$(tmux display-message -p -t "$1" '#S'):$1" '.status = "idle" | .seq = 1 | .pinged_seq = 1'
}
# pair <session> [<session of the reviewer>] — a worker and its reviewer in a
# running loop, the reviewer's turn. Sets WP and RP, their panes.
pair() {
	tmux new-session -d -s "$1" -x 200 -y 50 -c "$WT"
	# "=x:", or x can match a window by the start of its name.
	WP=$(tmux display-message -p -t "=$1:" '#{pane_id}')
	register "$WP" worker worker-conv
	if [[ -n ${2:-} ]]; then
		tmux new-session -d -s "$2" -x 200 -y 50 -c "$WT"
		RP=$(tmux display-message -p -t "=$2:" '#{pane_id}')
	else
		RP=$(tmux split-window -t "=$1:" -P -F '#{pane_id}' -c "$WT")
	fi
	register "$RP" reviewer reviewer-conv
	local w="$1:$WP" r="${2:-$1}:$RP"
	local loop='.pair_state = "active" | .pair_pr = "7" | .pair_round = 1 | .pair_max_rounds = 5 | .pair_turn = "reviewer"'
	patch "$w" "$loop | .pair = \"$r\" | .pair_role = \"worker\""
	patch "$r" "$loop | .pair = \"$w\" | .pair_role = \"reviewer\""
}
findings() { patch "$1" ".verdict_round = .pair_round | .verdict_findings = \"$2\" | .verdict_note = \"see the diff\"" }

# ─── 1. a rename during a running loop ───────────────────────────────

print "a session renamed during a running loop, a message unread"
pair a ar
apex send "a:$WP" "first" >/dev/null
eq "the first message is read" first "$(read_inbox "a:$WP")"
apex send "a:$WP" "second" >/dev/null
tmux rename-session -t a a2
hook "$WP" set
eq "one record, under the new name" "a2:$WP" "$(records a a2)"
eq "the same one" "worker 1 working 2" "$(of "a2:$WP" '"\(.role) \(.issue) \(.status) \(.seq)"')"
eq "the partner names the new key" "a2:$WP" "$(of "ar:$RP" .pair)"
eq "the unread message is there, the read one is not" second "$(read_inbox "a2:$WP")"
eq "once" "" "$(read_inbox "a2:$WP")"
eq "and not under the old name either" "" "$(read_inbox "a:$WP")"
hook "$WP" clear
findings "ar:$RP" 2
settle "ar:$RP"
contains "the reviewer's findings reach the worker" "PAIRED REVIEW round 2" "$(read_inbox "a2:$WP")"
eq "whose turn it is" "2 worker active" "$(of "a2:$WP" '"\(.pair_round) \(.pair_turn) \(.pair_state)"')"
settle "a2:$WP"
contains "and the reviewer is asked again" "PAIRED REVIEW round 2" "$(read_inbox "ar:$RP")"
lacks "with nothing stuck" STUCK "$(apex pending)"
eq "still one record each" "a2:$WP ar:$RP" "$(records a a2 ar)"
drop a2 ar

print "\nboth halves in the renamed session, and neither sends a hook"
pair b
apex send "b:$WP" "unread" >/dev/null
findings "b:$RP" 1
tmux rename-session -t b b2
# Its turn ended before the rename, so this is the timer's old key.
settle "b:$RP"
eq "both records have moved" "b2:$WP b2:$RP" "$(records b b2)"
eq "and name each other" "b2:$RP b2:$WP" "$(of "b2:$WP" .pair) $(of "b2:$RP" .pair)"
out=$(read_inbox "b2:$WP")
contains "the worker gets the message from before" unread "$out"
contains "and the findings" "PAIRED REVIEW round 2" "$out"
settle "b:$WP" "b2:$WP"
contains "the loop goes on" "PAIRED REVIEW round 2" "$(read_inbox "b2:$RP")"
lacks "with nothing stuck" STUCK "$(apex pending)"
eq "the roles and the turn are right" "reviewer reviewer" "$(of "b2:$WP" .pair_turn) $(of "b2:$RP" .pair_turn)"
drop b2

print "\na pane moved to another session"
pair c cr
apex send "c:$WP" "unread" >/dev/null
tmux split-window -t c -d
tmux new-session -d -s c2 -x 200 -y 50
tmux join-pane -s "$WP" -t c2
hook "$WP" set
eq "one record" "c2:$WP" "$(records c c2)"
eq "the partner names it" "c2:$WP" "$(of "cr:$RP" .pair)"
eq "the message came along" unread "$(read_inbox "c2:$WP")"
drop c c2 cr

print "\na verdict recorded under the new name"
pair d dr
tmux rename-session -t dr dr2
( cd "$WT" && TMUX_PANE=$RP apex verdict --none >/dev/null 2>&1 ) || true
eq "is on the record" 0 "$(of "dr2:$RP" .verdict_findings 2>/dev/null)"
settle "dr2:$RP"
contains "and ends the loop" "READY FOR HUMAN REVIEW" "$(apex pending)"
drop d dr2

print "\nrenamed, and renamed back"
pair e er
apex send "e:$WP" "one" >/dev/null
tmux rename-session -t e e2; hook "$WP" set
apex send "e2:$WP" "two" >/dev/null
tmux rename-session -t e2 e; hook "$WP" set
apex send "e2:$WP" "three" >/dev/null
eq "one record" "e:$WP" "$(records e e2)"
eq "every message, in order, once" $'one\ntwo\nthree' "$(read_inbox "e:$WP")"
eq "the partner names it" "e:$WP" "$(of "er:$RP" .pair)"
drop e er

print "\nsent to a renamed member that has sent no hook"
pair f fr
tmux rename-session -t f f2
contains "by the old name" "Stored in f2:$WP's inbox" "$(apex send "f:$WP" "by old" 2>&1 || true)"
tmux rename-session -t f2 f3
contains "by a new one" "Stored in f3:$WP's inbox" "$(apex send "f3:$WP" "by new" 2>&1 || true)"
eq "nothing is typed into its pane" "" "$(tmux capture-pane -p -t "$WP" | grep -F 'apex from' || true)"
# Its integration may look first, before any hook.
tmux rename-session -t f3 f4
eq "check gives both" $'by old\nby new' "$(read_inbox "f4:$WP")"
eq "one record" "f4:$WP" "$(records f f2 f3 f4)"
drop f4 fr

print "\na timer armed before the rename"
pair g gr
hook "$WP" clear
tmux rename-session -t g g2
hook "$WP" set; hook "$WP" clear
before=$(wc -l < "$EVENTS")
( cd "$WT" && zsh -fc "$(grep -F "_settle g:" "$TMPROOT/timers" | head -n 1 | sed 's/^run-shell -b -d [0-9]* //')" >/dev/null 2>&1 ) || true
eq "for a turn that is over settles nothing" "$before" "$(wc -l < "$EVENTS")"
fire "_settle g2:"
eq "and the one for the last turn does" idle "$(tail -n 1 "$EVENTS" | jq -r .status)"
drop g2 gr

print "\na member that was removed"
pair h hr
command rm -f "$MEMBERS/h:$WP.json"
tmux rename-session -t h h2
hook "$WP" set; hook "$WP" clear
eq "is not created again by a late hook" "" "$(records h h2)"
drop h2 hr

# ─── 2. who the pane belongs to ──────────────────────────────────────

print "\na dead member from before a tmux restart, with the pane id of a live one"
pair i ir
jq -c '.issue = "99" | .agent_session_id = "other"' "$MEMBERS/i:$WP.json" > "$MEMBERS/aaa:$WP.json"
before=$(<"$MEMBERS/aaa:$WP.json")
tmux rename-session -t i i2
hook "$WP" set
eq "the live one moves" 1 "$(of "i2:$WP" .issue)"
eq "the dead one is left alone" "$before" "$(<"$MEMBERS/aaa:$WP.json")"
tick
contains "and is reported as gone" "session=aaa:$WP" "$(apex pending)"
drop i2 ir

print "\na dead member that had the key the live one gets"
pair j jr
jq -c '.issue = "99" | .agent_session_id = "other"' "$MEMBERS/j:$WP.json" > "$MEMBERS/j2:$WP.json"
tmux rename-session -t j j2
hook "$WP" set
eq "the live one has it" 1 "$(of "j2:$WP" .issue)"
eq "the dead one is kept" "1 99" "$(jq -r .issue "$MEMBERS"/j2:*.json | sort -n | paste -sd' ' -)"
drop j2 jr

print "\nmembers registered before panes carried their key"
pair k kr
tmux set-option -pu -t "$WP" @apex_member
tmux rename-session -t k k2
# What a hook left under the new name, before this was fixed.
print -r -- '{"status":"working","seq":1,"pinged_seq":-1}' > "$MEMBERS/k2:$WP.json"
hook "$WP" notify
eq "one record" "k2:$WP" "$(records k k2)"
eq "the real one" "worker attention 2" "$(of "k2:$WP" '"\(.role) \(.status) \(.seq)"')"
eq "and the pane carries it now" "k2:$WP" "$(tmux show-option -p -t "$WP" -qv @apex_member)"
drop k2 kr

print "\na leftover inbox under the new key"
pair l lr
mkdir -p "$APEX_ROOT/mgr/inbox"
print -r -- '{"at":1,"from":"mgr","text":"[apex from:mgr] for somebody else"}' > "$(inbox "l2:$WP")"
apex send "l:$WP" "mine" >/dev/null
tmux rename-session -t l l2
hook "$WP" set
eq "is not given to this member" mine "$(read_inbox "l2:$WP")"
drop l2 lr

print "\na rename, a hook, and then the agent dies"
pair m mr
patch "m:$WP" '.status = "working" | .pair_state = ""'
tmux rename-session -t m m2
hook "$WP" set
kill_agent "$WP"
tick; tick
out=$(apex pending --mark-delivered)
eq "one ping" 1 "$(print -r -- "$out" | grep -cF "$WP")"
contains "under the new name" "session=m2:$WP" "$out"
tick
eq "and no more" "" "$(apex pending)"
contains "recover offers it, by its old name too" "m2:$WP  — role=worker" "$(apex recover "m:$WP")"
drop m2 mr

# ─── 3. what arrives during the move ─────────────────────────────────

print "\nsent while the member is being moved"
pair n nr
apex send "n:$WP" "before" >/dev/null
tmux rename-session -t n n2
# A sender and a reader that had looked up the old key, and wait for its inbox
# while it is moved.
lib 'apex_lock_acquire "$(apex_inbox_file mgr "$1").lock"; touch "$2"; sleep 1.5
	apex_lock_release "$(apex_inbox_file mgr "$1").lock"' "n:$WP" "$TMPROOT/held" &
while [[ ! -e $TMPROOT/held ]]; do sleep 0.02; done
hook "$WP" set &
sleep 0.3
lib '_inbox_put mgr "$1" mgr "[apex from:mgr] during"' "n:$WP" &
( read_inbox "n:$WP" > "$TMPROOT/got" ) &
wait %2 %3 %4 2>/dev/null || wait
wait
eq "everything arrives once" $'before\nduring' "$({ cat "$TMPROOT/got"; read_inbox "n2:$WP" } | sort)"
eq "in one inbox" "n2:$WP.jsonl" "$(cd "$APEX_ROOT/mgr/inbox" && print -r -- *.jsonl)"
drop n2 nr

print "\nrecord writes while the member is being moved"
pair o or
tmux rename-session -t o o2
lib 'apex_lock_acquire "$(apex_member_lockpath mgr "$1")"; touch "$2"; sleep 1.5
	apex_lock_release "$(apex_member_lockpath mgr "$1")"' "o:$WP" "$TMPROOT/held2" &
while [[ ! -e $TMPROOT/held2 ]]; do sleep 0.02; done
hook "$WP" set &
sleep 0.3
# The partner's half of a relay.
lib 'apex_member_merge mgr "$1" "{\"pair_turn\":\"worker\"}"' "o:$WP" &
wait
eq "the partner's write is not lost" worker "$(of "o2:$WP" .pair_turn)"
eq "nor the member's own" working "$(of "o2:$WP" .status)"
lib 'apex_member_merge_here mgr "$1" "{\"gone\":1}" || true' "o:$WP"
eq "what is only about the old key does not follow" null "$(of "o2:$WP" .gone)"
eq "one record" "o2:$WP" "$(records o o2)"
drop o2 or

print "\na rename while the findings are on their way"
pair p pr
findings "pr:$RP" 2
# Between the reviewer's loop reading the worker's key and its relay.
print -r -- "'$REAL_TMUX' -S '$SOCK' rename-session -t p p2
TMUX_PANE='$WP' '$SCRIPTS/tmux-apex.sh' event set >/dev/null 2>&1" > "$TMPROOT/hook"
print -r -- "#!/bin/sh
[ ! -f '$TMPROOT/hook' ] || { . '$TMPROOT/hook'; rm -f '$TMPROOT/hook'; }
exit 1" > "$BIN/git"; chmod +x "$BIN/git"
settle "pr:$RP"
[[ ! -e $TMPROOT/hook ]] && ok "renamed during the relay" || bad "renamed during the relay" "git was never called"
command rm -f "$BIN/git" "$TMPROOT/hook"
contains "they arrive" "PAIRED REVIEW round 2" "$(read_inbox "p2:$WP")"
eq "the turn too" "2 worker active" "$(of "p2:$WP" '"\(.pair_round) \(.pair_turn) \(.pair_state)"')"
eq "one record" "p2:$WP" "$(records p p2)"
drop p2 pr

print "\nsends, hooks, reads and renames all at once"
# On a loaded machine the default wait runs out, and then a write goes ahead
# unlocked, by design.
export APEX_LOCK_WAIT=60
pair q qr
(
	for i in {1..8}; do
		tmux rename-session -t "q" "q9"; hook "$WP" set
		tmux rename-session -t "q9" "q"; hook "$WP" clear
	done
	touch "$TMPROOT/renamed"
) &
( for i in {1..20}; do apex send "q:$WP" "x$i" >/dev/null 2>>"$TMPROOT/errs" || print "x$i" >> "$TMPROOT/refused"; done ) &
( for i in {1..20}; do apex send "q9:$WP" "y$i" >/dev/null 2>>"$TMPROOT/errs" || print "y$i" >> "$TMPROOT/refused"; done ) &
( while [[ ! -e $TMPROOT/renamed ]]; do read_inbox "q:$WP"; read_inbox "q9:$WP"; done > "$TMPROOT/stream" ) &
wait
{ cat "$TMPROOT/stream"; read_inbox "q:$WP" } | grep . | sort > "$TMPROOT/all"
touch "$TMPROOT/refused"
eq "no message is given twice" "" "$(uniq -d "$TMPROOT/all")"
eq "and every one that was not refused arrives" "$(print -l x{1..20} y{1..20} | grep -vxFf "$TMPROOT/refused" | sort)" "$(<"$TMPROOT/all")"
eq "none was refused" "" "$(<"$TMPROOT/refused")"
eq "one record" 1 "$(count q q9)"
unset APEX_LOCK_WAIT
drop q q9 qr

# ─── 4. recover ──────────────────────────────────────────────────────

# now_on <role> — the key of the record with that role.
now_on() { local f; for f in "$MEMBERS"/*.json; do [[ $(jq -r .role "$f") != $1 ]] || print -r -- "${f:t:r}"; done }
# back — every member's new agent is up, and takes its messages like the last.
back() {
	local k
	for k in "$(now_on worker)" "$(now_on reviewer)"; do
		wait_cmd "${k#*:}" claude
		tmux set-option -p -t "${k#*:}" @apex_native_delivery $$
		[[ $(of "$k" .status) != starting ]] || patch "$k" '.status = "idle" | .seq = 1 | .pinged_seq = 1'
	done
}
# loop_runs — from the reviewer's findings to its next turn and the sign-off.
loop_runs() {
	W=$(now_on worker) R=$(now_on reviewer)
	eq "they name each other" "$R $W" "$(of "$W" .pair) $(of "$R" .pair)"
	findings "$R" 2
	settle "$R"
	contains "the findings reach the worker" "PAIRED REVIEW round 2" "$(read_inbox "$W")"
	settle "$W"
	contains "the fixes reach the reviewer" "PAIRED REVIEW round 2" "$(read_inbox "$R")"
	lacks "nothing is stuck" STUCK "$(apex pending)"
	findings "$R" 0
	settle "$R"
	contains "and the loop ends as it should" "READY FOR HUMAN REVIEW" "$(apex pending)"
}

print "\nrecover of the worker only"
pair r
apex send "r:$WP" "read" >/dev/null; read_inbox "r:$WP" >/dev/null
apex send "r:$WP" "unread" >/dev/null
patch "r:$WP" '.settled_seq = 1 | .spawned_at = 1234'
tmux kill-pane -t "$WP"
apex recover --yes >/dev/null 2>&1 || true
eq "two records, none for the old pane" "2 no" "$(count r) $(exists "r:$WP")"
back
W=$(now_on worker)
eq "the unread message is waiting, once" "unread|" "$(read_inbox "$W")|$(read_inbox "$W")"
eq "it starts afresh, but for when it was spawned" "1234 null" "$(of "$W" '"\(.spawned_at) \(.settled_seq)"')"
loop_runs
drop r

print "\nrecover of the reviewer only"
pair s
apex send "s:$RP" "unread" >/dev/null
tmux kill-pane -t "$RP"
apex recover --yes >/dev/null 2>&1 || true
eq "two records, none for the old pane" "2 no" "$(count s) $(exists "s:$RP")"
back
eq "the unread message is waiting" unread "$(read_inbox "$(now_on reviewer)")"
loop_runs
drop s

print "\nrecover of both"
pair t tr
apex send "t:$WP" "for the worker" >/dev/null
apex send "tr:$RP" "for the reviewer" >/dev/null
tmux kill-session -t t; tmux kill-session -t tr
apex recover --yes >/dev/null 2>&1 || true
eq "two records, none for the old panes" "2 no no" "$(count t tr) $(exists "t:$WP") $(exists "tr:$RP")"
back
eq "each has its message" "for the worker|for the reviewer" "$(read_inbox "$(now_on worker)")|$(read_inbox "$(now_on reviewer)")"
loop_runs
drop t tr

print "\nrecover of a member that exited in a renamed session"
pair u ur
kill_agent "$WP"
tmux rename-session -t u u2
apex recover --yes >/dev/null 2>&1 || true
eq "it stays in that session" "u2|" "${$(now_on worker)%%:*}|$(tmux list-sessions -F '#S' | grep -x u || true)"
back; loop_runs
drop u2 ur

# After a crash, pane ids start over, and a new pane can have the id that a
# member still waiting to be recovered had.
print "\nrecover of both after the tmux server died"
pair v
# The ids the two get on the new server, the worker's first: %1 and %2.
crossed() {
	local w=$(<"$MEMBERS/v:$WP.json") r=$(<"$MEMBERS/v:$RP.json")
	command rm -f "$MEMBERS"/v:*.json
	print -r -- "$w" | jq -c --arg p "v:$2" '.pair = $p' > "$MEMBERS/v:$1.json"
	print -r -- "$r" | jq -c --arg p "v:$1" '.pair = $p' > "$MEMBERS/v:$2.json"
	WP=$1 RP=$2
}
crossed '%1' '%2'
mkdir -p "$APEX_ROOT/mgr/inbox"
for k in "v:$WP" "v:$RP"; do
	print -r -- "{\"at\":1,\"from\":\"mgr\",\"text\":\"[apex from:mgr] for $(of "$k" .role)\"}" > "$(inbox "$k")"
done
stop_server; start_server
out=$(apex recover --yes 2>&1) || true
eq "both are recovered" 2 "$(print -r -- "$out" | grep -c '^Recovered ')"
contains "the one whose key was taken is accounted for" "v:%2" "$out"
eq "one of each" "reviewer worker" "$(jq -r .role "$MEMBERS"/*.json | sort | paste -sd' ' -)"
back
eq "each has its own message" "for worker|for reviewer" "$(read_inbox "$(now_on worker)")|$(read_inbox "$(now_on reviewer)")"
loop_runs
drop v

print "\nrelinked into a pane with the key of its dead partner"
pair w
tmux split-window -t w -d -c "$WT"
tmux kill-pane -t "$WP"; tmux kill-pane -t "$RP"
NP=$(tmux split-window -t w -P -F '#{pane_id}' -c "$WT")
# The reviewer's record, as if its pane had had that id on an earlier server.
command mv "$MEMBERS/w:$RP.json" "$MEMBERS/w:$NP.json"
patch "w:$WP" ".pair = \"w:$NP\""
start_agent "$NP"
( cd "$WT" && TMUX_PANE=$NP apex relink --agent-session worker-conv >/dev/null 2>&1 ) || true
eq "it has the key" worker "$(of "w:$NP" .role)"
R=$(now_on reviewer)
eq "the partner's record is kept" "w:$NP" "$(of "$R" .pair)"
eq "and they name each other" "$R" "$(of "w:$NP" .pair)"
contains "so it can still be recovered" "$R  — role=reviewer" "$(apex recover)"
drop w

# ─── 5. a deferred relay whose sender goes ───────────────────────────

# deferred <session> — the reviewer's findings were typed into the worker's pane
# and never confirmed. The text is still in the input box, and nothing moves.
deferred() {
	pair "$1" "$1r"
	tmux set-option -pu -t "$WP" @apex_native_delivery
	kill_agent "$WP"
	tmux send-keys -t "$WP" "clear; $BIN/claude -e '\$|=1; print \"\\xe2\\x94\\x82 > look   \\xe2\\x94\\x82\\n\"; sleep 600'" Enter
	wait_cmd "$WP" claude
	lib '_pair_defer_arm mgr "$1" "$2" "$2" 1 reviewer look' "$1r:$RP" "$1:$WP"
	local k
	for k in "$1r:$RP" "$1:$WP"; do patch "$k" '.pair_round = 2 | .pair_turn = "worker"'; done
}
# told <member> — the manager hears that it was never sent.
told() {
	local out=$(apex pending --mark-delivered)
	contains "the manager is told" "PAIRED REVIEW STUCK" "$out"
	contains "on a member that is there" "session=$1 " "$out"
	eq "and only once" "" "$(apex pending)"
}

print "\nthe sender of a deferred relay is reaped, the receiver idle"
deferred x
# No worktree, so that there is none to clean up.
patch "xr:$RP" ".worktree = \"$TMPROOT/none\""
tmux kill-session -t xr
apex reap --yes --force >/dev/null 2>&1 || true
eq "the sender is gone" no "$(exists "xr:$RP")"
fire "_pair-defer-check xr:$RP"
told "x:$WP"
contains "saying the relay is still unsent" "still sitting unsent" "$(grep -F pair-stuck "$EVENTS" | tail -n 1)"
eq "the sender is not brought back" no "$(exists "xr:$RP")"
drop x

print "\nthe sender of a deferred relay is recovered"
deferred y
tmux kill-session -t yr
apex recover --yes >/dev/null 2>&1 || true
R=$(now_on reviewer)
fire "_pair-defer-check yr:$RP"
eq "the timer under its old key does nothing" "" "$(apex pending | grep -F STUCK || true)"
eq "it has one of its own" 1 "$(timers "_pair-defer-check $R ")"
fire "_pair-defer-check $R "
told "y:$WP"
drop y yr

print "\nthe sender of a deferred relay is renamed"
deferred z
tmux rename-session -t zr zr2
hook "$RP" set
eq "it has one timer of its own" 1 "$(timers "_pair-defer-check zr2:$RP ")"
eq "both halves name it" "zr2:$RP zr2:$RP" "$(of "z:$WP" .pair_defer_from) $(of "zr2:$RP" .pair_defer_from)"
fire "_pair-defer-check zr2:$RP "
told "z:$WP"
drop z zr2

print "\nthe receiver is renamed"
deferred A
tmux rename-session -t A A2
fire "_pair-defer-check Ar:$RP"
contains "its pane is still looked at" "still sitting unsent in A2:$WP" "$(grep -F pair-stuck "$EVENTS" | tail -n 1)"
told "A2:$WP"
drop A2 Ar

print "\nthe receiver is recovered, on a pane with the same id"
deferred B
# As after a crash, when pane ids start over: the key does not change.
lib '_apex_member_move mgr "$1" "$1"' "B:$WP"
tmux respawn-pane -k -t "$WP" "$BIN/claude -e 'sleep 600'"
wait_cmd "$WP" claude
fire "_pair-defer-check Br:$RP"
contains "an empty input box is not taken for a delivery" "has since gone or moved" "$(grep -F pair-stuck "$EVENTS" | tail -n 1)"
told "B:$WP"
drop B Br

# ─── 6. the next member on a key ─────────────────────────────────────

print "\na member that is removed"
pair C Cr
apex send "C:$WP" "unread" >/dev/null
tmux rename-session -t C C2; hook "$WP" set
lib 'apex_member_remove mgr "$1"' "C2:$WP"
eq "leaves no inbox" "" "$(print -r -- "$APEX_ROOT"/mgr/inbox/C*.jsonl(N))"
eq "and no note of an old key" "" "$(print -r -- "$APEX_ROOT"/mgr/moved/C*(N))"
contains "so a send to it fails" "not running" "$(apex send "C:$WP" hello 2>&1 || true)"
drop C2 Cr

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
