#!/usr/bin/env zsh
# Tests why-does-this-member-want-attention classification and how it is
# reported: scripts/tmux-apex.sh's _attention_reason_of, the attention_reason /
# attention_detail facts, and the `status` / `pending` lines that carry them
# (issue #63).
#
# `@agent_needs_attention` is a boolean, and three situations set it — blocked
# at a permission/safety dialog, a turn killed mid-response, and an ordinary
# end-of-turn. Only the first two need a decision, and neither produces any
# further transition, so neither produces any further ping. From the ping line
# alone all three used to read identically; one cost seven hours.
#
# The classifier is a pure function of a `tmux capture-pane` capture, so a
# fake tmux on PATH is enough — no live agent, no real pane.
#
# Run: tests/apex-attention.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-attention-test.XXXXXX")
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
lacks() {
	if [[ $3 != *$2* ]]; then ok "$1"
	else bad "$1" "expected NOT to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi
}

# ── fake tmux ────────────────────────────────────────────────────────
# $PANE_FILE is the rendered pane; @agent_needs_attention comes from
# $ATTENTION so a test can put the member in and out of the state.
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
export PATH="$BIN:$PATH"
export TMUX=fake-socket
export XDG_CACHE_HOME="$TMPROOT/cache"
export PANE_FILE="$TMPROOT/pane"
export ATTENTION=""
export CAPTURES="$TMPROOT/captures"
: > "$PANE_FILE"

cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
capture-pane) print -r -- "$*" >> "$CAPTURES"; cat "$PANE_FILE" ;;
display-message) print -r -- "${STUB_SESSION:-manager}" ;;
list-panes)
	# The member below is w:%1; -a is the liveness probe.
	if [[ " $* " == *" -a "* ]]; then print -r -- 'w:%1'
	else print -r -- '%1'; fi
	;;
show-option)
	# -p is pane-scoped (a member), otherwise session-scoped (the manager);
	# `_sopt` picks between them off the id shape and `_resolve_manager`
	# needs the session-scoped answer to be "manager".
	case "$*" in
		*@agent_needs_attention*) print -r -- "${ATTENTION:-}" ;;
		*@agent_working*)         : ;;
		*@apex_role*)
			if [[ " $* " == *" -p "* ]]; then print -r -- worker
			else print -r -- manager; fi ;;
		*@apex_task*)             : ;;
		*@apex_session*)          print -r -- "${APEX_SESSION_OPT:-}" ;;
		*) : ;;
	esac
	;;
*) : ;;
esac
exit 0
STUB
chmod +x "$BIN/tmux"

MGR=manager
export STUB_SESSION="$MGR"
source "$SCRIPTS/tmux-apex.sh" >/dev/null 2>&1
APEX_SESSION="$MGR"

# ── fixtures ─────────────────────────────────────────────────────────
# Claude Code draws the permission dialog in the same box as the prompt, so
# the shape — a numbered choice list, with or without the selection caret —
# is what the classifier keys on, not any wording we picked.
DIALOG=$(print -l -- \
	'  ⎿  Running…' \
	'╭───────────────────────────────────────────────╮' \
	'│ Bash command                                  │' \
	'│                                               │' \
	'│   rm -f $TMPDIR/*                             │' \
	'│   Clean the test scaffold                     │' \
	'│                                               │' \
	'│ Do you want to proceed?                       │' \
	'│ ❯ 1. Yes                                      │' \
	'│   2. Yes, and do not ask again                │' \
	'│   3. No, and tell Claude what to do (esc)     │' \
	'╰───────────────────────────────────────────────╯')

IDLE=$(print -l -- \
	'  ⎿  Pushed to origin' \
	'· Done (14 tool uses)' \
	'╭───────────────────────────────────────────────╮' \
	'│ >                                             │' \
	'╰───────────────────────────────────────────────╯')

SLEPT=$(print -l -- \
	'  ⎿  Wrote scripts/thing.sh' \
	'Your computer went to sleep mid-response. The response above may be incomplete.' \
	'╭───────────────────────────────────────────────╮' \
	'│ >                                             │' \
	'╰───────────────────────────────────────────────╯')

APIERR=$(print -l -- \
	'API Error: 500 {"type":"error","error":{"type":"api_error"}}' \
	'╭───────────────────────────────────────────────╮' \
	'│ >                                             │' \
	'╰───────────────────────────────────────────────╯')

# The classifier answers "<reason>\t<detail>" on one line; split it the way
# every caller does.
reason_of() { local r; r=$(_attention_reason_of "$1"); print -r -- "${r%%$'\t'*}" }
detail_of() { local r; r=$(_attention_reason_of "$1"); print -r -- "${r#*$'\t'}" }

# ── classification ───────────────────────────────────────────────────
print "classification"
eq "a permission dialog classifies as permission-prompt" permission-prompt "$(reason_of "$DIALOG")"
eq "an empty input box classifies as idle"               idle              "$(reason_of "$IDLE")"
eq "a sleep-interrupted turn classifies as interrupted"  interrupted       "$(reason_of "$SLEPT")"
eq "an API error classifies as interrupted"              interrupted       "$(reason_of "$APIERR")"

# `unknown` is deliberately its own answer. The reassuring case is the one
# that gets ignored, and the defect was a state that could not tell "fine"
# from "stuck" apart.
eq "an unreadable pane classifies as unknown" unknown "$(reason_of "")"
eq "a pane with neither dialog nor box is unknown" unknown \
	"$(reason_of "$(print -l -- 'Select a login method:' 'nothing here looks like a box')")"
eq "a missing pane id is unknown, not idle" unknown \
	"$(r=$(_pane_attention_reason ""); print -r -- "${r%%$'\t'*}")"

print "not false-positived by ordinary output"
# Every dialog signal is gated on the line being box-framed, because the
# dialog is drawn inside the box and agent output is not. Ungated, an
# ordinary end-of-turn recap counts as a choice list and a finished worker
# reports as blocked at a safety prompt — the mirror image of issue #63, and
# it lands somewhere worse than a wrong label: `status` suppresses the
# unsent-input warning for a permission-prompt member, so a misclassification
# hides a real stuck-send too.
eq "a single numbered line in output is not a dialog" idle \
	"$(reason_of "$(print -l -- 'Plan:' '1. read the file' '│ > │')")"
eq "an unframed recap with several numbered lines is not a dialog" idle \
	"$(reason_of "$(print -l -- 'Here is what I did:' '1. Fixed the parser' '2. Added a test' '3. Updated the README' '│ > │')")"
eq "…and neither is one with a question above it" idle \
	"$(reason_of "$(print -l -- 'I can take this two ways. Which do you want?' '1. Patch the caller' '2. Patch the callee' '│ > │')")"
# Being inside a box is not enough either: agents on this repo draw bordered
# tables constantly, and a numbered one has every signal a dialog has except
# the selection caret Claude Code renders on exactly one choice.
eq "a box-drawn numbered table is not a dialog" idle \
	"$(reason_of "$(print -l -- \
		'┏━━━━━━┳━━━━━━━━━━━━━━━━━━━━━━┓' \
		'┃ Rank ┃ Fix                  ┃' \
		'┃ 1.   gate the dialog match  ┃' \
		'┃ 2.   anchor the notices     ┃' \
		'┗━━━━━━┻━━━━━━━━━━━━━━━━━━━━━━┛' \
		'│ >                           │')")"
# The caret-less arm survives, because it is the fallback for a dialog whose
# caret did not render — it pays for the looseness with a question line.
eq "a caret-less dialog with a question still classifies" permission-prompt \
	"$(reason_of "$(print -l -- '╭──╮' '│ Bash command │' '│ Do you want to proceed? │' '│ 1. Yes │' '╰──╯')")"
# The notice has to have been *printed*, not typed: a member whose own input
# box quotes the phrase has not been interrupted by anything.
eq "the interrupt phrase inside the input box is not an interrupt" idle \
	"$(reason_of "$(print -l -- '│ > next up: better api error handling │')")"
# …and printed as its own line, not mentioned mid-sentence. Workers on this
# repo narrate error-handling work constantly, and a false positive here tells
# the manager to go send a worker that finished cleanly.
eq "a narrated api error is not an interrupt" idle \
	"$(reason_of "$(print -l -- 'I added a retry wrapper so an API error no longer aborts the poller.' '│ > │')")"
eq "…nor is prose about incompleteness" idle \
	"$(reason_of "$(print -l -- 'Caveat: the pattern list may be incomplete, so I left a TODO.' '│ > │')")"
# Leading decoration is stripped before the prefix match, so a gutter-marked
# notice still counts.
eq "a decorated notice still classifies as interrupted" interrupted \
	"$(reason_of "$(print -l -- '· API Error: 500 upstream connect error' '│ > │')")"
# The prefix is short enough to survive a narrow pane wrapping the notice.
eq "a wrapped sleep notice still classifies as interrupted" interrupted \
	"$(reason_of "$(print -l -- 'Your computer went to sleep' 'mid-response. The response above may be incomplete.' '│ > │')")"
# A live dialog outranks an error notice above it — the dialog is what is
# blocking now, and answering it unblocks the pane either way.
eq "a dialog outranks an earlier API error" permission-prompt \
	"$(reason_of "$(print -l -- 'API Error: 500' "$DIALOG")")"

print "detail"
# The reason says which situation; the dialog's own text says what the answer
# should be. In the case this was written for the right answer was *decline*,
# and only the command text could have said so.
d=$(detail_of "$DIALOG")
contains "the detail names the tool"        "Bash command"     "$d"
contains "…and the command itself"          'rm -f $TMPDIR/*'  "$d"
contains "…and the question being asked"    "Do you want to proceed?" "$d"
lacks    "…and not the choice list"         "1. Yes"           "$d"
contains "an interrupt detail carries the notice" "went to sleep mid-response" \
	"$(detail_of "$SLEPT")"
eq "a clean idle pane has no detail" "" "$(detail_of "$IDLE")"
# The caret line is the frame, not the question — it must never leak into the
# detail the manager reads to make the decision.
lacks "the detail never carries the prompt caret" ">" "$(detail_of "$DIALOG")"

# A ping line has to stay a line.
LONG=$(print -l -- '╭──╮' "│ $(printf 'x%.0s' {1..400}) │" '│ Do you want to proceed? │' '│ ❯ 1. Yes │' '│ 2. No │' '╰──╯')
if (( ${#$(detail_of "$LONG")} <= 240 )); then
	ok "a huge dialog is truncated"
else
	bad "a huge dialog is truncated" "detail was ${#$(detail_of "$LONG")} chars"
fi

# ── facts ────────────────────────────────────────────────────────────
print "member facts"
member() {
	apex_init_dirs "$MGR"
	jq -nc --arg st "$1" --argjson seq "$2" --argjson p "$3" \
		--argjson t "$(( $(date +%s) - ${4:-5} ))" --arg agent "${5:-claude}" \
		'{role:"worker", worktree:"", issue:"9", review_pr:"", agent:$agent,
		  status:$st, seq:$seq, pinged_seq:$p, pair_message:"",
		  spawned_at:$t, updated_at:$t}' \
		> "$(apex_member_file "$MGR" 'w:%1')"
}

member attention 5 5
print -r -- "$DIALOG" > "$PANE_FILE"
ATTENTION=1
facts=$(_member_facts 'w:%1')
eq "facts report the reason"  permission-prompt "$(printf '%s' "$facts" | jq -r .attention_reason)"
contains "facts carry the detail" 'rm -f $TMPDIR/*' "$(printf '%s' "$facts" | jq -r .attention_detail)"
eq "…and still report the boolean state" needs-attention "$(printf '%s' "$facts" | jq -r .agent)"

# Computed only for members actually in the state: a working team must not
# pay a capture-pane per member per `status`.
ATTENTION=""
facts=$(_member_facts 'w:%1')
eq "a member not wanting attention has no reason" "" \
	"$(printf '%s' "$facts" | jq -r .attention_reason)"

# ── reporting ────────────────────────────────────────────────────────
print "status"
ATTENTION=1
member attention 5 5
out=$(_cmd_status 2>&1)
contains "the AGENT column carries the reason" "needs-attention(permission-prompt)" "$out"
contains "…and the dialog text is printed"     'rm -f $TMPDIR/*' "$out"
contains "…and says answering it is the unblock" "answer in its pane" "$out"
# The dialog is drawn in the prompt's own box, so the unsent-input heuristic
# reads its selected choice as typed text. Reporting that invites submitting
# it, which is answering a safety prompt by accident.
lacks "…and does not report the choice list as unsent input" \
	"Unsent text" "$out"
eq "--json carries the reason" permission-prompt \
	"$(_cmd_status --json 2>/dev/null | jq -r '.members[0].attention_reason')"

print "pending"
member attention 5 -1
out=$(_cmd_pending 2>/dev/null)
contains "the ping line names the reason"  "status=attention(permission-prompt)" "$out"
contains "…and quotes the dialog"          "Do you want to proceed?" "$out"
contains "…and says it will not ping again" "will not move or report again" "$out"

print -r -- "$SLEPT" > "$PANE_FILE"
member attention 5 -1
out=$(_cmd_pending 2>/dev/null)
contains "an interrupted member reads differently" "status=attention(interrupted)" "$out"
contains "…and is told to carry on"                "send w:%1" "$out"

print -r -- "$IDLE" > "$PANE_FILE"
member attention 5 -1
out=$(_cmd_pending 2>/dev/null)
contains "a clean idle member says so" "status=attention(idle)" "$out"
lacks "…and is not dressed up as blocked" "permission" "$out"

# ── pi: recorded facts, not the pane (issue #87) ─────────────────────
print "pi facts"
# The member's own `event` calls, as the pi extension makes them through
# agent-tmux-status.sh. The stub's display-message answers the manager, so say
# which member this is directly.
_cur_member() { print -r -- 'w:%1' }
export APEX_SESSION_OPT="$MGR"
EVENTS=$(apex_events_file "$MGR")
member working 5 5 5 pi
: > "$EVENTS"
DELTA_AGENT_EVENT='{"event":"turn_start"}' _cmd_event set
DELTA_AGENT_EVENT='{"event":"dialog","kind":"confirm","title":"Allow rm -rf build?"}' _cmd_event notify
ATTENTION=1
# The pane says idle; the reported fact is what counts.
print -r -- "$IDLE" > "$PANE_FILE"
: > "$CAPTURES"
facts=$(_member_facts 'w:%1')
eq "a pi dialog is the reason" dialog "$(printf '%s' "$facts" | jq -r .attention_reason)"
eq "…with its title and kind as the detail" "Allow rm -rf build? (confirm)" \
	"$(printf '%s' "$facts" | jq -r .attention_detail)"
apex_member_merge "$MGR" 'w:%1' '{"pinged_seq":-1}'
out=$(_cmd_pending 2>/dev/null)
contains "the ping names the dialog" "status=attention(dialog)" "$out"
contains "…and quotes its text"       "Dialog: Allow rm -rf build? (confirm)" "$out"
lacks "…and never says unknown"       "unknown" "$out"
# `status` still reads the input box for its unsent-text note; the ping does not.
eq "neither the facts nor the ping read the pane" "" "$(cat "$CAPTURES")"
json=$(_cmd_status --json 2>/dev/null)
eq "status --json carries the dialog" "Allow rm -rf build?" "$(printf '%s' "$json" | jq -r '.members[0].dialog.title')"
eq "…and the turn start" true "$(printf '%s' "$json" | jq '.members[0].turn_started_at > 0')"

DELTA_AGENT_EVENT='{"event":"dialog_end"}' _cmd_event set
ATTENTION=""
eq "answering it clears the dialog" null "$(jq -c .dialog "$(apex_member_file "$MGR" 'w:%1')")"
_cmd_event injected 7
_cmd_event injected nonsense
DELTA_AGENT_EVENT='{"event":"turn_end"}' _cmd_event clear
DELTA_AGENT_EVENT='{"event":"bogus"}' _cmd_event set
json=$(_cmd_status --json 2>/dev/null)
eq "status --json carries the injected inbox line" 7 "$(printf '%s' "$json" | jq -r '.members[0].inbox_injected_line')"
eq "…and the turn end" true "$(printf '%s' "$json" | jq '.members[0].turn_ended_at > 0')"
eq "events.jsonl has each fact once, in order" \
	'turn_start,dialog:Allow rm -rf build?,dialog_end,inbox_injected:7,turn_end' \
	"$(jq -rs 'map(select(.event != "status" and .event != "agent-session"))
		| map(.event + (if .title then ":" + .title elif .line then ":" + (.line|tostring) else "" end)) | join(",")' "$EVENTS")"
eq "…each naming the member" true "$(jq -s 'map(select(.event != "agent-session")) | all(.session == "w:%1")' "$EVENTS")"
eq "…and recent_events in status --json shows them" true \
	"$(printf '%s' "$json" | jq '[.recent_events[].event] | index("inbox_injected") != null')"

# opencode's plugin tells of another conversation without another report (issue #190):
# a second `set` would take a seq, and with it wake the manager for an escalated pair.
member working 5 5 5 opencode
apex_member_merge "$MGR" 'w:%1' '{"agent_session_id":"ses_a","pinged_seq":4,"pair_message":"stuck"}'
before=$(jq -cS 'del(.agent_session_id)' "$(apex_member_file "$MGR" 'w:%1')")
: > "$EVENTS"
DELTA_AGENT_SESSION_ID=ses_b _cmd_event conversation
eq "the conversation on record is the new one" ses_b "$(apex_member_get "$MGR" 'w:%1' agent_session_id)"
eq "…and nothing else of the record changed" "$before" "$(jq -cS 'del(.agent_session_id)' "$(apex_member_file "$MGR" 'w:%1')")"
eq "…nor is there another event" agent-session "$(jq -rs 'map(.event) | join(",")' "$EVENTS")"

# A non-pi member is read off the pane exactly as before, whatever its record says.
member attention 5 5 5 claude
apex_member_merge "$MGR" 'w:%1' '{"dialog":{"kind":"confirm","title":"x","since":1}}'
ATTENTION=1
print -r -- "$DIALOG" > "$PANE_FILE"
: > "$CAPTURES"
eq "a claude member still classifies off the pane" permission-prompt \
	"$(_member_facts 'w:%1' | jq -r .attention_reason)"
[[ -s $CAPTURES ]] && ok "…by reading it" || bad "…by reading it" "no capture-pane"
# A pi member with no fact recorded (an older extension) falls back to the pane.
member attention 5 5 5 pi
eq "a pi member with no recorded dialog falls back to the pane" permission-prompt \
	"$(_member_facts 'w:%1' | jq -r .attention_reason)"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
