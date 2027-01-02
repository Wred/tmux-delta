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

print "\nthe move of a deferred relay's sender is killed once the records name its new key"
deferred H
tmux rename-session -t "=Hr" now-hr
lib 'functions[_merge]=$functions[apex_member_merge_existing]; integer n=2
	apex_member_merge_existing() { _merge "$@"; (( --n )) || kill -9 $$ }
	_apex_member_move mgr "$1" "$2"' "Hr:$RP" "now-hr:$RP" >/dev/null 2>&1 || true
eq "they do" "now-hr:$RP now-hr:$RP" "$(of "H:$WP" .pair_defer_from) $(of "now-hr:$RP" .pair_defer_from)"
fire "_pair-defer-check Hr:$RP"
fire "_pair-defer-check now-hr:$RP " || true
told "H:$WP"
drop H now-hr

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

print "\na new member on the key of one that was renamed, then died"
# <session>1 is what it was called when it died. Its note still leads there.
was_renamed() {
	tmux new-session -d -s "$1" -x 200 -y 50 -c "$WT"
	WP=$(tmux display-message -p -t "=$1:" '#{pane_id}')
	mkdir -p "$MEMBERS" "$APEX_ROOT/mgr/moved"
	jq -nc --arg wt "$WT" '{role:"worker", worktree:$wt, agent:"claude", issue:"50", review_pr:"", status:"idle",
		seq:3, pinged_seq:3, spawned_at:1, agent_session_id:"dead-conv"}' > "$MEMBERS/$1-1:$WP.json"
	print -rn -- "$1-1:$WP" > "$APEX_ROOT/mgr/moved/$1:$WP"
	# Another command, when the pane has all its options but no record yet.
	print -r -- "TMUX_PANE='$MGR_PANE' '$SCRIPTS/tmux-apex.sh' recover >/dev/null 2>&1" > "$TMPROOT/hook"
	print -r -- "set-option -p -t $WP @apex_task" > "$TMPROOT/on"
}
was_renamed Da
apex _register-member "$WP" mgr worker issue:51 "$WT" "" "" autonomous claude "" 51 "" new-conv >/dev/null 2>&1 || true
[[ ! -e $TMPROOT/on ]] && ok "looked at during the registration" || bad "looked at during the registration" "hook never ran"
eq "the dead one keeps its record" 50 "$(of "Da-1:$WP" .issue)"
eq "the new one has its own" 51 "$(of "Da:$WP" .issue)"
drop Da
was_renamed Db
jq -c '.issue = "52" | .agent_session_id = "db-conv"' "$MEMBERS/Db-1:$WP.json" > "$MEMBERS/Db:%999.json"
start_agent "$WP"
( cd "$WT" && TMUX_PANE=$WP apex relink --agent-session db-conv >/dev/null 2>&1 ) || true
[[ ! -e $TMPROOT/on ]] && ok "looked at during a relink" || bad "looked at during a relink" "hook never ran"
eq "the dead one keeps its record" 50 "$(of "Db-1:$WP" .issue)"
eq "the relinked one has its own" 52 "$(of "Db:$WP" .issue)"
drop Db

# ─── 7. a move that is killed ────────────────────────────────────────

# killed <before|after> <old> <new> — a move that is killed right before, or right
# after, the record gets its new name.
killed() {
	lib 'when=$1 old=$2
		mv() {
			if [[ $2 == */members/$old.json ]]; then
				[[ $when == before ]] || command mv "$@"
				kill -9 $$
			fi
			command mv "$@"
		}
		_apex_member_move mgr "$2" "$3"' "$@" >/dev/null 2>&1 || true
}
# half_moved <before|after> <session> — one message read, one not, and a move to
# <session>2 that was killed.
half_moved() {
	pair "$2" "$2r"
	apex send "$2:$WP" "read" >/dev/null
	read_inbox "$2:$WP" >/dev/null
	apex send "$2:$WP" "unread" >/dev/null
	tmux rename-session -t "=$2" "$2"2
	killed "$1" "$2:$WP" "$2"2":$WP"
}
for when in before after; do
	print "\na move killed $when the record has its new name"
	half_moved $when Ea
	eq "the record is there once" 1 "$(count Ea Ea2)"
	# A sender that had looked up the key before, and waited for the lock.
	lib '_inbox_put mgr "$1" mgr "[apex from:mgr] sent meanwhile"' "Ea:$WP"
	hook "$WP" set
	eq "the message from before and the one sent then arrive" $'unread\nsent meanwhile' "$(read_inbox "Ea2:$WP")"
	eq "once" "" "$(read_inbox "Ea2:$WP")$(read_inbox "Ea:$WP")"
	eq "one record, under the new name" "Ea2:$WP" "$(records Ea Ea2)"
	drop Ea2 Ear

	half_moved $when Eb
	tmux rename-session -t "=Eb2" Eb
	eq "renamed back, the message is there" unread "$(read_inbox "Eb:$WP")"
	eq "once" "" "$(read_inbox "Eb:$WP")"
	hook "$WP" set
	eq "one record, under the old name" "Eb:$WP" "$(records Eb Eb2)"
	drop Eb Ebr

	half_moved $when Ec
	tmux rename-session -t "=Ec2" Ec3
	eq "under a third name, the message is there" unread "$(read_inbox "Ec3:$WP")"
	hook "$WP" set; hook "$WP" clear
	eq "one record, under the third name" "Ec3:$WP" "$(records Ec Ec2 Ec3)"
	findings "Ecr:$RP" 2
	settle "Ecr:$RP"
	contains "the partner still reaches it" "PAIRED REVIEW round 2" "$(read_inbox "Ec3:$WP")"
	drop Ec3 Ecr
done

print "\na new member where a killed move left an inbox"
half_moved after Ed
tmux rename-session -t "=Ed2" Ed
apex _register-member "$WP" mgr worker issue:60 "$WT" "" "" autonomous claude "" 60 "" new-conv >/dev/null 2>&1 || true
eq "the message is not for it" "" "$(read_inbox "Ed:$WP")"
drop Ed Edr

print "\na move that has no room for the inbox"
pair Ee Eer
apex send "Ee:$WP" "unread" >/dev/null
lib 'ln() { return 1 }; cp() { return 1 }; _apex_member_move mgr "$1" "$2"' "Ee:$WP" "Ee2:$WP" >/dev/null 2>&1 || true
eq "does not happen" "Ee:$WP" "$(records Ee Ee2)"
eq "and the message is still there" unread "$(read_inbox "Ee:$WP")"
# Nor when a dead member is on the new key and cannot be set aside.
jq -c '.issue = "88"' "$MEMBERS/Ee:$WP.json" > "$MEMBERS/Ee2:$WP.json"
command mv "$(inbox "Ee:$WP")" "$(inbox "Ee2:$WP")"
command rm -f "$(inbox "Ee:$WP").handled"
lib 'ln() { return 1 }; cp() { return 1 }; _apex_member_move mgr "$1" "$2"' "Ee:$WP" "Ee2:$WP" >/dev/null 2>&1 || true
eq "a dead member there is not overwritten" "1 88" "$(of "Ee:$WP" .issue) $(of "Ee2:$WP" .issue)"
drop Ee Eer

print "\na move on a file system without hard links"
pair Eg Egr
apex send "Eg:$WP" "read" >/dev/null; read_inbox "Eg:$WP" >/dev/null
apex send "Eg:$WP" "unread" >/dev/null
lib 'ln() { return 1 }; _apex_member_move mgr "$1" "$2"' "Eg:$WP" "Eg2:$WP" >/dev/null 2>&1 || true
eq "takes the inbox along too" "Eg2:$WP unread" "$(records Eg Eg2) $(read_inbox "Eg2:$WP")"
drop Eg Eg2 Egr

print "\na disk that is full"
pair Ef Efr
before=$(<"$MEMBERS/Ef:$WP.json")
# full <code> <args> — run it where nothing can be written to a file.
full() { lib 'trap "" XFSZ; ulimit -f 0; '"$1"' && print done || print failed' "${@[2,-1]}" 2>/dev/null }
eq "a write fails" failed "$(full 'apex_member_merge_existing mgr "$1" "{\"status\":\"working\"}"' "Ef:$WP")"
eq "and leaves the record as it was" "$before" "$(<"$MEMBERS/Ef:$WP.json")"
eq "a rename fails, without an inbox too" failed "$(full '_apex_member_move mgr "$1" "$2"' "Ef:$WP" "Ef2:$WP")"
eq "and leaves the record where it was" "Ef:$WP" "$(records Ef Ef2)"
eq "a move with a patch fails" failed "$(full '_apex_member_move mgr "$1" "$2" "{\"status\":\"starting\"}"' "Ef:$WP" "Ef2:$WP")"
eq "nothing is left behind" "" "$(print -l "$APEX_ROOT"/mgr/{members,moved}/.tmp.*(N))"
# When only the record itself cannot be written.
eq "so does one that cannot write the patch" failed \
	"$(lib '_apex_member_write() { return 1 }; _apex_member_move mgr "$1" "$2" "{\"status\":\"starting\"}" && print done || print failed' "Ef:$WP" "Ef2:$WP")"
eq "the conversation is still on record" worker-conv "$(of "Ef:$WP" .agent_session_id)"
drop Ef Efr

# ─── 8. a read while the record moves ────────────────────────────────

# on_jq <text> <command> — run it before the first jq call with <text>, which is
# after the file to read was looked up.
REAL_JQ=$(whence -p jq)
on_jq() {
	print -r -- "$2" > "$TMPROOT/jqhook"
	print -r -- "#!/bin/sh
case \"\$*\" in *'$1'*) if mv '$TMPROOT/jqhook' '$TMPROOT/jqhook.run' 2>/dev/null; then . '$TMPROOT/jqhook.run' </dev/null; fi ;; esac
exec '$REAL_JQ' \"\$@\"" > "$BIN/jq"
	chmod +x "$BIN/jq"
}
# renamed <session> <new name> <pane> — the command that renames a member's session
# and has its record moved.
renamed() {
	print -r -- "'$REAL_TMUX' -S '$SOCK' rename-session -t '=$1' '$2'
'$SCRIPTS/tmux-apex.sh' check --peek '$1:$3' >/dev/null 2>&1"
}
off_jq() {
	command rm -f "$BIN/jq"
	[[ ! -e $TMPROOT/jqhook ]] && ok "moved during the read" || bad "moved during the read" "jq was never called so"
	command rm -f "$TMPROOT"/jqhook*
}

print "\na lookup of a member whose record moves meanwhile"
# The record moves once, to the key it is looked up by or away from it: before the
# first command of the lookup, before the second, and so on to the last.
lookup() {
	lib 'root=$APEX_ROOT/mgr
	apex_lock_acquire() { return 0 }; apex_lock_release() { }; apex_lock_retire() { }
	functions[_file]=$functions[apex_member_file]
	apex_member_file() { step; _file "$@" }
	step() {
		(( ++n >= at )) && mkdir "$root/moved-at-$1$at" 2>/dev/null || return 0
		apex_member_rekey mgr "$from" "$to" >/dev/null 2>&1
	}
	for from to in "Fz:%901" "Fy:%901" "Fy:%901" "Fz:%901"; do
		for at in {1..40}; do
			rm -rf "${root:?}"/moved "${root:?}"/moved-at-*(N) "${root:?}"/members/F[yz]:%901.json(N)
			# inbox too, as taking its lock would.
			mkdir -p "$root/members" "$root/inbox"
			print "{\"agent\":\"claude\"}" > "$root/members/$to.json"
			# There before, so that each of the keys leads to the other.
			apex_member_rekey mgr "$to" "$from" >/dev/null 2>&1
			n=0 found=no
			trap step DEBUG
			if apex_member_exists mgr "Fz:%901"; then found=yes; fi
			trap - DEBUG
			[[ -n $root/moved-at-*(#qN) ]] || break
			print "$found"
		done
	done
	rm -rf "${root:?}"/moved "${root:?}"/moved-at-*(N) "${root:?}"/members/F[yz]:%901.json(N)'
}
out=$(lookup)
eq "moved at several points of it" yes "$( (( ${(w)#out} > 6 )) && print yes || print "no: $out")"
eq "it is never said to be gone" yes "$(print -r -- "$out" | sort -u | paste -sd' ' -)"

print "\na send that reads the agent while the record moves"
pair Fa Far
on_jq "--arg k agent " "$(renamed Fa Fa2 "$WP")"
out=$(apex send "Fa:$WP" "hello" 2>&1 || true)
off_jq
lacks "is not typed into the pane" "Delivered to" "$out"
eq "but stored" hello "$(read_inbox "Fa2:$WP")"
drop Fa2 Far

for field in seq pair_turn pair; do
	print "\na turn that ends, its $field read while the record moves"
	pair Fb Fbr
	findings "Fbr:$RP" 2
	on_jq "--arg k $field " "$(renamed Fbr Fbr2 "$RP")"
	patch "Fbr:$RP" '.status = "idle" | .seq = 2'
	apex _settle "Fbr:$RP" mgr 2 >/dev/null 2>&1 || true
	off_jq
	contains "the findings still reach the worker" "PAIRED REVIEW round 2" "$(read_inbox "Fb:$WP")"
	drop Fb Fbr2
done

print "\na hook that reads what is open while the record moves"
pair Fc Fcr
on_jq ".claude.prompts // []" "$(renamed Fc Fc2 "$WP")"
eq "finds the member" yes "$(lib '_claude_event mgr "$1" set "{}" && print yes || print no' "Fc:$WP")"
off_jq
drop Fc2 Fcr

print "\na session start that reads the status while the record moves"
pair Fd Fdr
patch "Fd:$WP" '.status = "attention"'
on_jq 'if $s and .status' "$(renamed Fd Fd2 "$WP")"
lib '_apex_member_back mgr "$1" true' "Fd:$WP" >/dev/null 2>&1 || true
off_jq
eq "clears what an earlier agent had open" idle "$(of "Fd2:$WP" .status)"
drop Fd2 Fdr

print "\ntwo hooks that relink the same pane"
tmux new-session -d -s Fe -x 200 -y 50 -c "$WT"
WP=$(tmux display-message -p -t "=Fe:" '#{pane_id}')
start_agent "$WP"
mkdir -p "$MEMBERS"
jq -nc --arg wt "$WT" '{role:"worker", worktree:$wt, agent:"claude", issue:"1", review_pr:"", status:"idle",
	seq:3, pinged_seq:3, spawned_at:1, agent_session_id:"fe-conv"}' > "$MEMBERS/Fe:%999.json"
relink="cd '$WT' && TMUX_PANE='$WP' '$SCRIPTS/tmux-apex.sh' relink --agent-session fe-conv >/dev/null 2>&1"
on_jq '.role // "worker"' "$relink"
( eval "$relink" ) || true
off_jq
eq "one record" "Fe:$WP" "$(records Fe)"
eq "and the pane has its role and task" "worker issue:1" \
	"$(tmux show-option -p -t "$WP" -qv @apex_role) $(tmux show-option -p -t "$WP" -qv @apex_task)"
drop Fe

# ─── 9. reap ─────────────────────────────────────────────────────────

# Real worktrees, because what is asked is whether they are still there.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
	GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q --bare "$TMPROOT/remote.git"
git init -q "$TMPROOT/repo"
git -C "$TMPROOT/repo" commit -q --allow-empty -m init
git -C "$TMPROOT/repo" remote add origin "$TMPROOT/remote.git"
# in_worktree <name> <member>… — give them a clean, pushed worktree. Sets TREE.
in_worktree() {
	TREE="$TMPROOT/$1"
	git -C "$TMPROOT/repo" worktree add -q -b "$1" "$TREE" >/dev/null 2>&1
	git -C "$TREE" push -q origin "$1" 2>/dev/null
	shift
	local m
	for m in "$@"; do patch "$m" ".worktree = \"$TREE\""; done
}
# From the repo, as the manager does: gwtrm works on the one it is called in.
reap() { ( cd "$TMPROOT/repo" && apex reap --yes 2>&1 ) || true }
pane() { tmux list-panes -a -F '#{pane_id}' | grep -xF -- "$1" || true }
there() { [[ -d $1 ]] && print yes || print no }

# No session name here begins with another's, except where that is the point.

print "\nreap of a dead member"
pair Ga rev-ga
in_worktree tree-ga "Ga:$WP"
tmux kill-session -t "=Ga"
contains "takes it" "Reaped Ga:$WP" "$(reap)"
eq "and its worktree" no "$(there "$TREE")"
drop rev-ga

print "\na renamed member that may be one of two"
pair Gb Gbr
in_worktree tree-gb "Gb:$WP" "Gbr:$RP"
# A dead one from before tmux restarted, with the same pane id and the same task,
# and a pane from before panes carried their key.
jq -c 'del(.pair)' "$MEMBERS/Gb:$WP.json" > "$MEMBERS/Gold:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
tmux rename-session -t "=Gb" Gb2
hook "$WP" set
out=$(reap)
eq "its pane is left alone" "$WP" "$(pane "$WP")"
eq "its worktree too" yes "$(there "$TREE")"
eq "and its record" yes "$(exists "Gb:$WP")"
contains "reap says why" "Gb:$WP  — UNCLEAR" "$out"
contains "of the dead one as well" "Gold:$WP  — UNCLEAR" "$out"
out=$(apex recover 2>&1 || true)
contains "recover leaves it alone too" "Gb:$WP  — UNCLEAR" "$out"
lacks "and offers no second agent" "recoverable" "$out"
eq "status does not call it dead" true "$(apex status --json | jq -r --arg s "Gb:$WP" '[.. | objects | select(.session? == $s) | .alive | values][0]')"
contains "status --json has it too" "UNCLEAR" "$(apex status --json | jq -r --arg s "Gb:$WP" '.members[] | select(.session == $s) | .unclear')"
out=$(apex status 2>&1)
contains "status shows it in the table" "UNCLEAR" "$(grep "^Gb:$WP  *worker" <<< "$out")"
line=$(grep "^  Gb:$WP  — UNCLEAR" <<< "$out" || true)
contains "and names the pane and its session" "pane $WP, now in session Gb2," "$line"
eval "${line##*If it is this one: }"
hook "$WP" set
eq "the command it gives makes it clear" "Gb2:$WP" "$(records Gb Gb2)"
lacks "for both" "UNCLEAR" "$(apex status 2>&1)"
contains "so that the dead one can go" "Gold:$WP" "$(apex reap 2>&1)"
drop Gb2 Gbr

print "\na renamed member, and a dead one with its pane id and another task"
pair Gl rev-gl
in_worktree tree-gl "Gl:$WP"
jq -c ".issue = \"99\" | .worktree = \"$TMPROOT/none\" | del(.pair)" "$MEMBERS/Gl:$WP.json" > "$MEMBERS/earlier:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
tmux rename-session -t "=Gl" now-gl
lacks "is clear from the task" "UNCLEAR" "$(apex reap 2>&1)"
eq "and moves" "now-gl:$WP" "$(records Gl now-gl)"
drop now-gl rev-gl

print "\na member whose session gets the name of that dead one"
pair Gm rev-gm
in_worktree tree-gm "Gm:$WP"
jq -c ".issue = \"99\" | .worktree = \"$TMPROOT/none\" | del(.pair)" "$MEMBERS/Gm:$WP.json" > "$MEMBERS/earlier:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
tmux rename-session -t "=Gm" earlier
out=$(reap)
lacks "is not taken for it" "Reaped Gm" "$out"
eq "it keeps its task" 1 "$(of "earlier:$WP" .issue)"
eq "its worktree" yes "$(there "$TREE")"
eq "and its pane" "$WP" "$(pane "$WP")"
contains "the dead one goes, under the key it was set aside by" "Reaped earlier:$WP-dead" "$(reap)"
drop earlier rev-gm

print "\nthe same, when the pane does not say what its task is"
pair Gn rev-gn
in_worktree tree-gn "Gn:$WP"
jq -c ".issue = \"99\" | .worktree = \"$TMPROOT/none\" | del(.pair)" "$MEMBERS/Gn:$WP.json" > "$MEMBERS/earlier:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
tmux set-option -pu -t "$WP" @apex_task
tmux rename-session -t "=Gn" earlier
hook "$WP" set
contains "the name is no proof" "Gn:$WP  — UNCLEAR" "$(reap)"
eq "nothing is moved" 1 "$(of "Gn:$WP" .issue)"
eq "or removed" yes "$(there "$TREE")"
drop earlier rev-gn

print "\nwhat a record says of a pane's task"
mkdir -p "$MEMBERS"
out=""
for r in '"issue":"1"' '"issue":"12"' '"review_pr":"1"' '"issue":"1","review_pr":"7"' '"issue":"","review_pr":""'; do
	print -r -- "{$r}" > "$MEMBERS/Go:%1.json"
	out+=" $(lib '_apex_same_task mgr "Go:%1" issue:1')-$(lib '_apex_same_task mgr "Go:%1" ""')"
done
print -r -- '{"issue":' > "$MEMBERS/Go:%1.json"
eq "the same, another, or nothing" " yes- no- no- yes- - -" \
	"$out $(lib '_apex_same_task mgr "Go:%1" issue:1' 2>&1)-"
drop Go

print "\na member from before panes carried their key, not renamed yet"
pair Gc Gcr
jq -c 'del(.pair)' "$MEMBERS/Gc:$WP.json" > "$MEMBERS/Gold:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
hook "$WP" set
eq "gets it from its next hook" "Gc:$WP" "$(tmux show-option -p -t "$WP" -qv @apex_member)"
tmux rename-session -t "=Gc" Gc2
hook "$WP" set
eq "so that a rename is clear" "Gc2:$WP yes" "$(records Gc Gc2) $(exists "Gold:$WP")"
drop Gc2 Gcr

print "\nthe dead half of a pair, its session renamed since"
pair Gd
in_worktree tree-gd "Gd:$WP" "Gd:$RP"
tmux kill-pane -t "$RP"
tmux rename-session -t "=Gd" now-gd
hook "$WP" set
out=$(reap)
eq "is reaped" no "$(exists "Gd:$RP")"
eq "the live half keeps the worktree" yes "$(there "$TREE")"
contains "reap says so" "now-gd:$WP is using it" "$out"
eq "and its pane" "$WP" "$(pane "$WP")"
drop now-gd

print "\nthe dead half of a pair, the live half moving while reap looks"
pair Gi
in_worktree tree-gi "Gi:$WP" "Gi:$RP"
tmux kill-pane -t "$RP"
on_jq ".worktree // empty" "$(renamed Gi now-gi "$WP")"
eq "it is seen to use the worktree" "now-gi:$WP" "$(lib '_worktree_user "$1" "$2"' "$TREE" "Gi:$RP")"
off_jq
eq "and is alive by the key it had" yes "$(lib '_member_alive_elsewhere mgr "$1" && print yes || print no' "Gi:$WP")"
drop now-gi

print "\na member from before panes carried their key, moving while it is looked up"
pair Gj rev-gj
tmux set-option -pu -t "$WP" @apex_member
eq "is found" "now-gj:$WP" "$(lib 'functions[_reg]=$functions[_apex_registered]
	_apex_registered() {
		if mkdir "$3/once" 2>/dev/null; then apex_member_rekey mgr "Gj:$pane" "now-gj:$pane"; fi
		_reg "$1" "$2"
	}
	pane=$1; functions[_apex_registered]=${functions[_apex_registered]//\$3/$2}
	_apex_pane_member mgr "$pane"' "$WP" "$TMPROOT")"
drop Gj rev-gj

print "\nthe dead half of a pair, the live half one of two"
pair Gg
in_worktree tree-gg "Gg:$WP" "Gg:$RP"
tmux kill-pane -t "$RP"
jq -c '.worktree = "" | del(.pair)' "$MEMBERS/Gg:$WP.json" > "$MEMBERS/Gold:$WP.json"
tmux set-option -pu -t "$WP" @apex_member
tmux rename-session -t "=Gg" now-gg
contains "is reaped" "Reaped Gg:$RP" "$(reap)"
eq "the worktree is kept, as it may be in use" yes "$(there "$TREE")"
drop now-gg

print "\na dead member whose pane id is another's now"
pair Ge Ger
jq -c ".issue = \"77\" | .worktree = \"$TMPROOT/none\" | del(.pair)" "$MEMBERS/Ge:$WP.json" > "$MEMBERS/Gold:$WP.json"
contains "is reaped" "Reaped Gold:$WP" "$(reap)"
eq "the other's pane is left alone" "$WP" "$(pane "$WP")"
drop Ge Ger

print "\na dead member whose session name another one begins with"
pair Gf rev-gf
patch "Gf:$WP" ".worktree = \"$TMPROOT/none\""
tmux new-session -d -s Gf-notes -x 200 -y 50
tmux kill-session -t "=Gf"
contains "is reaped" "Reaped Gf:$WP" "$(reap)"
eq "the other session is left alone" Gf-notes "$(tmux list-sessions -F '#S' | grep -x Gf-notes || true)"
drop Gf-notes rev-gf

# made <session> <dir> — mark it as one tmux-delta made for that directory.
made() { tmux set-option -t "=$1:" @delta_session_dir "${2:A}" }
# rooted <worktree> <session>… — a pair in sessions made in their worktree, each
# marked as tmux-delta's and with an editor pane, and then renamed to now-<session>.
rooted() {
	in_worktree "$1"
	WT=$TREE pair "${@[2,-1]}"
	local s
	for s in "${@[2,-1]}"; do
		made "$s" "$TREE"
		tmux split-window -d -t "=$s:" -c "$TREE"
		tmux rename-session -t "=$s" "now-$s"
	done
	hook "$WP" set; hook "$RP" set
}
sessions() { tmux list-sessions -F '#S' | grep -xF -e "$1" -e "${2:-$1}" | paste -sd' ' - }

print "\na live member in another window of a dead one's session"
rooted tree-gh Gh
# One that does not say which worktree it is in.
patch "now-Gh:$RP" '.worktree = ""'
tmux break-pane -d -s "$RP" -t "=now-Gh:"
tmux kill-pane -t "$WP"
out=$(reap)
contains "the dead one is reaped" "Reaped now-Gh:$WP" "$out"
eq "the session is kept for the other" "$RP" "$(pane "$RP")"
eq "and the worktree" yes "$(there "$TREE")"
contains "reap says so" "Kept the worktree of now-Gh:$WP" "$out"
drop now-Gh

# alone <member> — its partner was reaped before.
alone() { command rm -f "$MEMBERS/$1.json" }
# reap_merged — reap, with the PR of every member merged.
reap_merged() {
	( cd "$TMPROOT/repo" && lib '_reap_live_pr_state() { jq -c ".pr_state = \"MERGED\"" <<< "$1" }
		_cmd_reap --yes' 2>&1 ) || true
}

print "\na finished member whose session was renamed"
rooted tree-gp Gp
tmux kill-pane -t "$RP"; alone "now-Gp:$RP"
contains "is reaped" "Reaped now-Gp:$WP" "$(reap_merged)"
eq "the worktree goes" no "$(there "$TREE")"
eq "and the session" "" "$(sessions now-Gp)"
drop now-Gp

print "\na finished pair with a session each, both renamed"
rooted tree-gq Gq rev-gq
eq "two sessions" "now-Gq now-rev-gq" "$(sessions now-Gq now-rev-gq)"
out=$(reap_merged)
eq "the worktree goes" no "$(there "$TREE")"
eq "and both sessions" "" "$(sessions now-Gq now-rev-gq)"
lacks "nothing is said to be kept" "Kept" "$out"
drop now-Gq now-rev-gq

ln -s "$TMPROOT" "$TMPROOT/link"
for when in there missing; do
	print "\na finished member whose pane was joined into another session, its worktree $when"
	rooted tree-gr-$when Gr
	tmux kill-pane -t "$RP"; alone "now-Gr:$RP"
	tmux new-session -d -s mine -x 200 -y 50 -c "$TMPROOT"
	OWN=$(tmux display-message -p -t "=mine:" '#{pane_id}')
	tmux join-pane -d -s "$WP" -t "=mine:"
	hook "$WP" set
	eq "its key names that session" "mine:$WP" "$(records mine)"
	[[ $when == there ]] || command mv "$TREE" "$TREE.away"
	contains "is reaped" "Reaped mine:$WP" "$(reap_merged)"
	eq "its worktree is gone" no "$(there "$TREE")"
	eq "its own pane is closed" "" "$(pane "$WP")"
	eq "the session and its other pane stay" "mine $OWN" "$(sessions mine) $(pane "$OWN")"
	drop mine now-Gr
done

print "\na dead member whose pane was joined into the session of another one"
rooted tree-gs Gs
tmux kill-pane -t "$RP"
alone "now-Gs:$RP"
GS=$TREE
tmux new-session -d -s host -x 200 -y 50 -c "$WT"
HOST=$(tmux display-message -p -t "=host:" '#{pane_id}')
register "$HOST" worker host-conv
tmux join-pane -d -s "$WP" -t "=host:"
hook "$WP" set
tmux kill-pane -t "$WP"
contains "is reaped" "Reaped host:$WP" "$(reap)"
eq "with its worktree" no "$(there "$GS")"
eq "the other one is left alone" "host:$HOST $HOST" "$(records host) $(pane "$HOST")"
drop host now-Gs

print "\na session made in the worktree by way of a symlink"
in_worktree tree-gt
WT="$TMPROOT/link/tree-gt" pair Gt
patch "Gt:$WP" ".worktree = \"$TREE\""
made Gt "$TMPROOT/link/tree-gt"
tmux split-window -d -t "=Gt:" -c "$TREE"
tmux kill-pane -t "$WP"; tmux kill-pane -t "$RP"; alone "Gt:$RP"
reap >/dev/null
eq "goes with it" "no " "$(there "$TREE") $(sessions Gt)"
drop Gt

# no_room <inbox|note> — the next move cannot write that.
no_room() {
	if [[ $1 == note ]]; then
		command rm -rf "$APEX_ROOT/mgr/moved"; print > "$APEX_ROOT/mgr/moved"
	else
		print -r -- "#!/bin/sh
exit 1" > "$BIN/ln"
		print -r -- "#!/bin/sh
rm -f '$BIN/ln' '$BIN/cp'; exit 1" > "$BIN/cp"
		chmod +x "$BIN/ln" "$BIN/cp"
	fi
}
for what in inbox note; do
	print "\na live member whose move has no room for the $what"
	pair Gu rev-gu
	in_worktree tree-gu-$what "Gu:$WP"
	apex send "Gu:$WP" "unread" >/dev/null
	tmux rename-session -t "=Gu" now-gu
	no_room $what
	hook "$WP" set
	eq "its hook is counted under the key it has" "Gu:$WP 2" "$(records Gu now-gu) $(of "Gu:$WP" .seq)"
	[[ $what == inbox ]] || command rm -f "$APEX_ROOT/mgr/moved"
	hook "$WP" clear
	eq "the next hook moves it" "now-gu:$WP 3" "$(records Gu now-gu) $(of "now-gu:$WP" .seq)"
	eq "the message is there" unread "$(read_inbox "now-gu:$WP")"
	lacks "reap leaves it alone" "Reaped" "$(reap)"
	eq "and its worktree" yes "$(there "$TREE")"
	drop now-gu rev-gu
done

print "\na dead member on the new key, and no room to set it aside"
pair Gv rev-gv
jq -c '.issue = "88" | .seq = 50 | del(.pair)' "$MEMBERS/Gv:$WP.json" > "$MEMBERS/now-gv:$WP.json"
mkdir -p "$APEX_ROOT/mgr/inbox"; print '{"text":"old"}' > "$(inbox "now-gv:$WP")"
tmux rename-session -t "=Gv" now-gv
no_room inbox
hook "$WP" set
eq "the hook is not counted for the dead one" "50 2" "$(of "now-gv:$WP" .seq) $(of "Gv:$WP" .seq)"
hook "$WP" clear
eq "the next hook moves both" "1 3 88" "$(of "now-gv:$WP" .issue) $(of "now-gv:$WP" .seq) $(of "now-gv:$WP-dead" .issue)"
drop now-gv rev-gv

print "\na relink that has no room"
tmux new-session -d -s Gw -x 200 -y 50 -c "$WT"
WP=$(tmux display-message -p -t "=Gw:" '#{pane_id}')
mkdir -p "$MEMBERS" "$APEX_ROOT/mgr/inbox"
jq -nc --arg wt "$WT" '{role:"worker", worktree:$wt, agent:"claude", issue:"1", review_pr:"", status:"idle",
	seq:3, pinged_seq:3, spawned_at:1, agent_session_id:"gw-conv"}' > "$MEMBERS/Gw:%999.json"
print '{"text":"unread"}' > "$(inbox "Gw:%999")"
no_room inbox
relink() { ( cd "$WT" && TMUX_PANE=$WP apex relink --agent-session gw-conv >/dev/null 2>&1 ) || true }
relink
eq "leaves the record as it was" "Gw:%999" "$(records Gw)"
eq "and the pane says whose it is" "worker Gw:%999" \
	"$(tmux show-option -p -t "$WP" -qv @apex_role) $(tmux show-option -p -t "$WP" -qv @apex_member)"
relink
eq "the next one does it" "Gw:$WP unread" "$(records Gw) $(read_inbox "Gw:$WP")"
drop Gw

print "\na recover that has no room"
pair Gx rev-gx
apex send "Gx:$WP" "unread" >/dev/null
tmux kill-session -t "=Gx"
no_room inbox
contains "says so" "could not move the record of Gx:$WP" "$(apex recover --yes 2>&1 || true)"
eq "leaves one record, as it was" "Gx:$WP" "$(records Gx)"
eq "and no second agent" "" "$(tmux list-panes -s -t "=Gx" -F '#{pane_current_command}' | grep -x claude || true)"
apex recover --yes >/dev/null 2>&1 || true
eq "the next one does it" "1 unread" "$(count Gx) $(read_inbox "$(records Gx)")"
drop Gx rev-gx

print "\na recover whose agent is faster, and moves the record itself"
pair Gy rev-gy
apex send "Gy:$WP" "unread" >/dev/null
tmux kill-session -t "=Gy"
# The hook makes the pane itself, so that the agent runs once it is there.
print -r -- "split-window" > "$TMPROOT/on"
print -r -- "p=\$('$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\")
( cd '$WT' && TMUX_PANE=\$p '$SCRIPTS/tmux-apex.sh' relink --agent-session worker-conv >'$TMPROOT/relinked' 2>&1 )
echo \"\$p\"; exit 0" > "$TMPROOT/hook"
contains "is a recover like any other" "Recovered Gy:" "$(apex recover --yes 2>&1 || true)"
eq "relinked meanwhile" yes "$([[ -e $TMPROOT/relinked ]] && print yes || print no)"
W=$(records Gy)
eq "one record, of a pane that is there" "${W#*:}" "$(pane "${W#*:}")"
eq "the message is there" unread "$(read_inbox "$W")"
drop Gy rev-gy

# ─── what a failed move leaves behind (issue #123) ───────────────────

# made_of <file> — is it there?
made_of() { [[ -e $1 ]] && print yes || print no }
# can_move — the note can be written again.
can_move() { command rm -f "$APEX_ROOT/mgr/moved" }

# An integration looks at the inbox under the name its session has now, and reads
# it again at once when that file is written.
print "\na move that fails leaves no copy of the inbox"
pair Ha Har
apex send "Ha:$WP" "unread" >/dev/null
tmux rename-session -t "=Ha" now-ha
no_room note
eq "a check reads the message" unread "$(read_inbox "now-ha:$WP")"
eq "nothing is under the new name" "no no" \
	"$(made_of "$(inbox "now-ha:$WP")") $(made_of "$(inbox "now-ha:$WP").handled")"
eq "the inbox and what was read of it stay where they were" "1 1" \
	"$(wc -l < "$(inbox "Ha:$WP")" | tr -d ' ') $(<"$(inbox "Ha:$WP").handled")"
apex send "now-ha:$WP" "later" >/dev/null
eq "a message sent meanwhile arrives, once" "later|" \
	"$(read_inbox "now-ha:$WP")|$(read_inbox "now-ha:$WP")"
apex send "now-ha:$WP" "last" >/dev/null
can_move
eq "the move that works takes along what is unread, and no more" last "$(read_inbox "now-ha:$WP")"
eq "under the new name" "now-ha:$WP" "$(records Ha now-ha)"
drop now-ha Har

# What is under the new key is then the only inbox, and no copy.
print "\na second move of a member that has moved"
pair Hg Hgr
apex send "Hg:$WP" "unread" >/dev/null
tmux rename-session -t "=Hg" now-hg
hook "$WP" set
lib 'apex_member_rekey mgr "$1" "$2"' "Hg:$WP" "now-hg:$WP" >/dev/null 2>&1 || true
eq "leaves its inbox" unread "$(read_inbox "now-hg:$WP")"
drop now-hg Hgr

# When a lock could not be had, what is under either key may be another move's.
print "\na move that cannot have all its locks"
pair Hf Hfr
apex send "Hf:$WP" "unread" >/dev/null
tmux rename-session -t "=Hf" now-hf
print another > "$(inbox "now-hf:$WP")"
for lock in '*/.rekey.lock' "*/inbox/Hf:$WP.*" "*/inbox/now-hf:$WP.*" "*/.Hf:$WP.*" "*/.now-hf:$WP.*"; do
	eq "fails without $lock" "failed, 0 held" "$(lib 'not=$3
		functions[_acquire]=$functions[apex_lock_acquire]
		apex_lock_acquire() { [[ $1 != ${~not} ]] && _acquire "$@" }
		_apex_member_move mgr "$1" "$2" && print -n moved || print -n failed
		print ", ${#APEX_LOCK_FD} held"' "Hf:$WP" "now-hf:$WP" "$lock")"
done
eq "each time, the lock is logged" \
	".rekey.lock Hf:$WP.jsonl.lock now-hf:$WP.jsonl.lock .Hf:$WP.lock .now-hf:$WP.lock" \
	"$(tail -n 5 "$EVENTS" | jq -r 'select(.event == "lock_timeout" and .move) | .file' | paste -sd' ' -)"
eq "the record is where it was" "Hf:$WP" "$(records Hf now-hf)"
eq "what is under the new key is not touched" another "$(<"$(inbox "now-hf:$WP")")"
eq "the message arrives" unread "$(read_inbox "now-hf:$WP")"
drop now-hf Hfr

print "\na recover of a live member that cannot be moved"
pair Hb Hbr
tmux rename-session -t "=Hb" now-hb
no_room note
out=$(apex recover 2>&1 || true)
lacks "does not list it" "Hb:$WP  — role" "$out"
contains "there being nothing else" "Nothing to recover" "$out"
# One whose agent has exited is to be recovered, renamed or not.
kill_agent "$WP"
out=$(apex recover 2>&1 || true)
contains "but does once its agent is gone" "its agent has exited" "$out"
can_move
drop now-hb Hbr

print "\na recover that cannot move the record of an exited agent"
pair Hc Hcr
apex send "Hc:$WP" "unread" >/dev/null
tmux set-option -t "=Hc:" @agent_pane "$WP"
kill_agent "$WP"
no_room inbox
contains "says so" "could not move the record of Hc:$WP" "$(apex recover --yes 2>&1 || true)"
eq "leaves @agent_pane on the pane it named" "$WP" "$(tmux show-option -t "=Hc:" -qv @agent_pane)"
drop Hc Hcr

print "\na recover that cannot move the record, into a session it made"
pair Hd rev-hd
apex send "Hd:$WP" "unread" >/dev/null
tmux kill-session -t "=Hd"
no_room inbox
contains "says so" "could not move the record of Hd:$WP" "$(apex recover --yes 2>&1 || true)"
eq "leaves @agent_pane unset" "" "$(tmux show-option -t "=Hd:" -qv @agent_pane)"
apex recover --yes >/dev/null 2>&1 || true
W=$(records Hd)
eq "the next one names the new pane" "${W#*:}" "$(tmux show-option -t "=Hd:" -qv @agent_pane)"
drop Hd rev-hd

print "\nreap of a renamed member without messages"
pair He rev-he
in_worktree tree-he "He:$WP"
tmux rename-session -t "=He" now-he
hook "$WP" set
tmux kill-session -t "=now-he"
contains "takes it" "Reaped now-he:$WP" "$(reap)"
eq "and leaves no lock of its inbox" "" "$(print -r -- "$APEX_ROOT"/mgr/inbox/*-he:"$WP".jsonl*(ND:t))"
drop rev-he

# ─── a move that hangs (issue #143) ──────────────────────────────────

# A process stops between two steps, until another one is done. UNTIL is, for lib
# too, `until_any <file>…`: wait until one of them is there, but not forever.
UNTIL='until_any() {
	local i f
	for i in {1..600}; do
		for f in "$@"; do [[ ! -e $f ]] || return 0; done
		sleep 0.05
	done
}
'
eval "$UNTIL"
H="$TMPROOT/hung"
# unread <session> — a member with an unread message, its session renamed to
# now-<session> and its record not moved yet.
unread() {
	pair "$1" "rev-$1"
	apex send "$1:$WP" "unread" >/dev/null
	tmux rename-session -t "=$1" "now-$1"
	command rm -rf "$H"; mkdir -p "$H"
}
# arrives <session> [<text>] — what was sent is there, once, and so is the member.
arrives() {
	eq "the message arrives" "${2:-unread}" "$(read_inbox "now-$1:$WP")"
	eq "once" "" "$(read_inbox "now-$1:$WP")$(read_inbox "$1:$WP")"
	eq "one record, under the new name" "now-$1:$WP" "$(records "$1" "now-$1")"
	drop "now-$1" "rev-$1"
}

print "\na move that hangs after its copy and then fails, and a second one meanwhile"
unread Ia
( lib "$UNTIL"'H=$3; functions[_write]=$functions[apex_write_atomic]
	apex_write_atomic() {
		[[ $1 == */moved/* ]] || { _write "$@"; return }
		touch "$H/hangs"; until_any "$H/copied" "$H/second"
		return 1
	}
	_apex_member_move mgr "$1" "$2"' "Ia:$WP" "now-Ia:$WP" "$H" >/dev/null 2>&1 || true
	touch "$H/first" ) &
until_any "$H/hangs"
# It has its copy and is about to move the record when the first one cleans up.
lib "$UNTIL"'old=$1 H=$3 APEX_LOCK_WAIT=1
	mv() {
		[[ $2 != */members/$old.json ]] || { touch "$H/copied"; until_any "$H/first" }
		command mv "$@"
	}
	_apex_member_move mgr "$1" "$2"' "Ia:$WP" "now-Ia:$WP" "$H" >/dev/null 2>&1 || true
touch "$H/second"
wait
arrives Ia

print "\na move that hangs before it clears the new key, and a second one meanwhile"
unread Ib
lib "$UNTIL"'new=$2 H=$3
	rm() {
		[[ -e $H/hangs || "$*" != *"/inbox/$new.jsonl "* ]] || { touch "$H/hangs"; until_any "$H/second" }
		command rm "$@"
	}
	_apex_member_move mgr "$1" "$2"' "Ib:$WP" "now-Ib:$WP" "$H" >/dev/null 2>&1 &
until_any "$H/hangs"
lib 'APEX_LOCK_WAIT=1; _apex_member_move mgr "$1" "$2"' "Ib:$WP" "now-Ib:$WP" >/dev/null 2>&1 || true
touch "$H/second"
wait
arrives Ib

# The sender waits for the inbox, and then stores the message without its lock.
for had in "an inbox" "no inbox" "an inbox, without hard links"; do
	print "\na move that hangs before the record has its new name, and a send meanwhile, to a member with $had"
	unread Ic
	[[ $had == an* ]] || command rm -f "$(inbox "Ic:$WP")"
	lib "$UNTIL"'old=$1 H=$3
		[[ $4 != *without* ]] || ln() { return 1 }
		mv() {
			[[ $2 != */members/$old.json ]] || { touch "$H/hangs"; until_any "$H/sent" }
			command mv "$@"
		}
		_apex_member_move mgr "$1" "$2"' "Ic:$WP" "now-Ic:$WP" "$H" "$had" >/dev/null 2>&1 &
	until_any "$H/hangs"
	lib 'APEX_LOCK_WAIT=1; _inbox_put mgr "$1" mgr "[apex from:mgr] sent meanwhile"' "Ic:$WP" \
		&& ok "the send says it is stored" || bad "the send says it is stored" "returned $?"
	touch "$H/sent"
	wait
	arrives Ic "${${had:#no*}:+unread
}sent meanwhile"
done

print "\na sender without the lock that hangs itself, until the move is complete"
unread Ig
lib "$UNTIL"'old=$1 H=$3
	mv() {
		[[ $2 != */members/$old.json ]] || { touch "$H/hangs"; until_any "$H/looked" }
		command mv "$@"
	}
	_apex_member_move mgr "$1" "$2"; touch "$H/moved"' "Ig:$WP" "now-Ig:$WP" "$H" >/dev/null 2>&1 &
until_any "$H/hangs"
# Between its look at the key and the append.
lib "$UNTIL"'H=$2 APEX_LOCK_WAIT=1; functions[_take]=$functions[_inbox_take]
	_inbox_take() {
		local rc=0
		_take "$@" || rc=1
		[[ -e $H/looked ]] || { touch "$H/looked"; until_any "$H/moved" }
		return $rc
	}
	_inbox_put mgr "$1" mgr "[apex from:mgr] sent meanwhile"' "Ig:$WP" "$H" \
	&& ok "the send says it is stored" || bad "the send says it is stored" "returned $?"
wait
arrives Ig $'unread\nsent meanwhile'

print "\na sender without the lock, to a member that moves each time"
command rm -rf "$H"; mkdir -p "$H"
eq "gives up, and says so" "not stored, 5 tries" "$(lib 'H=$1
	_inbox_take() { _INBOX="$H/inbox"; return 1 }
	_inbox_put mgr "Ih:%1" mgr text && print -n stored || print -n "not stored"
	print ", $(( $(wc -l < "$H/inbox") )) tries"' "$H")"

# A writer that gave up on the lock, held right before its `mv` until the move is
# complete: what it read is under the old key, and the member no longer. <then> is
# what comes next, before the writer can look at what it did, or after.
for then in "a hook before it goes on" "a hook after it" "a send before it goes on" "its end, right there"; do
	print "\na record writer without the lock that hangs until the move is complete, then $then"
	unread Ka
	lib "$UNTIL"'old=$1 H=$3
		mv() {
			[[ $2 != */members/$old.json ]] || { touch "$H/hangs"; until_any "$H/looked" }
			command mv "$@"
		}
		_apex_member_move mgr "$1" "$2"; touch "$H/moved"' "Ka:$WP" "now-Ka:$WP" "$H" >/dev/null 2>&1 &
	until_any "$H/hangs"
	lib "$UNTIL"'old=$1 H=$2 then=$3 APEX_LOCK_WAIT=1
		mv() {
			[[ $2 == */members/$old.json && ! -e $H/looked ]] || { command mv "$@"; return }
			touch "$H/looked"; until_any "$H/moved"
			command mv "$@"
			[[ $then != *"right there" ]] || kill -9 $$
			[[ $then != *before* ]] || { touch "$H/back"; until_any "$H/next" }
		}
		apex_member_merge mgr "$1" "{\"pair_turn\":\"worker\"}"' "Ka:$WP" "$H" "$then" >/dev/null 2>&1 &
	if [[ $then == *before* ]]; then until_any "$H/back"; else wait; fi
	case $then in
		*hook*) hook "$WP" set ;;
		*send*) apex send "Ka:$WP" "sent then" >/dev/null ;;
	esac
	touch "$H/next"
	wait
	hook "$WP" clear
	# A writer that is killed there takes its change along, and nothing else.
	[[ $then == *"right there" ]] \
		|| eq "what it wrote is on the record" worker "$(of "now-Ka:$WP" .pair_turn)"
	eq "the partner names the member" "now-Ka:$WP" "$(of "rev-Ka:$RP" .pair)"
	eq "recover has nobody to offer" "" "$(apex recover 2>&1 | grep -F "$WP" || true)"
	arrives Ka "unread${${(M)then:#*send*}:+
sent then}"
done

print "\na status without the lock that hangs until the move is complete and the next turn has begun"
unread Kb
lib "$UNTIL"'old=$1 H=$2; _apex_member_lock() { return 1 }
	mv() {
		[[ $2 != */members/$old.json || -e $H/looked ]] || { touch "$H/looked"; until_any "$H/next" }
		command mv "$@"
	}
	apex_member_merge_bump mgr "$1" "{\"status\":\"idle\"}"' "Kb:$WP" "$H" >/dev/null 2>&1 &
until_any "$H/looked"
hook "$WP" set
before=$(of "now-Kb:$WP" '"\(.status) \(.seq)"')
touch "$H/next"
wait
eq "the next turn is on record" "working" "${before% *}"
eq "and the old status is not put over it" "$before" "$(of "now-Kb:$WP" '"\(.status) \(.seq)"')"
arrives Kb

print "\nan old record put back, after a move back that was killed"
unread Kc
cp "$MEMBERS/Kc:$WP.json" "$H/read"
hook "$WP" set
patch "now-Kc:$WP" '.pair_round = 4'
tmux rename-session -t "=now-Kc" Kc
killed before "now-Kc:$WP" "Kc:$WP"
cp "$H/read" "$MEMBERS/Kc:$WP.json"
hook "$WP" clear
eq "the member keeps its own record" 4 "$(of "Kc:$WP" .pair_round)"
eq "the only one" "Kc:$WP" "$(records Kc now-Kc)"
eq "and its message" unread "$(read_inbox "Kc:$WP")"
drop Kc now-Kc rev-Kc

print "\nthe same, and the move was killed after the record had its name again"
unread Kd
hook "$WP" set
cp "$MEMBERS/now-Kd:$WP.json" "$H/read"
tmux rename-session -t "=now-Kd" Kd
killed after "now-Kd:$WP" "Kd:$WP"
cp "$H/read" "$MEMBERS/now-Kd:$WP.json"
hook "$WP" clear
eq "the member has one record" "Kd:$WP" "$(records Kd now-Kd)"
eq "recover has nobody to offer" "" "$(apex recover 2>&1 | grep -F "$WP" || true)"
eq "and the message arrives" unread "$(read_inbox "Kd:$WP")"
drop Kd now-Kd rev-Kd

print "\na turn end without the lock, its record moved right after it was written"
pair Ke rev-Ke
findings "rev-Ke:$RP" 2
command rm -rf "$H"; mkdir -p "$H"
( cd "$WT" && TMUX_PANE=$RP lib 'old=$1 H=$2; _apex_member_lock() { return 1 }
	mv() {
		command mv "$@" || return
		[[ $2 == */members/$old.json && $(<"$2") == *\"idle\"* && ! -e $H/moved ]] || return 0
		touch "$H/moved"
		tmux rename-session -t "=rev-Ke" now-rev-ke
		( unset TMUX_PANE; "$SELF" check --peek "now-rev-ke:${old#*:}" )
	}
	_cmd_event clear' "rev-Ke:$RP" "$H" >/dev/null 2>&1 ) || true
eq "moved then" "yes now-rev-ke:$RP" "$(made_of "$H/moved") $(records rev-Ke now-rev-ke)"
eq "it is counted once" "idle 2" "$(of "now-rev-ke:$RP" '"\(.status) \(.seq)"')"
eq "and its timer is armed" 1 "$(timers "_settle rev-Ke:$RP")"
fire "_settle rev-Ke:$RP" || true
contains "so that the findings reach the worker" "PAIRED REVIEW round 2" "$(read_inbox "Ke:$WP")"
drop Ke rev-Ke now-rev-ke

print "\na move while another one of the same manager hangs"
unread Id
lib "$UNTIL"'H=$1; apex_lock_acquire "$(apex_dir mgr)/.rekey.lock"; touch "$H/hangs"; until_any "$H/second"' "$H" &
until_any "$H/hangs"
eq "does not happen" failed \
	"$(lib 'APEX_LOCK_WAIT=1; _apex_member_move mgr "$1" "$2" && print moved || print failed' "Id:$WP" "now-Id:$WP")"
eq "and that is logged" "lock_timeout Id:$WP .rekey.lock true" \
	"$(tail -n 1 "$EVENTS" | jq -r '"\(.event) \(.session) \(.file) \(.move)"')"
eq "the record stays" "Id:$WP" "$(records Id now-Id)"
# What was typed into the old pane is gone all the same, and no key changes.
lib 'APEX_LOCK_WAIT=1; _apex_member_move mgr "$1" "$1"' "Id:$WP" >/dev/null 2>&1 || true
eq "a new pane with the same key is noted" number "$(of "Id:$WP" '.pane_since | type')"
touch "$H/second"
wait
arrives Id

# ─── recover in a renamed session (issue #143) ───────────────────────

print "\na recover of a renamed member whose move failed before"
pair Ie rev-ie
apex send "Ie:$WP" "unread" >/dev/null
tmux rename-session -t "=Ie" now-ie
kill_agent "$WP"
no_room inbox
apex recover --yes >/dev/null 2>&1 || true
eq "makes no session under the old name" now-ie "$(sessions now-ie Ie)"
W=$(records Ie now-ie)
eq "the member is in the renamed one" "now-ie:${W#*:} ${W#*:}" "$W $(pane "${W#*:}")"
eq "with its message" unread "$(read_inbox "$W")"
drop now-ie Ie rev-ie

print "\na session renamed after recover made its plan"
pair If rev-if
kill_agent "$WP"
# The plan looks at the other panes of the session last.
EDITOR_PANE=$(tmux split-window -d -t "=If:" -P -F '#{pane_id}')
print -r -- "'$REAL_TMUX' -S '$SOCK' rename-session -t '=If' now-if" > "$TMPROOT/hook"
print -r -- "show-option -p -t $EDITOR_PANE -qv @apex_task" > "$TMPROOT/on"
apex recover --yes >/dev/null 2>&1 || true
[[ ! -e $TMPROOT/on ]] && ok "renamed meanwhile" || bad "renamed meanwhile" "hook never ran"
eq "makes no session under the old name either" now-if "$(sessions now-if If)"
W=$(records If now-if)
eq "the member is in the renamed one" "now-if:${W#*:} ${W#*:}" "$W $(pane "${W#*:}")"
drop now-if If rev-if

print "\na recover whose renamed member has its pane closed after the plan"
pair Ij rev-ij
apex send "Ij:$WP" "unread" >/dev/null
tmux rename-session -t "=Ij" now-ij
kill_agent "$WP"
EDITOR_PANE=$(tmux split-window -d -t "=now-ij:" -P -F '#{pane_id}')
no_room inbox
print -r -- "'$REAL_TMUX' -S '$SOCK' kill-pane -t '$WP'" > "$TMPROOT/hook"
print -r -- "show-option -p -t $EDITOR_PANE -qv @apex_task" > "$TMPROOT/on"
apex recover --yes >/dev/null 2>&1 || true
eq "closed meanwhile" "" "$(pane "$WP")"
eq "makes no session under the old name" now-ij "$(sessions now-ij Ij)"
W=$(records Ij now-ij)
eq "the member is in the renamed one" "now-ij:${W#*:} unread" "$W $(read_inbox "$W")"
drop now-ij Ij rev-ij

# ─── a relink that cannot have its locks (issue #143) ────────────────

# back_in <session> [<pane>] [<folder>] — the agent of a dead member is back in a new pane of
# it, $WP, and while another process holds the lock of all moves, it is relinked.
# <pane> is the id it had before tmux was restarted: "editor" for the one that the
# editor of its session has now. <folder> is where the session was started, when that
# is not the worktree.
back_in() {
	local id=${2:-%999}
	in_worktree "tree-$1"
	tmux new-session -d -s "$1" -x 200 -y 50 -c "${3:-$TREE}"
	WP=$(tmux display-message -p -t "=$1:" '#{pane_id}')
	[[ $id != editor ]] || { id=$WP; WP=$(tmux split-window -d -t "=$1:" -P -F '#{pane_id}' -c "$TREE") }
	OLD="$1:$id"
	dead "$OLD" worker "$1-conv"
	print '{"text":"unread"}' > "$(inbox "$OLD")"
	start_agent "$WP"
	hold
	refused "$WP" "$1-conv"
}
# dead <key> <role> <conversation> — a record from before the restart, in $TREE.
dead() {
	local issue=1 pr=""
	[[ $2 == worker ]] || { issue="" pr=2 }
	mkdir -p "$MEMBERS" "$APEX_ROOT/mgr/inbox"
	jq -nc --arg wt "$TREE" --arg c "$3" --arg r "$2" --arg i "$issue" --arg p "$pr" '{role:$r, worktree:$wt,
		agent:"claude", issue:$i, review_pr:$p, status:"working", seq:3, pinged_seq:3, spawned_at:1,
		agent_session_id:$c}' > "$MEMBERS/$1.json"
}
hold() {
	command rm -rf "$H"; mkdir -p "$H"
	lib "$UNTIL"'H=$1; apex_lock_acquire "$(apex_dir mgr)/.rekey.lock"; touch "$H/hangs"; until_any "$H/free"' "$H" &
	until_any "$H/hangs"
}
refused() { ( cd "$TREE" && APEX_LOCK_WAIT=1 TMUX_PANE=$1 apex relink --agent-session "$2" >/dev/null 2>&1 ) || true }
free() { touch "$H/free"; wait }
# The next hook of a pane in $TREE, and what its integration does every 30 seconds.
next_hook() { ( cd "$TREE" && TMUX_PANE=$1 apex event set >/dev/null 2>&1 ) || true }
next_check() { ( cd "$TREE" && TMUX_PANE=$1 read_inbox "$(tmux display-message -p -t "$1" '#S'):$1" ) }
mark() { tmux show-option -p -t "$1" -qv @apex_member }
# left_alone — what may not happen to a running agent that was refused.
left_alone() {
	contains "recover offers no second agent" "Nothing to recover" "$(APEX_LOCK_WAIT=1 apex recover 2>&1 || true)"
	lacks "reap does not take the member for dead" "Reaped" "$(APEX_LOCK_WAIT=1 reap)"
	eq "its worktree is there" yes "$(there "$TREE")"
	tick
	eq "and no death is reported" "" "$(apex pending)"
}

print "\na relink while another move hangs"
back_in Ik
eq "leaves the record as it was" "Ik:%999" "$(records Ik)"
left_alone
free
next_hook "$WP"
eq "its next hook does it, and counts" "Ik:$WP working 4" "$(records Ik) $(of "Ik:$WP" '"\(.status) \(.seq)"')"
eq "the pane has the new key" "Ik:$WP" "$(mark "$WP")"
eq "the message arrives" unread "$(read_inbox "Ik:$WP")"
drop Ik

print "\nthe same, and its agent is idle"
back_in Il
free
eq "the next check has the message" unread "$(next_check "$WP")"
eq "and the record is moved" "Il:$WP idle" "$(records Il) $(of "Il:$WP" .status)"
contains "so that a send arrives" "Il:$WP" "$(apex send "Il:%999" hello 2>&1 || true)"
drop Il

print "\nthe same, in a folder of the worktree, and a reviewer has a record there too"
back_in In
dead "In:%998" reviewer other
free
mkdir -p "$TREE/folder"
# pi and Claude Code do not say which conversation asks.
eq "the next check has the message" unread "$( cd "$TREE/folder" && TMUX_PANE=$WP read_inbox "In:$WP" )"
eq "and the right record is moved" "worker reviewer" "$(of "In:$WP" .role) $(of "In:%998" .role)"
drop In

print "\nthe same, and its agent exits before the record is moved"
back_in Im
free
kill_agent "$WP"
GONE=$WP
contains "recover offers it" "Im:%999  — role=worker" "$(apex recover --yes 2>&1 || true)"
W=$(records Im)
eq "and brings it back in a new pane, with its message" "yes unread" \
	"$([[ ${W#*:} != $GONE ]] && print yes || print no) $(read_inbox "$W")"
eq "the other pane is no longer the member" "" "$(tmux show-option -p -t "$GONE" -qv @apex_role)"
drop Im

# After a restart of tmux, the id in the record can be anyone's.

print "\na refused relink, when another live member has the old pane id"
pair Io
BP=$WP
apex send "Io:$BP" "for the other" >/dev/null
back_in Ip "$BP"
left_alone
free
next_hook "$WP"
hook "$BP" set
eq "each has its own record" "Io:$BP Io:$RP Ip:$WP" "$(records Io Ip)"
eq "and its own message" "for the other, unread" "$(read_inbox "Io:$BP"), $(read_inbox "Ip:$WP")"
eq "and says so" "Io:$BP Ip:$WP" "$(mark "$BP") $(mark "$WP")"
drop Io Ip

print "\nwhen a shell of the user has it"
tmux new-session -d -s own -x 200 -y 50
back_in Iq "$(tmux display-message -p -t "=own:" '#{pane_id}')"
left_alone
free
next_hook "$WP"
eq "the next hook moves the record" "Iq:$WP" "$(records Iq own)"
eq "the message arrives" unread "$(read_inbox "Iq:$WP")"
drop Iq own

print "\nwhen the editor pane of the same session has it"
back_in Ir editor
left_alone
contains "nothing is typed into it" "is not running" "$(APEX_LOCK_WAIT=1 apex send "$OLD" hello 2>&1 || true)"
free
# An agent of the user can run in it, with a pill of its own.
tmux set-option -p -t "${OLD#*:}" @agent_working 1
next_hook "$WP"
eq "the next hook moves the record" "Ir:$WP" "$(records Ir)"
eq "and leaves that pane's flags alone" 1 "$(tmux show-option -p -t "${OLD#*:}" -qv @agent_working)"
eq "the message arrives" unread "$(read_inbox "Ir:$WP")"
drop Ir
back_in Is editor
free
kill_agent "$WP"
tick
contains "when its agent exits, that is reported" "No agent is running for it" "$(apex pending)"
apex recover --yes >/dev/null 2>&1 || true
W=$(records Is)
eq "and recover adds one pane, and moves the record there" "yes 3 unread" \
	"$([[ ${W#*:} != $WP && $W != $OLD ]] && print yes || print no) $(tmux list-panes -s -t "=Is" | wc -l | tr -d ' ') $(read_inbox "$W")"
drop Is

print "\nwhen the old pane is still there, with its agent gone"
back_in It editor
tmux set-option -p -t "${OLD#*:}" @apex_session mgr
tmux set-option -p -t "${OLD#*:}" @apex_role worker
tmux set-option -p -t "${OLD#*:}" @apex_member "$OLD"
left_alone
free
next_hook "$WP"
eq "the next hook moves the record" "It:$WP" "$(records It)"
eq "and the old pane is no longer the member" "" "$(mark "${OLD#*:}")"
drop It

print "\na refused relink of two agents that both pass for the member"
back_in Iu
SP=$(tmux split-window -d -t "=Iu:" -P -F '#{pane_id}' -c "$TREE")
start_agent "$SP"
refused "$SP" someone
left_alone
free
next_hook "$WP"
eq "the first to try again has it" "Iu:$WP" "$(records Iu)"
eq "the other one does not get its messages" "" "$(next_check "$SP")"
next_hook "$SP"
eq "nor the record" "Iu:$WP" "$(records Iu)"
eq "and it is no member" "" "$(mark "$SP")$(tmux show-option -p -t "$SP" -qv @apex_role)"
eq "the message arrives" unread "$(next_check "$WP")"
drop Iu

print "\na refused relink of a worker and its reviewer, which have each other's pane id now"
in_worktree tree-Iv
tmux new-session -d -s Iv -x 200 -y 50 -c "$TREE"
WP=$(tmux display-message -p -t "=Iv:" '#{pane_id}')
RP=$(tmux split-window -d -t "=Iv:" -P -F '#{pane_id}' -c "$TREE")
dead "Iv:$RP" worker worker-conv
dead "Iv:$WP" reviewer reviewer-conv
print '{"text":"for the worker"}' > "$(inbox "Iv:$RP")"
print '{"text":"for the reviewer"}' > "$(inbox "Iv:$WP")"
start_agent "$WP"; start_agent "$RP"
hold
refused "$WP" worker-conv
refused "$RP" reviewer-conv
left_alone
contains "a message does not go to the wrong one" "is not running" "$(APEX_LOCK_WAIT=1 apex send "Iv:$RP" hello 2>&1 || true)"
free
eq "the worker gets its message" "for the worker" "$(next_check "$WP")"
left_alone
eq "the reviewer too" "for the reviewer" "$(next_check "$RP")"
eq "and each has its record" "Iv:$WP Iv:$RP worker reviewer" \
	"$(records Iv) $(of "Iv:$WP" .role) $(of "Iv:$RP" .role)"
drop Iv

# spared <session> <output of reap> — it left the refused member as it is.
spared() {
	contains "it says why" "WAITING" "$2"
	eq "the worktree is there" yes "$(there "$TREE")"
	eq "and the record, with the message" "$OLD 1" "$(records "$1") $(grep -c unread "$(inbox "$OLD")")"
}

print "\nreap of a refused member whose PR is merged, in a session started elsewhere"
back_in Ja editor "$WT"
free
out=$(reap_merged)
spared Ja "$out"
contains "and what to do" "Run reap again after that agent's next turn, or close the pane" "$out"
eq "its agent still runs" claude "$(tmux display-message -p -t "$WP" '#{pane_current_command}')"
next_hook "$WP"
contains "after its next hook it is reaped" "Reaped Ja:$WP" "$(reap_merged)"
eq "with its worktree and its pane, but not the editor's" "no ${OLD#*:}" "$(there "$TREE") $(pane "$WP")$(pane "${OLD#*:}")"
drop Ja

print "\nin a session of the worktree"
back_in Jb
free
spared Jb "$(reap_merged)"
drop Jb

print "\nwhose PR is open, and whose agent was killed"
back_in Jc
free
kill_agent "$WP"
out=$(reap)
spared Jc "$out"
contains "and what helps, with no agent there" "has exited. Close the pane and run reap again, or bring the member back with recover" "$out"
lacks "which has no next turn" "next turn" "$out"
spared Jc "$( cd "$TMPROOT/repo" && apex reap --yes --force 2>&1 || true )"
tmux kill-pane -t "$WP"
contains "once its pane is closed it is reaped" "Reaped $OLD" "$(reap)"
drop Jc

print "\nreap of the reviewer of such a member"
back_in Jd editor "$WT"
free
kill_agent "$WP"
tmux new-session -d -s rev-jd -x 200 -y 50 -c "$WT"
RP=$(tmux display-message -p -t "=rev-jd:" '#{pane_id}')
register "$RP" reviewer reviewer-conv
patch "rev-jd:$RP" ".worktree = \"$TREE\""
out=$(reap_merged)
contains "it is reaped" "Reaped rev-jd:$RP" "$out"
spared Jd "$out"
drop Jd rev-jd

print "\npending, when a refused member is at work again after a prompt"
pair Jf
BP=$WP
back_in Je "$BP"
free
patch "$OLD" '.status = "attention" | .seq = 4'
tmux set-option -p -t "$WP" @agent_working 1
# The other one waits on a dialog that the manager has not heard of.
patch "Jf:$BP" '.status = "attention" | .seq = 2'
tmux set-option -p -t "$BP" @agent_needs_attention 1
contains "the member that has its old pane id is reported" "session=Jf:$BP" "$(apex pending --mark-delivered)"
eq "and its flags stay" "1 " \
	"$(tmux show-option -p -t "$BP" -qv @agent_needs_attention) $(tmux show-option -p -t "$BP" -qv @agent_working)"
eq "the refused one is working" "working attention" "$(of "$OLD" .status) $(of "Jf:$BP" .status)"
drop Je Jf

# waits_for <session> — a refused member as above, the worker of a running loop, whose
# reviewer $RP in rev-<session> has findings for it and ends its turn.
waits_for() {
	tmux new-session -d -s "rev-$1" -x 200 -y 50 -c "$WT"
	RP=$(tmux display-message -p -t "=rev-$1:" '#{pane_id}')
	register "$RP" reviewer reviewer-conv
	back_in "$1"
	tmux set-option -p -t "$WP" @apex_native_delivery $$
	local loop='.pair_state = "active" | .pair_pr = "7" | .pair_round = 1 | .pair_max_rounds = 5 | .pair_turn = "reviewer"'
	patch "$OLD" "$loop | .pair = \"rev-$1:$RP\" | .pair_role = \"worker\" | .status = \"idle\""
	patch "rev-$1:$RP" "$loop | .pair = \"$OLD\" | .pair_role = \"reviewer\""
	findings "rev-$1:$RP" 2
}
# turn_of <session> — whose turn each half has, and that the loop runs.
turn_of() { print -r -- "$(of "$1" '"\(.pair_turn) \(.pair_state)"')" }

print "\na turn that ends while the partner's relink is refused"
waits_for Jg
settle "rev-Jg:$RP"
lacks "is no reason to stop the loop" STUCK "$(apex pending)"
eq "it stays this half's turn" "reviewer active, reviewer active" "$(turn_of "rev-Jg:$RP"), $(turn_of "$OLD")"
fire "_settle rev-Jg:$RP"
lacks "nor when it is looked at again" STUCK "$(apex pending)"
free
eq "the partner's next check moves its record" unread "$(next_check "$WP")"
fire "_settle rev-Jg:$RP"
contains "and the loop goes on by itself" "PAIRED REVIEW round 2" "$(next_check "$WP")"
eq "with the other half's turn" "worker active, worker active" "$(turn_of "rev-Jg:$RP"), $(turn_of "Jg:$WP")"
eq "once" "" "$(fire "_settle rev-Jg:$RP"; next_check "$WP")"
drop Jg rev-Jg

print "\nand the record is not moved in time"
waits_for Jh
settle "rev-Jh:$RP"
for i in {1..4}; do fire "_settle rev-Jh:$RP"; done
lacks "the manager is not told at first" STUCK "$(apex pending)"
fire "_settle rev-Jh:$RP"
out=$(apex pending)
contains "then it is" "PAIRED REVIEW STUCK" "$out"
contains "with the pane where the partner is" "could not be moved to pane $WP" "$out"
n=$(timers "_settle rev-Jh:$RP")
fire "_settle rev-Jh:$RP"
eq "and that is the end of it" "$n" "$(timers "_settle rev-Jh:$RP")"
free
drop Jh rev-Jh

print "\nand the partner's agent has exited"
waits_for Ji
kill_agent "$WP"
settle "rev-Ji:$RP"
contains "the manager is told at once" "($OLD) is gone" "$(apex pending)"
free
drop Ji rev-Ji

print "\na refused member whose record is removed"
back_in Jj
free
eq "with its record there, a hook tries again" "tried $OLD" "$(lib '_cmd_relink() { print -n "tried " >&3 }
	TMUX_PANE=$2; _cmd_event set; print -r -- "$1" >&3' "$OLD" "$WP" 3>&1 >/dev/null)"
command rm -f "$MEMBERS/$OLD.json"
eq "without it, a hook does not" "$OLD" "$(lib '_cmd_relink() { print -n "tried " >&3 }
	TMUX_PANE=$2; _cmd_event set; print -r -- "$1" >&3' "$OLD" "$WP" 3>&1 >/dev/null)"
next_hook "$WP"
eq "and makes no record" "" "$(records Jj)"
eq "a check finds nothing, and does not fail" "0" "$( cd "$TREE" && TMUX_PANE=$WP apex check "Jj:$WP" 2>&1; print $? )"
drop Jj

# other <key> — a dead member has that key, with a message. not_taken — and still has.
other() {
	dead "$1" worker other-conv
	patch "$1" '.issue = "88" | .seq = 50'
	print '{"text":"for the dead one"}' > "$(inbox "$1")"
	OTHER=$1 before=$(<"$MEMBERS/$1.json")
}
not_taken() {
	local DELTA_AGENT_SESSION_ID=mine
	export DELTA_AGENT_SESSION_ID
	next_hook "$WP"
	eq "a check does not give it the other's message" "" "$(next_check "$WP")"
	next_hook "$WP"
	eq "which stays unread" "1 no" "$(wc -l < "$(inbox "$OTHER")" | tr -d ' ') $(made_of "$(inbox "$OTHER").handled")"
	eq "and a hook leaves the other's record as it was" "$before" "$(<"$MEMBERS/$OTHER.json")"
}

print "\na refused member whose record is removed, and a dead one has the key of its pane"
back_in Jk
free
command rm -f "$MEMBERS/$OLD.json"
other "Jk:$WP"
not_taken
drop Jk

print "\nthe same, where a note leads from that key"
back_in Jl
free
command rm -f "$MEMBERS/$OLD.json"
other "Jl:%997"
mkdir -p "$APEX_ROOT/mgr/moved"
print -r -- "Jl:%997" > "$APEX_ROOT/mgr/moved/Jl:$WP"
not_taken
drop Jl

print "\na member whose record is removed, its session renamed, and a dead one has its new name"
in_worktree tree-Jm
tmux new-session -d -s Jm -x 200 -y 50 -c "$TREE"
WP=$(tmux display-message -p -t "=Jm:" '#{pane_id}')
register "$WP" worker worker-conv
command rm -f "$MEMBERS/Jm:$WP.json"
tmux rename-session -t "=Jm" now-jm
other "now-jm:$WP"
not_taken
drop Jm now-jm

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
