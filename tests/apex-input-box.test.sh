#!/usr/bin/env zsh
# Reading Claude Code's input box and dialogs off a pane (issue #105): Claude
# Code puts a no-break space after the caret, paints its placeholder dim, and
# draws dialogs with no frame.
#
# tests/fixtures/claude-2.1.358-* are the bottom of real captures; *.ansi ones
# were taken with `capture-pane -e`.
#
# Run: tests/apex-input-box.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
FIX="$ROOT/tests/fixtures"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-input-box-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT
export XDG_CACHE_HOME="$TMPROOT/cache"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }

source "$ROOT/scripts/tmux-apex.sh" >/dev/null 2>&1

# The tmux() fakes below see what is typed as the `send-keys` it amounts to, their
# pane being in no mode. Not through `$(…)`, which would lose what they count.
_type_unless_mode() {
	if (( $# > 3 )); then tmux send-keys -t "$1" -l -- "$(cat)"; else tmux ${=2}; fi
}

N=$'\xc2\xa0' E=$'\e'
RULE=────────────────────────────────────────
screen() { print -r -- "$1"$'\n'"$RULE"$'\n'"$2"$'\n'"$RULE"$'\n'"  ⏵⏵ auto mode on" }
reason_of() { local r; r=$(_attention_reason_of "$1"); print -r -- "${r%%$'\t'*}" }
both() { eq "$1: reason" "$2" "$(reason_of "$4")"; eq "$1: box" "$3" "$(_box_line_of "$4")" }

OLD='❯ an earlier message'

for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	export LC_ALL=$loc
	print "[$loc] the table in the issue"
	both "no-break space, empty"               idle ""         "$(screen '● ok' "❯$N")"
	both "no-break space, draft"               idle "my draft" "$(screen '● ok' "❯${N}my draft")"
	both "no-break space, empty, old message"  idle ""         "$(screen "$OLD" "❯$N")"
	both "no-break space, draft, old message"  idle "my draft" "$(screen "$OLD" "❯${N}my draft")"
	# capture-pane trims the space, leaving a bare caret.
	both "space, empty, old message"           idle ""         "$(screen "$OLD" "❯")"
	both "space, draft"                        idle "my draft" "$(screen '● ok' "❯ my draft")"
	both "space, draft, old message"           idle "my draft" "$(screen "$OLD" "❯ my draft")"

	print "[$loc] multi-line drafts"
	both "two lines" idle "line one" "$(screen "$OLD" "❯${N}line one"$'\n  line two')"
	eq "…all of it"  "line one line two" "$(_box_text_of "$(screen "$OLD" "❯${N}line one"$'\n  line two')")"
	both "an empty first line" idle "line two" "$(screen "$OLD" "❯$N"$'\n  line two')"
	both "the caret scrolled away" idle "line 15" \
		"$(print -l -- '─── ↑ 14 more ────────' '  line 15' '  line 16' "$RULE" '  footer')"
	both "a draft quoting an error is not an interrupt" idle "fix this:" \
		"$(screen $'\n● ok\n\n\n' "❯${N}fix this:"$'\n  API Error: 500')"
	both "an error above the box is one" interrupted "" "$(screen '  ⎿  API Error: 500' "❯$N")"

	print "[$loc] real captures"
	cap=$(<"$FIX/claude-2.1.358-idle.ansi")
	[[ $cap == *❯$N* ]] && ok "the idle capture has its no-break space" || bad "no-break space" "missing"
	both "idle, dim placeholder" idle "" "$cap"
	eq "…nor is the placeholder a draft" "" "$(_box_text_of "$cap")"
	cap=$(<"$FIX/claude-2.1.358-multiline.ansi")
	both "multi-line draft" idle "first line of draft" "$cap"
	eq "…all of it" "first line of draft second line" "$(_box_text_of "$cap")"
	for f in permission permission-narrow permission-command permission-stash question; do
		eq "$f dialog" permission-prompt "$(reason_of "$(<"$FIX/claude-2.1.358-$f.txt")")"
	done
	r=$(_attention_reason_of "$(<"$FIX/claude-2.1.358-permission.txt")")
	eq "the detail says what is asked" \
		"Bash command | Touch the permission probe file in the scratchpad | touch /tmp/scratch/perm-probe | Do you want to proceed?" \
		"${r#*$'\t'}"
	both "a dialog taller than the usual window" permission-prompt "1. Yes" \
		"$(print -l -- "$RULE" ' Bash command' ${(f)"$(printf ' echo %s\n' {1..40})"} \
			' Do you want to proceed?' ' ❯ 1. Yes' '   2. No' '' ' esc to cancel')"
	eq "a numbered draft is not a dialog" idle \
		"$(reason_of "$(screen '● ok' "❯${N}1. first"$'\n  2. second')")"
done
unset LC_ALL

# The capture in the issue: no rule above it at all, only a dashed one.
DASH=╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
BLOCKED=$(print -l -- $DASH ' Dangerous rm operation on critical' ' path: /home/user' \
	' ⚠ Claude Code will automatically block' ' this request in 1:06, to avoid' \
	' holding up an unattended session' '' '' ' Do you want to proceed?' \
	' ❯ 1. Yes' '   2. No' ' ↑ 9 more lines' ' tab to amend · esc to cancel')
# A dialog with nothing numbered in it.
PICKER=$(print -l -- "$RULE" ' Resume a session' ' ❯ fix the tests' '   add a feature' '' ' enter to select · esc to cancel')

print "a permission prompt with no side border"
eq "reads as one" permission-prompt "$(reason_of "$BLOCKED")"
r=$(_attention_reason_of "$BLOCKED")
[[ ${r#*$'\t'} == *'Do you want to proceed?' ]] && ok "the detail has the question" || bad "the detail has the question" "$r"
[[ ${r#*$'\t'} == 'Dangerous rm operation on critical | path: /home/user'* ]] \
	&& ok "and what it is about" || bad "and what it is about" "$r"
eq "an agent's numbered list above the box is not one" idle \
	"$(reason_of "$(screen $' ❯ 1. Yes\n   2. No\n esc to cancel' "❯$N")")"
eq "nor is a framed one quoted above the box" idle \
	"$(reason_of "$(screen $'│ Proceed?    │\n│ ❯ 1. Yes    │\n│   2. No     │' "❯$N")")"

# The other layout: the command and its warning carry a left border, the
# question and the choices do not.
SIDED=$(print -l -- $DASH ' │ rm -rf "$HOME"/*' $DASH ' │ Dangerous rm operation on critical path' \
	' Do you want to proceed?' ' ❯ 1. Yes' '   2. No' '' ' tab to amend · esc to cancel')
eq "with a left border on the command: reads the same" permission-prompt "$(reason_of "$SIDED")"
r=$(_attention_reason_of "$SIDED")
eq "…and quotes it" 'rm -rf "$HOME"/* | Dangerous rm operation on critical path | Do you want to proceed?' "${r#*$'\t'}"

STASH=$(<"$FIX/claude-2.1.358-permission-stash.txt")
print "a prompt with a draft box under it"
eq "reads as one" permission-prompt "$(reason_of "$STASH")"
r=$(_attention_reason_of "$STASH")
eq "…quoting the command, not the draft" \
	"Bash command | Touch the stash-probe file in the scratchpad path | touch /tmp/scratch/stash-probe | Do you want to proceed?" \
	"${r#*$'\t'}"
eq "the draft is still read" "half a thought" "$(_box_line_of "$STASH")"

PLANSTASH=$(<"$FIX/claude-2.1.358-plan-stash.txt")
NOTICE="Claude has a question for you. It shows once you send or clear what you're typing."
print "plan approval hidden behind a draft"
eq "reads as a dialog" permission-prompt "$(reason_of "$PLANSTASH")"
r=$(_attention_reason_of "$PLANSTASH")
eq "…with the notice as the detail" "$NOTICE" "${r#*$'\t'}"
# A tip can sit under the notice, a numbered list above it, and it can wrap.
r=$(_attention_reason_of "$(screen $'1. one\n│ 2. two │\nClaude has a question for you. It shows once\nyou send or clear what you\'re typing.\n   tmux focus-events off' "❯${N}hold on")")
eq "wrapped, under a list and over a tip" "permission-prompt	$NOTICE" "$r"

print "plan approval"
r=$(_attention_reason_of "$(print -l -- '● Bash(npm test)' '  ⎿  12 passed' '● All green, moving on.' '' \
	"$(<"$FIX/claude-2.1.358-plan.txt")")")
eq "reads as a dialog" permission-prompt "${r%%$'\t'*}"
eq "…quoting the plan, not the output above" \
	"Here is Claude's plan: | touch a file | Would you like to proceed?" "${r#*$'\t'}"

print "what only looks like a dialog"
ASKED=$'1. patch the caller\n2. patch the callee\n│ Shall I go on? │'
QUOTED=$(screen "$ASKED" "❯${N}match the footer esc to cancel")
eq "the footer phrase typed into the box" idle "$(reason_of "$QUOTED")"
_dialog_open "$QUOTED" && bad "…does not block a send" "read as a dialog" || ok "…does not block a send"
CODEX=$(print -l -- '┃ 1.  │ the caller quotes it wrong   ┃' '┃ 2.  │ no test covers it ┃' \
	'┃ Fix both now?                 ┃' '' '›')
_dialog_open "$CODEX" && bad "a bordered list with a question does not block a send" "read as a dialog" \
	|| ok "a bordered list with a question does not block a send"

print "a table above a dialog"
r=$(_attention_reason_of "$(print -l -- '│ # │ File │' '│ 1 │ a.sh │' '' \
	"$(<"$FIX/claude-2.1.358-permission.txt")")")
eq "stays out of the detail" \
	"Bash command | Touch the permission probe file in the scratchpad | touch /tmp/scratch/perm-probe | Do you want to proceed?" \
	"${r#*$'\t'}"

print "nothing is typed into a dialog"
typeset -a SENT
tmux() {
	case $1 in
		capture-pane) print -r -- "$SCREEN" ;;
		send-keys) SENT+=("${(j: :)@[4,-1]}") ;;
	esac
}
# send_to <screen> — sets RC and SENT, without a subshell to lose them in.
send_to() {
	SCREEN=$1; SENT=(); RC=0
	_send_to_pane %1 "approve 1" >/dev/null 2>&1 || RC=$?
}
for name in BLOCKED SIDED STASH PLANSTASH PICKER; do
	send_to "${(P)name}"
	eq "$name: refused" 3 "$RC"
	eq "$name: no key sent, Enter included" "" "$SENT"
done
send_to "$(<"$FIX/claude-2.1.358-permission.txt")"
eq "the captured permission dialog: no key sent" "" "$SENT"
send_to "$CODEX"
eq "a bordered list with a question is typed into" "-l -- approve 1 Enter" "${SENT[(r)-l*]} ${SENT[(r)Enter]}"
send_to "$(screen '● ok' "❯$N")"
eq "an idle box is typed into" "-l -- approve 1 Enter" "$SENT"

# The dialog can open between the text and its Enter.
tmux() {
	case $1 in
		capture-pane) (( ${#SENT} )) && print -r -- "$BLOCKED" || screen '● ok' "❯$N" ;;
		send-keys) SENT+=("${(j: :)@[4,-1]}") ;;
	esac
}
SENT=(); RC=0
_send_to_pane %1 "approve 1" >/dev/null 2>&1 || RC=$?
eq "a dialog raised mid-send: reported unsubmitted" 2 "$RC"
eq "…and gets no Enter" "-l -- approve 1" "$SENT"

# The manager's watcher waits instead, and keeps the event for later.
_apex_watch_repair() { true }
_apex_pending_sig() { print -r -- pending }
_agent_pane() { print -r -- %1 }
_pane_native_delivery() { false }
_pane_is_agent() { true }
tmux() { case $1 in capture-pane) print -r -- "$BLOCKED" ;; send-keys) SENT+=(x) ;; esac }
SENT=()
_apex_watch_tick mgr > "$TMPROOT/tick"
eq "the watcher defers" "manager has a dialog open; deferring" "$(<"$TMPROOT/tick")"
eq "…without typing" "" "$SENT"
tmux() { case $1 in capture-pane) print -r -- "$STASH" ;; send-keys) SENT+=(x) ;; esac }
_apex_watch_save() { print -r -- "$2" >> "$TMPROOT/saved" }
_apex_watch_tick mgr > "$TMPROOT/tick"
eq "it defers with a draft under the prompt" "manager has a dialog open; deferring" "$(<"$TMPROOT/tick")"
eq "…without typing" "" "$SENT"
eq "…and times the draft afresh" 1 "$(grep -cFx '{"box":"","box_since":0}' "$TMPROOT/saved" || true)"
tmux() { case $1 in capture-pane) print -r -- "$PLANSTASH" ;; send-keys) SENT+=(x) ;; esac }
_apex_watch_tick mgr > "$TMPROOT/tick"
eq "it defers on a hidden plan approval" "manager has a dialog open; deferring" "$(<"$TMPROOT/tick")"
eq "…without typing" "" "$SENT"

print "clearing a multi-line draft"
# Each C-u takes one line's text or one newline, so five lines take nine.
typeset -a DRAFT
typeset -i KILLS
tmux() {
	case $1 in
		capture-pane) screen '● ok' "❯$N${(F)DRAFT}" ;;
		send-keys)
			[[ $4 == C-u ]] || return 0
			(( ++KILLS ))
			(( ${#DRAFT} )) || return 0
			if [[ -n $DRAFT[-1] ]]; then DRAFT[-1]=""; else DRAFT[-1]=(); fi ;;
	esac
}
# Not in $(…): the fake's state has to survive the call.
DRAFT=(one two three four five) KILLS=0
_clear_pane_input %1 > "$TMPROOT/left"
eq "all of it goes" "" "$(<"$TMPROOT/left")"
eq "…one round at a time" 9 "$KILLS"
tmux() { [[ $1 != capture-pane ]] || screen '● ok' "❯${N}stuck" ; [[ ${4:-} != C-u ]] || (( ++KILLS )) }
KILLS=0
_clear_pane_input %1 > "$TMPROOT/left"
eq "a box that will not change is reported" stuck "$(<"$TMPROOT/left")"
eq "…after three tries" 3 "$KILLS"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
