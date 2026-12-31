#!/usr/bin/env zsh
# Reading Claude Code's input box and dialogs off a pane (issue #105): Claude
# Code puts a no-break space after the caret, paints its placeholder dim, and
# draws dialogs with no frame.
#
# tests/fixtures/claude-2.1.358-* are the bottom of real captures; *.ansi ones
# were taken with `capture-pane -e`.
#
# Run: tests/apex-input-box.test.sh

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
		"$(screen '● ok' "❯${N}fix this:"$'\n  API Error: 500')"
	both "an error above the box is one" interrupted "" "$(screen '  ⎿  API Error: 500' "❯$N")"

	print "[$loc] real captures"
	cap=$(<"$FIX/claude-2.1.358-idle.ansi")
	[[ $cap == *❯$N* ]] && ok "the idle capture has its no-break space" || bad "no-break space" "missing"
	both "idle, dim placeholder" idle "" "$cap"
	eq "…nor is the placeholder a draft" "" "$(_box_text_of "$cap")"
	cap=$(<"$FIX/claude-2.1.358-multiline.ansi")
	both "multi-line draft" idle "first line of draft" "$cap"
	eq "…all of it" "first line of draft second line" "$(_box_text_of "$cap")"
	for f in permission permission-narrow question; do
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
