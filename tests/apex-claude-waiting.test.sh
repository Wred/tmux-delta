#!/usr/bin/env zsh
# Tests that a Claude Code member is reported as blocked or idle from what its
# hooks say, not from its screen (issue #111): agent-tmux-status.sh's reading of
# the payloads, the state tmux-apex.sh keeps, what clears it, and the reports.
#
# The payloads in the fixture were recorded from Claude Code 2.1.358 and go
# through the real hook script; only tmux is fake. The pane shows an empty input
# box unless a test says otherwise, so a reading of it would answer `idle`.
#
# Run: tests/apex-claude-waiting.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
SCRIPTS="$ROOT/scripts"
FIXTURE="$ROOT/tests/fixtures/claude-2.1.358-hooks.jsonl"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-claude-waiting-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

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

# ── fake tmux: options are files, the pane is a file ─────────────────
BIN="$TMPROOT/bin"; mkdir -p "$BIN" "$TMPROOT/opts"
export PATH="$BIN:$PATH" TMUX=fake-socket TMUX_PANE=%1
export XDG_CACHE_HOME="$TMPROOT/cache" OPTS="$TMPROOT/opts"
export PANE_FILE="$TMPROOT/pane" CAPTURES="$TMPROOT/captures"
cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
cmd=$1; shift
target="" unset="" pane="" format=""
local -a rest=()
while (( $# )); do
	case $1 in
		-t) target=${2:-}; shift; (( $# )) && shift ;;
		-qv|-v|-q|-g) shift ;;
		-u) unset=1; shift ;;
		-p) pane=1; shift ;;
		-F|-d) format=${2:-}; shift; (( $# )) && shift ;;
		*) rest+=("$1"); shift ;;
	esac
done
case $cmd in
	set-option)  f="$OPTS/${target//[^A-Za-z0-9]/_}.${rest[1]}"
	             if [[ -n $unset ]]; then command rm -f "$f"; else print -rn -- "${rest[2]:-}" > "$f"; fi ;;
	show-option) f="$OPTS/${target//[^A-Za-z0-9]/_}.${rest[1]}"; [[ -f $f ]] && cat "$f" ;;
	display-message) [[ "$rest" == *pane_current_command* ]] && print -r -- "${STUB_CMD:-claude}" || print -r -- "${STUB_SESSION:-w}" ;;
	list-panes)  [[ $format == '#{pane_id}' ]] && print -r -- '%1' || print -r -- 'w:%1' ;;
	capture-pane) print -r -- x >> "$CAPTURES"; cat "$PANE_FILE" ;;
esac
exit 0
STUB
chmod +x "$BIN/tmux"

RULE=$(printf '─%.0s' {1..60})
IDLE="● Done.

$RULE
❯ 
$RULE
  ⏵⏵ auto mode on"
DIALOG="$RULE
 Bash command

   curl example.com

 Do you want to proceed?
 ❯ 1. Yes
   2. No

 Esc to cancel · Tab to amend"
UNREADABLE='a layout nobody has seen'

MGR=mgr M='w:%1'
source "$SCRIPTS/tmux-apex.sh" >/dev/null 2>&1
APEX_SESSION=$MGR
REC=$(apex_member_file "$MGR" "$M")
TRANSCRIPT="$TMPROOT/projects/abc.jsonl"
SUB=a520d429527cbfae7
mkdir -p "${REC:h}" "${TRANSCRIPT%.jsonl}/subagents"

tmux set-option -t mgr @apex_role manager

# fresh [agent] — a member at work, with nothing on record.
fresh() {
	command rm -f "$OPTS"/_1.*(N) "$OPTS"/w.*(N)
	tmux set-option -p -t %1 @apex_role worker
	tmux set-option -p -t %1 @apex_session "$MGR"
	jq -n --arg a "${1-claude}" '{agent: $a, status: "working", seq: 5, pinged_seq: 5, agent_session_id: "s"}' > "$REC"
	: > "$TRANSCRIPT"; : > "${TRANSCRIPT%.jsonl}/subagents/agent-$SUB.jsonl"; : > "$CAPTURES"
	print -r -- "$IDLE" > "$PANE_FILE"
}
# payload <select> [edit] — a recorded payload, pointed at the test's transcript.
payload() {
	jq -c --arg t "$TRANSCRIPT" "select($1) | .transcript_path = \$t | ${2:-.}" "$FIXTURE" | head -n 1
}
hook() { print -r -- "$2" | "$SCRIPTS/agent-tmux-status.sh" "$1"; }

# The recorded calls, under the names the tests use. $1 edits the payload.
pre()      { hook set        "$(payload '.hook_event_name == "PreToolUse" and (.agent_id | not)' "${1:-.}")"; }
ask()      { hook permission "$(payload '.hook_event_name == "PermissionRequest" and .tool_name == "Bash" and (.agent_id | not)' "${1:-.}")"; }
notified() { hook notify     "$(payload '.notification_type == "permission_prompt"' "${1:-.}")"; }
idled()    { hook notify     "$(payload '.notification_type == "idle_prompt"' "${1:-.}")"; }
batch()    { hook batch      "$(payload '.hook_event_name == "PostToolBatch" and (.agent_id | not)')"; }
interrupt() { hook interrupt "$(payload '.hook_event_name == "Interrupt"')"; }
stop()     { hook clear      "$(payload '.hook_event_name == "Stop"' "${1:-.background_tasks = []}")"; }
session()  { hook session    "$(payload '.hook_event_name == "SessionStart"')"; }
sub_pre()  { hook set        "$(payload '.hook_event_name == "PreToolUse" and .agent_id')"; }
sub_ask()  { hook permission "$(payload '.hook_event_name == "PermissionRequest" and .agent_id')"; }
sub_batch() { hook batch     "$(payload '.hook_event_name == "PostToolBatch" and .agent_id')"; }
WF='.agent_type == "workflow-subagent" and .hook_event_name'
wf_ask()   { hook set "$(payload "$WF == \"PreToolUse\"")"; hook permission "$(payload "$WF == \"PermissionRequest\"")"; }
wf_batch() { hook batch "$(payload "$WF == \"PostToolBatch\"")"; }
wf_stop()  { hook clear "$(payload '.hook_event_name == "Stop" and .background_tasks[0].type == "workflow"' "${1:-.}")"; }

# As a hook of a Claude Code that is <depth> deep: 1 is the pane's own, 2 one
# that it started in a tool call.
ln -s "$(command -v zsh)" "$TMPROOT/claude"
below() {
	local -a run=()
	repeat $1; do run+=("$TMPROOT/claude" -f -c '"$@"; :' _); done
	print -r -- "$3" | "${run[@]}" "$SCRIPTS/agent-tmux-status.sh" "$2"
}
OTHER='.session_id = "other" | .transcript_path = "/elsewhere.jsonl"'

call()     { print -r -- ".tool_use_id = \"$1\" | .tool_input.command = \"$2\""; }
cmd()      { print -r -- ".tool_input.command = \"$1\""; }
# $3 is how many seconds ago it was.
started()  { jq -nc --arg id "$1" --argjson ago "${3:-0}" '{type: "call-started", toolUseId: $id,
	timestamp: (now - $ago | strftime("%Y-%m-%dT%H:%M:%S.123Z"))}' >> "$TRANSCRIPT"; }
result()   { jq -nc --arg id "$1" --argjson ago "${3:-0}" '{type: "user", message: {content: [{type: "tool_result", tool_use_id: $id}]},
	timestamp: (now - $ago | strftime("%Y-%m-%dT%H:%M:%S.123Z"))}' >> "${2:-$TRANSCRIPT}"; }
CALL_ID=$(payload '.hook_event_name == "PreToolUse" and (.agent_id | not)' | jq -r .tool_use_id)
SUB_ID=$(payload '.hook_event_name == "PreToolUse" and .agent_id' | jq -r .tool_use_id)

reason()  { _member_facts "$M" | jq -r '"\(.agent) \(.attention_reason)"'; }
detail()  { _member_facts "$M" | jq -r .attention_detail; }
status()  { jq -r .status "$REC"; }
open()    { jq -r '[.claude.prompts[]?] | length' "$REC"; }
pill()    { print -r -- "$(tmux show-option -p -t %1 -qv @agent_needs_attention):$(tmux show-option -p -t %1 -qv @agent_working)"; }
pending() { STUB_SESSION=mgr _cmd_pending "$@"; }

# ── a prompt, from the hooks alone ───────────────────────────────────
print "a permission prompt"
fresh; pre; ask
eq "is reported before the notification comes" "needs-attention permission-prompt" "$(reason)"
eq "quoting the command" "Bash: touch mock-a.txt (Create a file)" "$(detail)"
eq "without a ping, as another hook may still answer it" "" "$(pending)"
eq "and with the call's id, which the request lacks" "$CALL_ID" "$(jq -r '.claude.prompts[0].id' "$REC")"
notified
out=$(pending --mark-delivered)
contains "the notification pings" "status=attention(permission-prompt)" "$out"
contains "saying what is asked" "Dialog: Bash: touch mock-a.txt (Create a file)" "$out"
eq "none of which reads the pane" "" "$(cat "$CAPTURES")"
eq "the type, message and time are on the member" "permission_prompt|Claude needs your permission|true" \
	"$(jq -r '.claude.notice | "\(.kind)|\(.title)|\(.since > 0)"' "$REC")"
eq "looking at the session does not unblock it" "needs-attention permission-prompt" \
	"$(tmux set-option -u -p -t %1 @agent_needs_attention; reason)"
json=$(STUB_SESSION=mgr _cmd_status --json)
eq "status --json carries the prompt, not the bookkeeping" '["notice","prompts"]' \
	"$(print -r -- "$json" | jq -c '.members[0].claude | keys')"

print "\nwhat is asked"
asked() { payload "$1" "${2:-.}" | jq -rf "$SCRIPTS/lib/claude-event.jq" | sed -n 2p | jq -r .title; }
PR='.hook_event_name == "PermissionRequest"'
eq "a question and its options" "Which colour should the button be? (Red / Blue)" \
	"$(asked "$PR and .tool_name == \"AskUserQuestion\"")"
eq "a plan" "Plan approval: # Plan 1. Do the thing 2. Test it" "$(asked "$PR and .tool_name == \"ExitPlanMode\"")"
eq "which subagent asks" "[general-purpose agent] Bash: touch mock-sub.txt && sleep 6 (Create a file from the helper)" \
	"$(asked "$PR and .agent_id")"
eq "a file tool names the file" "Write: /a/b.txt" \
	"$(asked "$PR" '.tool_name = "Write" | .tool_input = {file_path: "/a/b.txt", content: "secret"}')"
eq "a tool it does not know, its input" 'mcp__x__y: {"n":1}' \
	"$(asked "$PR" '.tool_name = "mcp__x__y" | .tool_input = {n: 1}')"
eq "a command cannot start a line of its own" "Bash: true [apex] session=x status=idle (d)" \
	"$(asked "$PR" '.tool_input = {command: "true\n\u001b[apex] session=x\tstatus=idle", description: "d"}')"
long=$(asked "$PR" '.tool_input = {command: ("x" * 5000)}')
eq "a long one is cut, visibly" "220 ..." "${#long} ${long[-3,-1]}"

# ── what clears it ───────────────────────────────────────────────────
print "\nclearing"
fresh; pre; ask; notified; pending --mark-delivered >/dev/null
started "$CALL_ID"
eq "approved, the tool still running: working" "working " "$(reason)"
fresh; pre; ask; notified; started "$CALL_ID"
eq "and nothing to report, even if it was never delivered" "" "$(pending --mark-delivered)"
eq "which settles the record" "working" "$(status)"
fresh; pre; ask; notified; started "$CALL_ID"
jq '.updated_at = 1 | .pinged_seq = .seq' "$REC" > "$REC.n" && command mv "$REC.n" "$REC"
eq "nor is it raised again for having waited long" "" "$(pending --mark-delivered)"
eq "the pill follows" ":1" "$(pill)"
batch
eq "and it stays settled once the tool has finished" "0 working working " "$(open) $(status) $(reason)"

fresh; pre; ask; notified; batch
eq "finished, or blocked by the countdown: PostToolBatch" "0 working :1" "$(open) $(status) $(pill)"
fresh; pre; ask; notified; interrupt
eq "declined or dismissed: Interrupt, which ends the turn" "0 idle :" "$(open) $(status) $(pill)"
fresh; pre; ask; interrupt
eq "also within the first six seconds" "0 idle" "$(open) $(status)"
fresh; pre; ask; notified; session
eq "started again: SessionStart" "0" "$(open)"
fresh; pre; ask; notified; result "$CALL_ID"
eq "declined where no Interrupt fires (before 2.1.335): back to the pane" "needs-attention idle" "$(reason)"
fresh; pre; interrupt
eq "Esc without a prompt changes nothing, as before" "working :1" "$(status) $(pill)"
fresh; pre; seq=$(jq .seq "$REC"); batch
eq "nor does a batch without one" "$seq working" "$(jq .seq "$REC") $(status)"

print "\nmore than one"
fresh; pre "$(call t1 'npm test')"; ask "$(cmd 'npm test')"; started t1; result t1
pre "$(call t2 'npm test')"; ask "$(cmd 'npm test')"
eq "the same command, asked again after it ran, is open" "needs-attention permission-prompt" "$(reason)"
fresh; pre "$(call t1 one)"; pre "$(call t2 two)"; ask "$(cmd one)"; ask "$(cmd two)"
eq "two at once: the first, which is the one on screen" "Bash: one (Create a file) (+1 more waiting)" "$(detail)"
result t1
eq "then the second" "Bash: two (Create a file)" "$(detail)"

# A sandboxed command's network request notifies, but sends no PermissionRequest.
fresh; pre; ask; started "$CALL_ID" "" 20; notified; print -r -- "$UNREADABLE" > "$PANE_FILE"
eq "a notification after the approval is about another prompt" "needs-attention permission-prompt" "$(reason)"
fresh; pre; ask; result "$CALL_ID" "$TRANSCRIPT" 20; notified; print -r -- "$UNREADABLE" > "$PANE_FILE"
eq "also when that call has finished" "needs-attention permission-prompt" "$(reason)"

print "\na subagent's prompt, with the main conversation going on"
fresh; sub_pre; sub_ask; notified
pre
eq "outlives the main conversation's tool calls" "attention 1:" "$(status) $(pill)"
batch
eq "its batches" "attention 1:" "$(status) $(pill)"
stop .
eq "and its end of turn, while the subagent runs" "attention 1: needs-attention permission-prompt" \
	"$(status) $(pill) $(reason)"
interrupt
eq "and an interrupt" "1 attention" "$(open) $(status)"
sub_batch
eq "until its own batch is settled" "0 working :1" "$(open) $(status) $(pill)"
fresh; sub_pre; sub_ask; notified; stop
eq "or it is gone when the main conversation stops" "0 idle :" "$(open) $(status) $(pill)"
fresh; sub_pre; sub_ask; stop .
eq "one not yet notified does not keep the turn from ending" "1 idle" "$(open) $(status)"
fresh; sub_pre; sub_ask; notified; result "$SUB_ID"
eq "a result in the main transcript is not the subagent's" "needs-attention permission-prompt" "$(reason)"
result "$SUB_ID" "${TRANSCRIPT%.jsonl}/subagents/agent-$SUB.jsonl"
eq "one in its own is" "needs-attention idle" "$(reason)"

print "\na workflow agent's prompt"
fresh; wf_ask; notified; wf_stop
eq "outlives the end of turn, which lists the workflow and not the agent" \
	"attention 1: needs-attention permission-prompt" "$(status) $(pill) $(reason)"
wf_batch
eq "until its own batch is settled" "0 working :1" "$(open) $(status) $(pill)"
fresh; wf_ask; wf_stop '.background_tasks[0].type = "a later kind"'
eq "so it does with a kind of task not known here" 1 "$(open)"
wf_stop '.background_tasks[0].type = "shell"'
eq "but not with one that runs no agents" 0 "$(open)"
mkdir -p "${TRANSCRIPT%.jsonl}/subagents/workflows/wf_1"
fresh; wf_ask; notified
result "$(jq -r '.claude.prompts[0].id' "$REC")" \
	"${TRANSCRIPT%.jsonl}/subagents/workflows/wf_1/agent-$(jq -r '.claude.prompts[0].agent' "$REC").jsonl"
eq "its transcript is found, a level further down" "needs-attention idle" "$(reason)"

print "\nanother Claude Code, started by the member's own"
fresh; below 1 set "$(payload '.hook_event_name == "PreToolUse" and (.agent_id | not)')"; ask; notified
before=$(jq -c '[.agent_session_id, .claude.transcript, .seq]' "$REC")
below 2 session "$(payload '.hook_event_name == "SessionStart"' "$OTHER")"
below 2 set "$(payload '.hook_event_name == "PreToolUse" and (.agent_id | not)' "$OTHER")"
below 2 clear "$(payload '.hook_event_name == "Stop"' "$OTHER | .background_tasks = []")"
eq "leaves an open prompt alone" "1 attention 1: needs-attention permission-prompt" \
	"$(open) $(status) $(pill) $(reason)"
eq "and the conversation on record" "$before" "$(jq -c '[.agent_session_id, .claude.transcript, .seq]' "$REC")"
batch
eq "which is still settled by its own batch" "0 working :1" "$(open) $(status) $(pill)"
below 2 clear "$(payload '.hook_event_name == "Stop"' "$OTHER")"
eq "nor does its end of turn end the member's" "working :1" "$(status) $(pill)"
below 1 session "$(payload '.hook_event_name == "SessionStart"' "$OTHER")"
eq "a new conversation in the member's own Claude Code counts" other "$(jq -r .agent_session_id "$REC")"

print "\nwhoever asked is gone"
fresh; pre; ask; notified
eq "back at a shell: the pane decides, as before" "needs-attention idle" "$(STUB_CMD=zsh reason)"
jq '.agent = "codex"' "$REC" > "$REC.n" && command mv "$REC.n" "$REC"
eq "another agent: its prompt does not count" "" "$(_claude_waiting "$MGR" "$M")"
fresh; pre; ask; notified
jq '.issue = "1" | .review_pr = ""' "$REC" > "$REC.n" && command mv "$REC.n" "$REC"
_cmd_register_member %1 "$MGR" worker issue:1 "$TMPROOT" "" "" "" claude "" 1 "" >/dev/null 2>&1
eq "a member registered on the same pane starts without it" null "$(jq -c .claude "$REC")"
fresh; pre; ask; notified
jq --arg wt "${PWD:A}" '.worktree = $wt' "$REC" > "${REC%/*}/w:%7.json"; command rm -f "$REC"
tmux set-option -u -p -t %1 @apex_role
_cmd_relink --agent-session s >/dev/null 2>&1
eq "and so does one relinked to a new pane" "worker null" \
	"$(tmux show-option -p -t %1 -qv @apex_role) $(jq -c .claude "$REC")"

# ── idle ────────────────────────────────────────────────────────────
print "\nidle"
fresh; print -r -- "$UNREADABLE" > "$PANE_FILE"; idled
eq "is reported whatever the pane looks like" "needs-attention idle" "$(reason)"
print -r -- "$DIALOG" > "$PANE_FILE"
eq "even like a dialog" "needs-attention idle" "$(reason)"
print -r -- "API Error: 500 boom"$'\n\n'"$IDLE" > "$PANE_FILE"
eq "but a turn that died is still told apart" "needs-attention interrupted" "$(reason)"
fresh; sub_pre; sub_ask; idled
eq "nothing is open once it is idle" "0 needs-attention idle" "$(open) $(reason)"

# ── without the new hooks, or the type ───────────────────────────────
print "\nfalling back"
fresh; notified; print -r -- "$UNREADABLE" > "$PANE_FILE"
eq "a prompt without a request is still one" "needs-attention permission-prompt" "$(reason)"
eq "with the message to go by" "Claude needs your permission" "$(detail)"
print -r -- "$DIALOG" > "$PANE_FILE"
eq "or the pane, where that says more" "curl example.com" "${${(s: | :)$(detail)}[2]}"
# Sessions with the hooks from before this send nothing when it is declined.
print -r -- "$IDLE" > "$PANE_FILE"
eq "but not once the input box is back" "needs-attention idle" "$(reason)"
tmux set-option -u -p -t %1 @agent_needs_attention
eq "and then looking at the session does unblock it" "idle " "$(reason)"
fresh; notified 'del(.notification_type)'
eq "without the type nothing is recorded" null "$(jq -c '.claude.notice' "$REC")"
eq "and the pane decides" "needs-attention idle" "$(reason)"
print -r -- "$DIALOG" > "$PANE_FILE"
eq "as before" "needs-attention permission-prompt" "$(reason)"
fresh; notified '.notification_type = "auth_success"'
eq "so it does for the other types" "null needs-attention idle" "$(jq -c .claude.notice "$REC") $(reason)"
fresh codex; pre; ask; notified
eq "codex sends the same payloads but is left alone" "null needs-attention idle" "$(jq -c .claude "$REC") $(reason)"

# ── not typing into a dialog ─────────────────────────────────────────
print "\ntyping"
guard() { if _pane_dialog_open %1; then print refuse; else print allow; fi }
fresh; eq "an idle member can be typed into" allow "$(guard)"
pre; ask; eq "not with a prompt on record, whatever the pane shows" refuse "$(guard)"
started "$CALL_ID"; eq "until it is approved" allow "$(guard)"
print -r -- "$DIALOG" > "$PANE_FILE"
eq "a dialog on screen is refused with nothing on record" refuse "$(guard)"
fresh; idled; print -r -- "$DIALOG" > "$PANE_FILE"
eq "and when the hooks say idle" refuse "$(guard)"
fresh; notified; print -r -- "$UNREADABLE" > "$PANE_FILE"
eq "a notification alone is enough to refuse" refuse "$(guard)"
print -r -- "$DIALOG" > "$PANE_FILE"; eq "with its dialog on screen too" refuse "$(guard)"
print -r -- "$IDLE" > "$PANE_FILE"; eq "but not once the input box is back" allow "$(guard)"

# ── wiring ───────────────────────────────────────────────────────────
print "\nwiring"
HOOKS="$ROOT/claude-plugin/hooks/hooks.json"
eq "each event has its verb" "Interrupt interrupt
Notification notify
PermissionRequest permission
PostToolBatch batch
PreToolUse set
SessionStart session
Stop clear" "$(jq -r '.hooks | to_entries[] | .key as $e | .value[].hooks[]
	| select(.command | test("agent-tmux-status")) | "\($e) \(.command | split(" ") | last)"' "$HOOKS" | sort)"
eq "PermissionRequest can neither answer the prompt nor delay it" true \
	"$(jq '.hooks.PermissionRequest | all(.[].hooks[]; .async == true)' "$HOOKS")"
fresh; pre
eq "and prints nothing" "" "$(ask 2>&1)"
fresh; tmux set-option -u -p -t %1 @apex_role
before=$(cat "$REC"); ask; batch; interrupt; session
eq "a pane that is no member is left alone" "$before :" "$(cat "$REC") $(pill)"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
