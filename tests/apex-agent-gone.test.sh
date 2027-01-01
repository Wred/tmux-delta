#!/usr/bin/env zsh
# A member's attention status outliving its cause (issue #114): a relink into a
# new pane, and an agent that is gone from its pane.
#
# Against a real tmux server on a private socket, because what is under test is
# what tmux and ps say about a pane. The agent is a copy of perl under the name
# `claude`, which is all that detection goes by.
#
# Run: tests/apex-agent-gone.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/ag.XXXXXX")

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
print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
# A copy, not a link or a script: the process has to be called claude.
cp "$(whence -p perl)" "$BIN/claude"
chmod +x "$BIN/tmux" "$BIN/claude"
export PATH="$BIN:$PATH"
export XDG_CACHE_HOME="$TMPROOT/cache"
export APEX_RECOVER_NUDGE=0
trap 'tmux kill-server 2>/dev/null; rm -rf "$TMPROOT"' EXIT

APEX_ROOT="$XDG_CACHE_HOME/tmux-delta/apex"
WT="$TMPROOT/wt"; mkdir -p "$WT"
AGENT="$BIN/claude -e 'sleep 600'"

tmux new-session -d -s mgr -x 200 -y 50 zsh -f
tmux set-option -g default-shell "$(whence -p zsh)"
tmux set-option -g default-command "zsh -f"
tmux set-option -t mgr @apex_role manager
mkdir -p "$APEX_ROOT/mgr/members"
MGR_PANE=$(tmux display-message -p -t mgr '#{pane_id}')
export TMUX="$SOCK,0,0" TMUX_PANE="$MGR_PANE"

apex() { "$SCRIPTS/tmux-apex.sh" "$@" }

# wait_cmd <pane> <command>
wait_cmd() {
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ $(tmux display-message -p -t "$1" '#{pane_current_command}') == "$2" ]] && return 0
		sleep 0.1
	done
	print -u2 -- "pane $1 never ran $2"
	return 1
}

# new_member <session> — a member whose agent was started from a shell, which is
# what is left to go back to. Sets PANE, KEY and REC.
new_member() {
	tmux new-session -d -s "$1" -x 200 -y 50 -c "$WT"
	PANE=$(tmux display-message -p -t "$1" '#{pane_id}')
	KEY="$1:$PANE"
	REC="$APEX_ROOT/mgr/members/$KEY.json"
	apex _register-member "$PANE" mgr worker issue:1 "$WT" "" "" autonomous claude "" 1 "" >/dev/null 2>&1 || true  # no client to redraw
	start_agent "$PANE"
	# It has taken a turn: one that has not is given time to launch.
	patch '.status = "idle" | .seq = 1 | .pinged_seq = 1'
}
start_agent() {
	tmux send-keys -t "$1" "$AGENT" Enter
	wait_cmd "$1" claude
}
kill_agent() {
	kill -9 $(pgrep -P "$(tmux display-message -p -t "$1" '#{pane_pid}')" -x claude)
	wait_cmd "$1" zsh
}
patch() { jq -c "$1" "$REC" > "$REC.n" && command mv "$REC.n" "$REC" }
field() { jq -r "$1" "$REC" }
state() { apex status --json | jq -r --arg k "$KEY" '.members[] | select(.session == $k) | .agent' }
retire() { tmux kill-session -t "${KEY%%:*}"; command rm -f "$REC" }

# ─── 1. relink ───────────────────────────────────────────────────────

# relink_into_new_pane <jq patch> — lose the member's pane and relink from a new
# one in the same session.
relink_into_new_pane() {
	patch "$1"
	local old=$PANE
	PANE=$(tmux split-window -t "${KEY%%:*}" -P -F '#{pane_id}' -c "$WT")
	tmux kill-pane -t "$old"
	start_agent "$PANE"
	( cd "$WT" && TMUX_PANE=$PANE apex relink --agent-session s >/dev/null 2>&1 ) || true
	KEY="${KEY%%:*}:$PANE"
	REC="$APEX_ROOT/mgr/members/$KEY.json"
}
blocked='.status = "attention" | .seq = 3 | .updated_at = 1'

print "relink, the attention already delivered"
new_member a
relink_into_new_pane "$blocked | .pinged_seq = 3"
eq "the record is idle" "idle 3 3" "$(field '"\(.status) \(.seq) \(.pinged_seq)"')"
eq "and the member is not raised again" "" "$(apex pending)"
retire

print "\nrelink with the event not yet delivered"
new_member b
relink_into_new_pane "$blocked | .pinged_seq = 2"
out=$(apex pending --mark-delivered)
contains "it is still delivered" "session=$KEY" "$out"
contains "as idle" "status=idle —" "$out"
contains "saying what it was doing" "was waiting on someone" "$out"
lacks "not as attention" "status=attention" "$out"
eq "once" "" "$(apex pending)"
retire

print "\nrelink of a member lost mid-turn"
new_member c
relink_into_new_pane '.status = "working" | .seq = 2 | .pinged_seq = 1'
contains "is reported as not having finished" "was lost mid-turn" "$(apex pending)"
retire

# ─── 2. an agent that is gone ────────────────────────────────────────

print "\nkilled with a prompt open"
new_member d
patch "$blocked | .pinged_seq = 2"
tmux set-option -p -t "$PANE" @agent_needs_attention 1
eq "while it runs it is waiting" needs-attention "$(state)"
kill_agent "$PANE"
eq "then it is gone" exited "$(state)"
out=$(apex pending)
contains "the ping says so" "status=attention(agent-exited)" "$out"
contains "and points to recover" "recover $KEY" "$out"
lacks "not that it finished its turn" "(idle)" "$out"
out=$(apex status)
contains "status says so" "agent-exited" "$out"
contains "lists it" "Members with no running agent" "$out"
lacks "and does not take the shell prompt for unsent input" "Unsent text" "$out"

print "\na suspended agent, or a wrapper script, is not gone"
start_agent "$PANE"
tmux send-keys -t "$PANE" C-z
wait_cmd "$PANE" zsh
eq "suspended" needs-attention "$(state)"
tmux send-keys -t "$PANE" "kill -9 %1" Enter
sleep 0.5
print -r -- "#!/bin/sh
sleep 600" > "$BIN/wrapper"; chmod +x "$BIN/wrapper"
tmux send-keys -t "$PANE" wrapper Enter
wait_cmd "$PANE" sh
eq "a shell script in the foreground" needs-attention "$(state)"
tmux send-keys -t "$PANE" C-c
wait_cmd "$PANE" zsh

print "\nsuspended under a name that is no agent's"
cp "$BIN/claude" "$BIN/otherwise"
tmux send-keys -t "$PANE" "$BIN/otherwise -e 'sleep 600'" Enter
wait_cmd "$PANE" otherwise
tmux send-keys -t "$PANE" C-z
wait_cmd "$PANE" zsh
eq "is not gone" needs-attention "$(state)"
tmux send-keys -t "$PANE" "kill -9 %1" Enter
sleep 0.5

print "\nkilled, leaving a node child on the tty"
cp "$BIN/claude" "$BIN/node"
tmux send-keys -t "$PANE" "$BIN/claude -e 'exec(\"$BIN/node\", \"-e\", \"sleep 600\") unless fork; sleep 600'" Enter
wait_cmd "$PANE" claude
sleep 0.5
kill_agent "$PANE"
eq "the child is still there" yes \
	"$(ps -o comm= -t "${$(tmux display-message -p -t "$PANE" '#{pane_tty}')#/dev/}" | grep -qx node && print yes)"
eq "the agent is gone all the same" exited "$(state)"
for a in pi someagent; do
	patch ".agent = \"$a\""
	eq "$a can be node itself, so it keeps the benefit of the doubt" needs-attention "$(state)"
done
for a in codex opencode /opt/bin/codex; do
	patch ".agent = \"$a\""
	eq "$a cannot, so it is gone too" exited "$(state)"
done
patch '.agent = "claude"'
kill $(ps -o pid=,comm= -t "${$(tmux display-message -p -t "$PANE" '#{pane_tty}')#/dev/}" \
	| awk '$2 == "node" { print $1 }')

print "\nrecover, with the pane still there"
out=$(apex recover)
contains "offers it" "$KEY  — role=worker" "$out"
contains "saying the old pane stays" "$PANE is left to you" "$out"
print -r -- "#!/bin/sh
exec '$BIN/claude' -e 'sleep 600'" > "$BIN/direnv"; chmod +x "$BIN/direnv"
old=$PANE old_rec=$REC
apex recover --yes >/dev/null 2>&1 || true
recs=("$APEX_ROOT"/mgr/members/d:*.json(N))
eq "leaves one record" 1 "${#recs}"
REC=$recs[1]; KEY=${REC:t:r}; PANE=${KEY#*:}
[[ $PANE != $old ]] && ok "on a new pane" || bad "on a new pane" "still $old"
eq "the old pane is kept" 1 "$(tmux list-panes -t d -F '#{pane_id}' | grep -cxF "$old")"
eq "but is no longer a member" "" "$(tmux show-option -p -t "$old" -qv @apex_role)"
wait_cmd "$PANE" claude
eq "nothing more to recover" "Nothing to recover." "$(apex recover)"
( cd "$WT" && TMUX_PANE=$old apex relink --agent-session s >/dev/null 2>&1 ) || true
eq "an agent in the old pane does not take the record" "yes " \
	"$([[ -f $REC ]] && print yes) $(tmux show-option -p -t "$old" -qv @apex_role)"
retire

print "\nrestarted by hand in another pane, the old shell still there"
new_member g
kill_agent "$PANE"
old=$PANE
PANE=$(tmux split-window -t g -P -F '#{pane_id}' -c "$WT")
start_agent "$PANE"
( cd "$WT" && TMUX_PANE=$PANE apex relink --agent-session s >/dev/null 2>&1 ) || true
KEY="g:$PANE" REC="$APEX_ROOT/mgr/members/g:$PANE.json"
eq "takes the record with it" yes "$([[ -f $REC ]] && print yes)"
eq "and the role off the old pane" "" "$(tmux show-option -p -t "$old" -qv @apex_role)"
eq "so there is nothing to recover" "Nothing to recover." "$(apex recover)"
retire

# two_records <session> — a worker and its reviewer, each with its own
# conversation. Sets WPANE/WREC and RPANE/RREC.
two_records() {
	new_member "$1"; WPANE=$PANE WREC=$REC
	patch '.agent_session_id = "worker-conv"'
	RPANE=$(tmux split-window -t "$1" -P -F '#{pane_id}' -c "$WT")
	apex _register-member "$RPANE" mgr reviewer pr:7 "$WT" "" "" autonomous claude "" "" 7 >/dev/null 2>&1 || true
	RREC="$APEX_ROOT/mgr/members/$1:$RPANE.json" REC="$APEX_ROOT/mgr/members/$1:$RPANE.json"
	patch '.agent_session_id = "reviewer-conv" | .status = "idle" | .seq = 1 | .pinged_seq = 1'
	start_agent "$RPANE"
}
# by_hand <session> <conversation> — an agent started in another pane. Sets PANE.
by_hand() {
	PANE=$(tmux split-window -t "$1" -P -F '#{pane_id}' -c "$WT")
	start_agent "$PANE"
	( cd "$WT" && TMUX_PANE=$PANE apex relink --agent-session "$2" >/dev/null 2>&1 ) || true
}
records() { print -r -- "$APEX_ROOT"/mgr/members/$1:*.json(N:t) }
drop() { tmux kill-session -t "$1"; command rm -f "$APEX_ROOT"/mgr/members/$1:*.json(N) }

print "\nsomeone's own claude beside a live worker and a dead reviewer"
two_records l
tmux kill-pane -t "$RPANE"
before=$(records l)
by_hand l own-conv
eq "takes no record" "$before" "$(records l)"
eq "and no role" "" "$(tmux show-option -p -t "$PANE" -qv @apex_role)"
drop l

print "\na dead worker continued by hand beside a live reviewer"
two_records m
tmux kill-pane -t "$WPANE"
by_hand m worker-conv
eq "is relinked" worker "$(tmux show-option -p -t "$PANE" -qv @apex_role)"
eq "with its record" "yes " "$([[ -f $APEX_ROOT/mgr/members/m:$PANE.json ]] && print yes) $([[ -f $WREC ]] && print old)"
eq "and the reviewer keeps its own" yes "$([[ -f $RREC ]] && print yes)"
drop m

# no_variables <label> <output> — none of the loop's own `name=value` lines.
no_variables() {
	eq "$1" "" "$(print -r -- "$2" | grep -E '^[a-z_]+=' || true)"
}

print "\nrecover of two members"
# The second comes back while the first is being recovered: splitting the first's
# new pane is where that is made to happen.
print -r -- "#!/bin/sh
if [ \"\$1\" = split-window ] && [ -f '$TMPROOT/comeback' ]; then
  read -r pane how < '$TMPROOT/comeback'; rm '$TMPROOT/comeback'
  '$REAL_TMUX' -S '$SOCK' send-keys -t \"\$pane\" \"$BIN/claude -e 'sleep 600'\" Enter
  until [ \"\$('$REAL_TMUX' -S '$SOCK' display-message -p -t \"\$pane\" '#{pane_current_command}')\" = claude ]; do sleep 0.1; done
fi
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
new_member h; first=$KEY first_pane=$PANE
new_member i; second=$KEY second_pane=$PANE
kill_agent "$first_pane"; kill_agent "$second_pane"
out=$(apex recover)
contains "offers both" "$second  — role=worker" "$out"
no_variables "and prints only that" "$out"
print -r -- "$second_pane now" > "$TMPROOT/comeback"
out=$(apex recover --yes 2>&1) || true
contains "the one that came back is left alone" "Skipped $second: its pane has an agent again" "$out"
eq "with its role" worker "$(tmux show-option -p -t "$second_pane" -qv @apex_role)"
eq "and no second pane" 1 "$(tmux list-panes -t i -F x | wc -l | tr -d ' ')"
no_variables "no variables with --yes" "$out"
tmux kill-session -t h; tmux kill-session -t i
command rm -f "$APEX_ROOT"/mgr/members/[hi]:*.json(N)

new_member j; first_pane=$PANE
new_member k; second_pane=$PANE
kill_agent "$first_pane"; kill_agent "$second_pane"
out=$(apex recover --yes 2>&1) || true
eq "two restarted" 2 "$(print -r -- "$out" | grep -c '^Recovered ')"
no_variables "no variables there either" "$out"
tmux kill-session -t j; tmux kill-session -t k
command rm -f "$APEX_ROOT"/mgr/members/[jk]:*.json(N)

print "\nstill launching"
new_member e
kill_agent "$PANE"
patch ".status = \"starting\" | .spawned_at = $(date +%s)"
eq "a shell then is not an exit" idle "$(state)"
patch '.spawned_at = 1'
eq "much later it is" exited "$(state)"
retire

print "\nthe pane closed with its agent"
new_member f
patch "$blocked | .pinged_seq = 2"
tmux kill-session -t f
out=$(apex pending)
contains "the ping says so too" "status=attention(agent-exited)" "$out"
contains "with why" "its pane is gone" "$out"
contains "status lists it" "its pane is gone" "$(apex status)"
eq "and its JSON does not call it idle" exited "$(state)"
command rm -f "$REC"

# ─── 3. issue #117: restarted in place ───────────────────────────────

# relink <args> — what the member's own hooks call, from its pane.
relink() { ( cd "$WT" && TMUX_PANE=$PANE apex relink --agent-session s "$@" >/dev/null 2>&1 ) || true }
flag() { tmux show-option -p -t "$PANE" -qv @agent_needs_attention }
# killed_at_a_prompt <session> <pinged_seq> — and started again by hand.
killed_at_a_prompt() {
	new_member "$1"
	patch "$blocked | .pinged_seq = $2 | .claude = {prompts: [{id: \"\", agent: \"\", title: \"x\"}]}"
	tmux set-option -p -t "$PANE" @agent_needs_attention 1
	kill_agent "$PANE"
	start_agent "$PANE"
}

print "\nrestarted in the same pane, the attention already delivered"
killed_at_a_prompt n 3
relink
eq "a prompt of a running agent is left alone" attention "$(field .status)"
relink --session-start
eq "a new session clears it" "idle 3 3 null" "$(field '"\(.status) \(.seq) \(.pinged_seq) \(.claude)"')"
eq "and the flag" "" "$(flag)"
eq "and the member is not raised again" "" "$(apex pending)"
retire

print "\nrestarted in the same pane, the event not yet delivered"
killed_at_a_prompt o 2
relink --session-start
out=$(apex pending --mark-delivered)
contains "it is still delivered" "status=idle —" "$out"
contains "saying what happened" "started again in the same pane" "$out"
eq "once" "" "$(apex pending)"
retire

print "\na new session mid-turn, as codex reports a compaction"
new_member p
patch '.status = "working" | .seq = 2'
relink --session-start
eq "is left alone" working "$(field .status)"
retire

print "\nan agent run by the member's agent"
killed_at_a_prompt q 2
"$BIN/claude" -e 'system($ARGV[0], "-e", q(system(@ARGV)), @ARGV[1..$#ARGV])' "$BIN/claude" \
	zsh -fc "cd '$WT' && TMUX_PANE=$PANE '$SCRIPTS/tmux-apex.sh' relink --session-start --agent-session n" >/dev/null 2>&1 || true
eq "clears nothing" attention "$(field .status)"
retire

# ─── 4. issue #117: the watcher reports a death ──────────────────────

tick() { apex watch mgr --once >/dev/null 2>&1 || true }
gone_events() { grep -c "\"agent-gone\",\"session\":\"$KEY\"" "$APEX_ROOT/mgr/events.jsonl" || true }

print "\nkilled while working"
new_member r
patch '.status = "working" | .seq = 2'
tick
eq "a running agent is not reported" "" "$(apex pending)"
kill_agent "$PANE"
eq "nor is anything said before the watcher looks" "" "$(apex pending)"
tick
out=$(apex pending --mark-delivered)
contains "then the ping says it is gone" "status=working(agent-exited)" "$out"
contains "and points to recover" "recover $KEY" "$out"
contains "with its task" "role=worker task=issue:1" "$out"
tick; tick
eq "once" "" "$(apex pending)"
eq "marked once" 1 "$(gone_events)"
start_agent "$PANE"
relink --session-start
eq "heard from again" null "$(field .gone)"
kill_agent "$PANE"
tick
contains "its next death is reported too" "agent-exited" "$(apex pending)"
retire

print "\nthe pane closed, mid-turn"
new_member s
patch '.status = "working" | .seq = 2'
tmux kill-session -t s
tick; tick
out=$(apex pending --mark-delivered)
contains "is reported" "its pane is gone" "$out"
contains "with the role and task from the record" "role=worker task=issue:1" "$out"
tick
eq "once" "" "$(apex pending)"
command rm -f "$REC"

print "\nthe manager hears of a death before the watcher does"
new_member t
patch "$blocked | .pinged_seq = 2"
kill_agent "$PANE"
contains "from pending" "agent-exited" "$(apex pending --mark-delivered)"
tick
eq "and not a second time" "" "$(apex pending)"
retire

print "\nfinished members"
for case in '.status = "idle"' '.status = "attention" | .pair_state = "complete" | .pair_done_seq = 1'; do
	new_member u
	patch "$case"
	tmux kill-session -t u
	tick
	eq "a closed pane is not reported: $case" "" "$(apex pending)"
	command rm -f "$REC"
done
new_member u
patch '.status = "idle" | .pair_state = "active"'
tmux kill-session -t u
tick
contains "one waiting on its partner is not finished" "agent-exited" "$(apex pending)"
command rm -f "$REC"

print "\nlaunching"
new_member v
kill_agent "$PANE"
patch ".status = \"starting\" | .seq = 0 | .pinged_seq = -1 | .spawned_at = $(date +%s)"
tick
eq "is not reported" "" "$(apex pending)"
retire

# ─── 5. issue #117: a member being reaped ────────────────────────────

# The tmux wrapper runs $TMPROOT/hook, once, before a command matching $TMPROOT/on.
print -r -- "#!/bin/sh
if [ -f '$TMPROOT/on' ]; then
  case \"\$*\" in *\"\$(cat '$TMPROOT/on')\"*) rm '$TMPROOT/on'; . '$TMPROOT/hook' ;; esac
fi
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"

print "\nreaped"
two_records w
PANE=$RPANE REC=$RREC KEY="w:$RPANE"
patch '.status = "attention" | .seq = 2'
# The reviewer's pane goes, then reap takes the member: between its mark for that
# and removing the record, where cleanup sits, is when the hook looks.
tmux kill-pane -t "$RPANE"
print -r -- "if grep -q '\"reaping\": *[0-9]' '$RREC'; then
'$SCRIPTS/tmux-apex.sh' watch mgr --once >/dev/null 2>&1
'$SCRIPTS/tmux-apex.sh' pending > '$TMPROOT/during'
else echo list-panes > '$TMPROOT/on'; fi" > "$TMPROOT/hook"
print -r -- "list-panes" > "$TMPROOT/on"
apex reap --yes --force >/dev/null 2>&1 || true
[[ -f $TMPROOT/during ]] && ok "looked during the reap" || bad "looked during the reap" "hook never ran"
lacks "not reported as dead meanwhile" "w:$RPANE" "$(<$TMPROOT/during)"
eq "not marked" 0 "$(gone_events)"
[[ ! -f $RREC ]] && ok "reaped" || bad "reaped" "record still there"
drop w

print "\nremoved while pending is reading it"
new_member x
patch '.status = "attention" | .seq = 2'
tmux kill-session -t x
print -r -- "rm '$REC'" > "$TMPROOT/hook"
print -r -- "@apex_task" > "$TMPROOT/on"
out=$(apex pending --mark-delivered)
[[ ! -f $TMPROOT/on ]] && ok "removed mid-read" || bad "removed mid-read" "hook never ran"
eq "nothing is reported from it" "" "$out"
[[ ! -e $REC ]] && ok "and it is not created again" || bad "and it is not created again" "$(<$REC)"
(
	source "$SCRIPTS/lib/apex-state.sh"
	apex_member_merge_cas mgr "$KEY" '{"pinged_seq":0}' seq "" || true
	apex_member_merge_existing mgr "$KEY" '{"gone":1}' || true
)
[[ ! -e $REC ]] && ok "nor by a late write" || bad "nor by a late write" "$(<$REC)"

# ─── 6. issue #117: the partner of a relinked member ─────────────────

print "\nrelink of half a pair"
print -r -- "#!/bin/sh
exit 1" > "$BIN/gh"; chmod +x "$BIN/gh"
two_records y
old="y:$WPANE"
PANE=$WPANE REC=$WREC
patch ".pair = \"y:$RPANE\" | .pair_role = \"worker\" | .pair_state = \"active\" | .pair_turn = \"reviewer\" | .pair_pr = \"7\""
PANE=$RPANE REC=$RREC
patch ".pair = \"$old\" | .pair_role = \"reviewer\" | .pair_state = \"active\" | .pair_turn = \"reviewer\" | .pair_pr = \"7\"
	| .pair_round = 1 | .verdict_round = 1 | .verdict_findings = 0 | .pair_defer_from = \"$old\""
tmux kill-pane -t "$WPANE"
by_hand y worker-conv
new="y:$PANE"
eq "the partner names the new pane" "$new $new" "$(field '"\(.pair) \(.pair_defer_from)"')"
apex _settle "y:$RPANE" mgr 1 >/dev/null 2>&1 || true
out=$(apex pending)
contains "so the loop carries on" "READY FOR HUMAN REVIEW" "$out"
lacks "not stuck" "STUCK" "$out"
[[ ! -e $APEX_ROOT/mgr/members/$old.json ]] && ok "no record under the old key" || bad "no record under the old key" "there is one"
drop y

# ─── 7. the review of PR #118 ────────────────────────────────────────

# The wrapper now also logs the timers apex arms, and arms none.
print -r -- "#!/bin/sh
if [ \"\$1\" = run-shell ]; then echo \"\$*\" >> '$TMPROOT/timers'; exit 0; fi
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
exists() { [[ -f $APEX_ROOT/mgr/members/$1.json ]] && print yes || print no }
of() { jq -r "$2" "$APEX_ROOT/mgr/members/$1.json" }
# pair <session> <jq for the worker> <jq for the reviewer> — two_records, linked.
pair() {
	two_records "$1"
	W="$1:$WPANE" R="$1:$RPANE"
	local common='.pair_state = "active" | .pair_pr = "7" | .pair_round = 1'
	PANE=$WPANE REC=$WREC; patch "$common | .pair = \"$R\" | .pair_role = \"worker\" | $2"
	PANE=$RPANE REC=$RREC; patch "$common | .pair = \"$W\" | .pair_role = \"reviewer\" | $3"
}

print "\na mark that is no longer true"
new_member A
patch '.status = "working" | .seq = 2'
kill_agent "$PANE"; tick
start_agent "$PANE"
eq "pending says nothing of it" "" "$(apex pending --mark-delivered)"
eq "and drops the mark" null "$(field .gone)"
kill_agent "$PANE"; tick
apex pending --mark-delivered >/dev/null
start_agent "$PANE"; tick
eq "the watcher drops it too" null "$(field .gone)"
kill_agent "$PANE"; tick
contains "so the next death is news, hook or no hook" "agent-exited" "$(apex pending)"
retire

print "\na deferred relay whose target moved"
defer='.pair_defer_target = "%W" | .pair_defer_pair = "%W" | .pair_defer_from = "%R"
	| .pair_defer_text = "fix it" | .pair_defer_prev_round = 1 | .pair_defer_prev_turn = "reviewer"
	| .pair_round = 2 | .pair_turn = "worker"'
pair B . .
for REC in $WREC $RREC; do patch "${${defer//\%W/$W}//\%R/$R}"; done
tmux kill-pane -t "$WPANE"
command rm -f "$TMPROOT/timers"
by_hand B worker-conv
eq "no second timer chain" "" "$(grep -F _pair-defer-check "$TMPROOT/timers" 2>/dev/null || true)"
apex _pair-defer-check "$R" mgr >/dev/null 2>&1 || true
contains "is not taken as delivered" "has since gone or moved" "$(apex pending)"
eq "and the round is rolled back" "1 reviewer" "$(of "$R" '"\(.pair_round) \(.pair_turn)"')"
drop B

print "\na deferred relay whose sender moved"
pair C . .
for REC in $WREC $RREC; do patch "${${defer//\%W/$W}//\%R/$R}"; done
tmux kill-pane -t "$RPANE"
command rm -f "$TMPROOT/timers"
by_hand C reviewer-conv
eq "its timer is armed again, once" 1 "$(grep -cF "_pair-defer-check C:$PANE" "$TMPROOT/timers")"
drop C

print "\na half whose partner has already moved"
pair D '.pair = "D:%999"' .
tmux kill-pane -t "$WPANE"
by_hand D worker-conv
eq "the partner is found by the key it names" "D:$PANE" "$(of "$R" .pair)"
drop D

print "\nboth halves relinking at once"
for i in 1 2 3; do
	pair E$i . .
	tmux split-window -t E$i -d -c "$WT"
	tmux kill-pane -t "$WPANE"; tmux kill-pane -t "$RPANE"
	PANE=$(tmux split-window -t E$i -P -F '#{pane_id}' -c "$WT"); w=$PANE; start_agent "$w"
	PANE=$(tmux split-window -t E$i -P -F '#{pane_id}' -c "$WT"); r=$PANE; start_agent "$r"
	( cd "$WT" && TMUX_PANE=$w apex relink --agent-session worker-conv >/dev/null 2>&1 ) &
	( cd "$WT" && TMUX_PANE=$r apex relink --agent-session reviewer-conv >/dev/null 2>&1 ) &
	wait
	eq "run $i: they name each other" "E$i:$r E$i:$w" "$(of "E$i:$w" .pair) $(of "E$i:$r" .pair)"
	drop E$i
done

print "\na renamed session, or a pane moved to another"
new_member F
patch '.status = "working" | .seq = 2'
tmux rename-session -t F F2
tick
eq "is not gone" 0 "$(gone_events)"
eq "nor reported" "" "$(apex pending)"
eq "nor offered to recover" "Nothing to recover." "$(apex recover)"
tmux new-session -d -s G -x 200 -y 50
tmux join-pane -s "$PANE" -t G
tick
eq "moved, not gone either" 0 "$(gone_events)"
eq "nor offered" "Nothing to recover." "$(apex recover)"
tmux kill-session -t G; command rm -f "$APEX_ROOT"/mgr/members/{F,F2,G}:$PANE.json

# closed <session> <jq> — a member with that record and no pane. Sets REC.
closed() {
	new_member "$1"
	patch "$2"
	tmux kill-session -t "$1"
	tick
}

print "\nwhat counts as finished"
closed H '.status = "idle" | .pair_state = "active" | .pair_done_seq = 1'
contains "not a member paired again since" "agent-exited" "$(apex pending)"
command rm -f "$REC"
closed I '.status = "attention" | .pair_state = "complete"'
eq "a pair completed before pair_done_seq" "" "$(apex pending)"
command rm -f "$REC"
closed J '.status = "attention" | .pair_state = "complete" | .pair_done_seq = 1 | .updated_at = 1'
eq "nor an old one, by the attention escalation" "" "$(apex pending)"
command rm -f "$REC"
closed K '.status = "attention" | .pair_state = "complete" | .pair_done_seq = 1 | .pinged_seq = -1 | .pair_message = "READY"'
out=$(apex pending)
contains "its message is delivered" "READY" "$out"
lacks "without calling it a death" "No agent is running" "$out"
command rm -f "$REC"

print "\nthe reviewer's record is gone, its pane not"
pair L '.pair_turn = "worker" | .seq = 2' .
command rm -f "$RREC"
apex _settle "$W" mgr 2 >/dev/null 2>&1 || true
eq "no record is made for it" no "$(exists "$R")"
contains "the loop says it is stuck" "STUCK" "$(apex pending --mark-delivered)"
tick
eq "and no death of it follows" "" "$(apex pending)"
drop L

print "\nthe worker's record is gone"
pair M . '.pair_turn = "reviewer" | .seq = 2'
command rm -f "$WREC"
tmux kill-pane -t "$WPANE"
apex _settle "$R" mgr 2 >/dev/null 2>&1 || true
eq "no record is made for it either" no "$(exists "$W")"
out=$(apex pending)
contains "the message goes to the one left" "session=$R" "$out"
contains "so it is not lost" "STUCK" "$out"
drop M

print "\nmarks of an earlier life"
new_member N
old_marks='.reaping = 1 | .gone = 1 | .gone_pinged = 1 | .pair_done_seq = 1'
patch "$old_marks"
apex _register-member "$PANE" mgr worker issue:1 "$WT" "" "" autonomous claude "" 1 "" >/dev/null 2>&1 || true
eq "are not kept by registering" "null null null null" "$(field '"\(.reaping) \(.gone) \(.gone_pinged) \(.pair_done_seq)"')"
retire
new_member O
patch ".agent_session_id = \"o-conv\" | .reaping = $(date +%s)"
tmux split-window -t O -d -c "$WT"
tmux kill-pane -t "$PANE"
by_hand O o-conv
eq "nor by a relink" null "$(of "O:$PANE" .reaping)"
drop O

# ─── 8. the second review ────────────────────────────────────────────

# pulls <n> — what <n> pulls after the first one say.
pulls() { local i; for i in {1..$1}; do apex pending --mark-delivered; done }
# marked_then <session> — a worker found dead while its reviewer is reviewing.
marked_then() {
	pair "$1" '.pair_turn = "reviewer" | .seq = 2 | .pinged_seq = 2' \
		'.pair_turn = "reviewer" | .seq = 2 | .verdict_round = 1 | .verdict_findings = 0'
	kill_agent "$WPANE"
	tick
}

print "\nmarked, then finished by the sign-off"
marked_then P
apex _settle "$R" mgr 2 >/dev/null 2>&1 || true
contains "the sign-off is delivered" "READY FOR HUMAN REVIEW" "$(apex pending --mark-delivered)"
eq "and nothing after it" "" "$(pulls 3)"
drop P

print "\nmarked, then unlinked"
marked_then Q
apex unlink "$W" >/dev/null 2>&1 || true
apex pending --mark-delivered >/dev/null
eq "is not reported on every pull" "" "$(pulls 3)"
drop Q

print "\na pair relay to a member moved to another session"
pair S '.pair_turn = "worker"' \
	'.pair_turn = "reviewer" | .seq = 2 | .verdict_round = 1 | .verdict_findings = 2'
tmux new-session -d -s S2 -x 200 -y 50
tmux join-pane -s "$WPANE" -t S2
tmux set-option -p -t "$WPANE" @apex_native_delivery $$
apex _settle "$R" mgr 2 >/dev/null 2>&1 || true
lacks "does not end the loop" "STUCK" "$(apex pending)"
contains "it arrives" "PAIRED REVIEW round 2" "$(apex check "S2:$WPANE")"
contains "and it can be sent to by its old name" "Stored in S2:$WPANE's inbox" "$(apex send "$W" hello 2>&1 || true)"
tick
eq "nor is it dead, by either key" 0 "$(grep -cE "\"agent-gone\",\"session\":\"S2?:$WPANE\"" "$APEX_ROOT/mgr/events.jsonl" || true)"
tmux kill-session -t S2; drop S; command rm -f "$APEX_ROOT/mgr/members/S2:$WPANE.json"

print "\nnode run in a dead member's pane"
for agent in claude pi; do
	new_member T
	patch ".status = \"working\" | .seq = 2 | .agent = \"$agent\""
	kill_agent "$PANE"; tick
	apex pending --mark-delivered >/dev/null
	tmux send-keys -t "$PANE" "$BIN/node -e 'sleep 600'" Enter
	wait_cmd "$PANE" node
	tick
	if [[ $agent == claude ]]; then
		eq "is not claude back" true "$(field '.gone != null')"
		tmux send-keys -t "$PANE" C-c
		wait_cmd "$PANE" zsh
		tick
		eq "so its death is not told again" "" "$(apex pending)"
	else
		eq "may be pi back" null "$(field .gone)"
	fi
	retire
done

print "\na pair completed before the upgrade, its worker given new work"
new_member U
patch '.pair_state = "complete" | .status = "working" | .seq = 5 | .pinged_seq = 4'
kill_agent "$PANE"; tick
contains "a death mid-turn is reported" "agent-exited" "$(apex pending)"
retire
new_member V
patch '.pair_state = "complete" | .status = "attention" | .seq = 5 | .pinged_seq = 5 | .updated_at = 1'
contains "a long wait still gets its reminder" "status=attention" "$(apex pending)"
retire

print "\na deferred relay whose target's record was removed"
pair X . .
for REC in $WREC $RREC; do
	patch ".pair_defer_target = \"$R\" | .pair_defer_pair = \"$R\" | .pair_defer_from = \"$W\"
		| .pair_defer_text = \"look\" | .pair_defer_prev_round = 1 | .pair_defer_prev_turn = \"worker\""
done
command rm -f "$RREC"; tmux kill-pane -t "$RPANE"
apex _pair-defer-check "$W" mgr >/dev/null 2>&1 || true
eq "the rollback does not create it again" no "$(exists "$R")"
contains "the loop says it is stuck" "STUCK" "$(apex pending --mark-delivered)"
tick
eq "and no death of it follows" "" "$(apex pending)"
drop X

# hook <verb> — what the member's own hooks call, from its pane.
hook() { ( cd "$WT" && TMUX_PANE=$PANE apex event "$1" >/dev/null 2>&1 ) || true }

print "\na late hook of a member whose record was removed"
new_member Y
command rm -f "$REC"
hook set; hook notify; hook clear
eq "does not create it again" no "$(exists "$KEY")"
tmux kill-session -t Y
new_member Z
tmux rename-session -t Z Z2
hook set
eq "a renamed member still reports" working "$(of "Z2:$PANE" .status)"
eq "from the one record it has" no "$(exists "$KEY")"
tmux kill-session -t Z2; command rm -f "$REC" "$APEX_ROOT/mgr/members/Z2:$PANE.json"

# ─── 9. the third review ─────────────────────────────────────────────

# sender_gone <session> — the reviewer's findings are deferred on the worker,
# and the reviewer is then removed.
sender_gone() {
	pair "$1" '.seq = 2' .
	for REC in $WREC $RREC; do
		patch ".pair_defer_target = \"$W\" | .pair_defer_pair = \"$W\" | .pair_defer_from = \"$R\"
			| .pair_defer_text = \"look\" | .pair_defer_prev_round = 1 | .pair_defer_prev_turn = \"reviewer\"
			| .pair_round = 2 | .pair_turn = \"worker\""
	done
	command rm -f "$RREC"; tmux kill-pane -t "$RPANE"
}
# stuck_on <member> — the loop's message reaches the manager on <member>.
stuck_on() {
	local out=$(apex pending --mark-delivered)
	contains "the message goes to the half that is left" "session=$1 " "$out"
	contains "saying it is stuck" "PAIRED REVIEW STUCK" "$out"
	contains "on which PR" "PR #7" "$out"
	eq "and its loop is stopped" stuck "$(of "$1" .pair_state)"
	eq "without bringing the sender back" no "$(exists "$R")"
}

print "\nthe sender of a deferred relay is gone, the text still unsent"
sender_gone AA
PANE=$WPANE
kill_agent "$PANE"
tmux send-keys -t "$PANE" "clear; $BIN/claude -e '\$|=1; print \"\\xe2\\x94\\x82 > look   \\xe2\\x94\\x82\\n\"; sleep 600'" Enter
wait_cmd "$PANE" claude
sleep 0.5
apex _settle "$W" mgr 2 >/dev/null 2>&1 || true
stuck_on "$W"
drop AA

print "\nthe sender is gone, and the worker in a new pane"
sender_gone BB
tmux split-window -t BB -d -c "$WT"
tmux kill-pane -t "$WPANE"
by_hand BB worker-conv
apex _settle "BB:$PANE" mgr 2 >/dev/null 2>&1 || true
stuck_on "BB:$PANE"
drop BB

print "\nthe sender is gone, and the check's lock is held"
sender_gone CC
(
	source "$SCRIPTS/lib/apex-state.sh"
	apex_lock_acquire "$APEX_ROOT/mgr/.pair-defer-${R//[^A-Za-z0-9_-]/_}.lock"
	touch "$TMPROOT/holding"
	sleep 8
) &
while [[ ! -e $TMPROOT/holding ]]; do sleep 0.05; done
APEX_LOCK_WAIT=1 apex _pair-defer-check "$W" mgr 999 >/dev/null 2>&1 || true
kill $! 2>/dev/null || true; wait
stuck_on "$W"
drop CC

print "\nan escalation from a member whose record is gone"
pair DD . .
command rm -f "$RREC"
zsh -fc 'script=$1 gone=$2; set --; source "$script" >/dev/null 2>&1
	_pair_escalate mgr "$gone" stuck "PAIRED REVIEW STUCK: on PR #7"' x "$SCRIPTS/tmux-apex.sh" "$R" || true
stuck_on "$W"
drop DD

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
