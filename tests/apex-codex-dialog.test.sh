#!/usr/bin/env zsh
# Tests that nothing is typed into a codex pane unless its input box is there to
# take it (issue #126): _pane_refuses and _codex_dialog in scripts/tmux-apex.sh.
#
# The scripts are the real ones. tmux and codex are stubs on PATH: the pane's
# screen and cursor come from files, and what was typed goes to a log.
# tests/fixtures/codex-0.180.0-*.ansi are real captures, see
# apex-codex-manager.test.sh. The *dialog* ones are codex asking for an approval:
# shaded-dialog and dialog for a command, shaded-patch-dialog for a file edit,
# narrow-dialog in a pane of 38 columns. shaded-trust and shaded-model are other
# things with the keyboard, and shaded-list is a reply that lists a dialog's words.
#
# Run: tests/apex-codex-dialog.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
FIX="$ROOT/tests/fixtures"
T=$(mktemp -d "${TMPDIR:-/tmp}/apex-codex-dialog-test.XXXXXX")
trap 'rm -rf "${T:?}"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

export LOG="$T/log" XDG_CACHE_HOME="$T/cache" CODEX_HOME="$T/codex"
mkdir -p "$T/bin" "$LOG"
# $LOG/then-screen replaces the screen once text has been typed, $LOG/clear-screen
# once the box is being cleared.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	capture-pane)
		cat "$LOG/screen"
		[[ "$*" == *'; display-message'*cursor_y* ]] && cat "$LOG/cursor" ;;
	list-panes)   [[ "$*" == *session_name* ]] && print 'w:%7' || print -l '%1' '%7' ;;
	display-message)
		case "$*" in
			*pane_current_command*) cat "$LOG/command" ;;
			*pane_current_path*)    print /src/repo ;;
			*'#S'*) print mgr ;;
		esac ;;
	show-option)  [[ "$*" == *@apex_role* ]] && print manager ;;
	send-keys)
		shift; print -r -- "$*" >> "$LOG/keys"
		[[ "$*" == *' -l '* && -e $LOG/then-screen ]] && {
			mv "$LOG/then-screen" "$LOG/screen"; mv "$LOG/then-cursor" "$LOG/cursor" }
		[[ "$*" == *' C-u' && -e $LOG/clear-screen ]] && {
			mv "$LOG/clear-screen" "$LOG/screen"; mv "$LOG/clear-cursor" "$LOG/cursor" } ;;
esac
exit 0
STUB
# Exits with $LOG/exit: 2 is what a codex without `queue` does.
cat > "$T/bin/codex" <<'STUB'
#!/usr/bin/env zsh
print -rl -- "$@" >> "$LOG/codex"
exit $(<"$LOG/exit")
STUB
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

source "$ROOT/scripts/tmux-apex.sh" >/dev/null 2>&1
MGR=mgr
_agent_pane() { [[ $1 == *:* ]] && print -r -- "${1#*:}" || print %1 }
_resolve_manager() { print -r -- $MGR }
_member_reachable() { return 0 }
_apex_member_current() { print -r -- "$2" }
_codex_thread_for() { print thread-9 }

# screen <fixture> [<prefix>] — its screen, and the cursor line it ends with.
screen() {
	sed '$d' "$FIX/codex-0.180.0-$1.ansi" > "$LOG/${2:-}screen"
	tail -n1 "$FIX/codex-0.180.0-$1.ansi" > "$LOG/${2:-}cursor"
}
reset() {
	rm -rf "${LOG:?}" "$(apex_dir $MGR)"; mkdir -p "$LOG"; apex_init_dirs $MGR
	touch "$LOG"/{keys,codex}
	print codex > "$LOG/command"
	print 0 > "$LOG/exit"
	screen shaded-idle
	apex_write_atomic "$(apex_file $MGR)" '{"session":"mgr","agent":"codex","agent_session":"thread-1"}'
	apex_write_atomic "$(apex_member_file $MGR w:%7)" \
		'{"agent":"codex","worktree":"/nowhere","status":"idle","seq":3,"pinged_seq":2,"pair_message":""}'
}
typed() { cat "$LOG/keys" }
dialog_of() { local REPLY; _codex_dialog "$(sed '$d' "$FIX/codex-0.180.0-$1.ansi")" && print -r -- "yes: $REPLY" || print no }
send_rc() { local rc=0; _send_to_pane %7 hello ${1:-} 2>/dev/null || rc=$?; print $rc }

DIALOGS=(shaded-dialog dialog shaded-patch-dialog narrow-dialog)

for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	export LC_ALL=$loc
	print "[$loc] what is a dialog"
	for f in $DIALOGS; do contains "$f is one" "yes: Would you like to" "$(dialog_of $f)"; done
	contains "…and says what is asked" '$ touch made.txt' "$(dialog_of dialog)"
	for f in shaded-list shaded-idle shaded-working shaded-slash shaded-trust shaded-model; do
		[[ -e $FIX/codex-0.180.0-$f.ansi ]] || continue
		eq "$f is not" no "$(dialog_of $f)"
	done

	print "[$loc] nothing is typed into one"
	for f in $DIALOGS shaded-trust shaded-model; do
		reset; screen $f
		eq "$f: refused" 3 "$(send_rc)"
		eq "$f: no keys" "" "$(typed)"
	done
	reset; print 'no box at all' > "$LOG/screen"
	eq "an unknown screen is refused" 3 "$(send_rc)"
	eq "…with no keys" "" "$(typed)"
	reset; screen shaded-draft
	eq "so is a draft" 3 "$(send_rc)"
	eq "…which is left as it is" "" "$(typed)"
	# An npm-installed codex shows as node; the record says what it is.
	reset; screen dialog; print node > "$LOG/command"
	eq "a codex member running as node" 3 "$(send_rc codex)"
	eq "…gets no keys either" "" "$(typed)"
done
export LC_ALL=C.UTF-8

print "send"
# Without this suite's err_return, which the script does not run under.
send_to() { ( unsetopt err_return; _cmd_send w:%7 "carry on" ) 2>&1 }
for code in 2 1; do
	reset; screen shaded-dialog; print $code > "$LOG/exit"
	out=$(send_to) && rc=0 || rc=$?
	eq "codex queue exits $code, dialog open: fails" 1 $rc
	contains "…and says why" "nothing was typed into pane %7 of 'w:%7': codex is asking for an approval" "$out"
	eq "…and types nothing" "" "$(typed)"
done
reset; out=$(send_to)
contains "with a working queue it is queued" "native: codex" "$out"
eq "…and nothing typed" "" "$(typed)"
reset; print 2 > "$LOG/exit"; out=$(send_to)
contains "a codex without queue is typed into" "carry on" "$(typed)"
contains "…and entered" "Enter" "$(typed)"
reset; print 2 > "$LOG/exit"; screen dialog then-
out=$(send_to) && rc=0 || rc=$?
eq "a dialog that opens after typing: fails" 1 $rc
eq "…and gets no Enter" 0 "$(grep -c Enter "$LOG/keys" || true)"

print "a dialog that opens while a retype clears the box"
# The text stays in the box, as after a lost Enter.
reset; screen shaded-draft1 then-; screen dialog clear-
rc=0; APEX_SEND_SETTLE_TICKS=3 APEX_SEND_IDLE_TICKS=2 _send_to_pane %7 "a draft of one line" codex 2>/dev/null || rc=$?
eq "is not submitted" 2 $rc
eq "…and gets no text" 1 "$(grep -c -- ' -l ' "$LOG/keys")"

print "a codex that runs as node, without a member's record"
send_other() { ( unsetopt err_return; _cmd_send $1 "please look" ) 2>&1 }
for f in $DIALOGS shaded-trust shaded-model; do
	reset; screen $f; print node > "$LOG/command"
	eq "untracked, $f: refused" 3 "$(send_rc)"
	eq "…with no keys" "" "$(typed)"
done
# The manager is its own apex, and a session of no record has none.
reset; screen dialog; print node > "$LOG/command"
out=$( _resolve_manager() { print -r -- mgr }; send_other mgr ) && rc=0 || rc=$?
eq "to the manager: fails" 1 $rc
contains "…saying why" "codex is asking for an approval" "$out"
eq "…and types nothing" "" "$(typed)"
reset; screen shaded-draft; print node > "$LOG/command"
out=$( _resolve_manager() { print -r -- mgr }; send_other mgr ) && rc=0 || rc=$?
eq "a draft in the manager's box stays" "" "$(typed)"
reset; screen dialog; print node > "$LOG/command"
out=$( _resolve_manager() { return 1 }; send_other other ) && rc=0 || rc=$?
eq "to an untracked session: fails" 1 $rc
eq "…and types nothing" "" "$(typed)"

print "other agents are typed into as before"
# Every Claude Code screen: refused exactly where its dialog check refuses.
for f in $FIX/claude-*.(ansi|txt); do
	reset; cp $f "$LOG/screen"; print "0 0" > "$LOG/cursor"; print node > "$LOG/command"
	_pane_dialog_open %7 && want=refused || want=typed
	_pane_refuses %7 && got=refused || got=typed
	eq "${f:t}, agent unknown" $want $got
done
print -l -- '› a quoted line' '' '────────────' 'draft' '────────────' ' ~/src (main)' > "$T/pi"
for cmd agent in node pi node opencode pi '' opencode ''; do
	reset; cp "$T/pi" "$LOG/screen"; print $cmd > "$LOG/command"
	_pane_refuses %7 $agent && got=refused || got=typed
	eq "command $cmd, record '$agent'" typed $got
done
reset; cp "$T/pi" "$LOG/screen"; print node > "$LOG/command"
_pane_refuses %7 && got=refused || got=typed
eq "an unknown node pane with a › line in its output" typed $got

print "what apex left in the box"
leftover() {
	screen shaded-draft1 $1
	sed 's/a draft of one line/[apex from:mgr] left over/' "$LOG/${1:-}screen" > "$LOG/s"; mv "$LOG/s" "$LOG/${1:-}screen"
}
reset; leftover; screen shaded-idle clear-
eq "is cleared and the message typed" 0 "$(send_rc codex)"
contains "…after clearing" "C-u" "$(typed)"
contains "…" " -l -- hello" "$(typed)"
reset; leftover
eq "one that will not clear is not typed after" 3 "$(send_rc codex)"
eq "…" 0 "$(grep -c -- ' -l ' "$LOG/keys" || true)"
reset; leftover; screen dialog clear-
eq "nor is a dialog that opens while clearing" 3 "$(send_rc codex)"
eq "…" 0 "$(grep -c -- ' -l ' "$LOG/keys" || true)"

print "pair relay"
reset; screen shaded-dialog; print 2 > "$LOG/exit"
rc=0; _pair_relay $MGR w:%7 "2 findings" 2>/dev/null || rc=$?
eq "fails" 1 $rc
contains "…saying why" "codex is asking for an approval" "$_PAIR_RELAY_WHY"
eq "…and types nothing" "" "$(typed)"

print "the watcher"
tick() { _apex_watch_tick $MGR 2>/dev/null }
reset; screen shaded-dialog
out=$(tick)
contains "holds the ping back during an approval" "asking for an approval" "$out"
eq "…so nothing is queued" "" "$(<"$LOG/codex")"
eq "…and nothing typed" "" "$(typed)"
eq "…and the event stays pending" 2 "$(apex_member_get $MGR w:%7 pinged_seq)"
screen shaded-idle; tick >/dev/null
eq "and sends it once that is answered" 3 "$(apex_member_get $MGR w:%7 pinged_seq)"
reset; screen shaded-dialog; apex_write_atomic "$(apex_file $MGR)" '{"session":"mgr","agent":"codex"}'
tick >/dev/null
eq "with no conversation on record it types nothing" "" "$(typed)"

print "status"
# What reads as this member's facts, with its attention flag as given.
_member_alive() { return 0 }
_member_agent_exited() { return 1 }
_sopt() { [[ $2 == @agent_needs_attention ]] && print -r -- "$FLAG"; return 0 }
APEX_SESSION=$MGR
fact() { _member_facts w:%7 | jq -r "$1" }
for FLAG in "" 1; do
	reset; screen shaded-patch-dialog
	eq "a dialog, flag '$FLAG': needs attention" needs-attention "$(fact .agent)"
	eq "…at a permission prompt" permission-prompt "$(fact .attention_reason)"
	contains "…with what it asks" "make the following edits" "$(fact .attention_detail)"
done
FLAG=1
reset; screen shaded-list
eq "a list in its output is not one" unknown "$(fact .attention_reason)"
FLAG=""
eq "…nor attention without the flag" idle "$(fact .agent)"

print "what status says about a box"
FLAG=""
reset; screen shaded-draft
report() { ( unsetopt err_return; _require_manager() { print mgr }; _cmd_status ) 2>/dev/null }
contains "a codex member's is not cleared by send" "leaves the box of w:%7 alone" "$(report)"
reset; leftover
[[ $(report) == *"Unsent text"* && $(report) != *"alone and types nothing"* ]] \
	&& ok "apex's own leftover is" || bad "apex's own leftover is" "$(report)"

print ""
print -- "passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
