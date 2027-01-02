#!/usr/bin/env zsh
# Tests that nothing is typed into a codex pane unless its input box is there to
# take it (issue #126): _pane_refuses and _codex_dialog in scripts/tmux-apex.sh.
#
# The scripts are the real ones. tmux and codex are stubs on PATH: the pane's
# screen and cursor come from files, and what was typed goes to a log.
# tests/fixtures/codex-0.180.0-*.ansi are real captures, see
# apex-codex-manager.test.sh. The *dialog* ones are codex asking for an approval:
# shaded-dialog and dialog for a command, shaded-patch-dialog for a file edit,
# narrow-dialog in a pane of 38 columns. *-mcp-dialog asks to run an MCP tool,
# *-elicit-dialog is an MCP server's question and *-question-dialog codex's own,
# all from a codex talking to a stub model. *-many* is the first of several
# questions and *-all* the last; with -notes the notes field is shown and the
# keyboard is back on the choices, but for shaded-all-notes, where it is in the
# field. *-trust is codex asking whether to trust the folder. shaded-model is
# another thing with the keyboard, and shaded-list is a reply that lists a
# dialog's words. The other questions of codex's start, and "unanswered", are
# captures too: *-untrusted, *-cd-trust, *-resume-cwd, *-hooks and *-update (issue
# #170). *-starting,
# *-resuming and *-forking are the box codex shows before it has a conversation,
# and *-nostatus-* a ready one with `status_line = []`.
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
		[[ "$*" == *'; display-message'*cursor_y* ]] && print -r -- "$(<"$LOG/cursor") 2 %7" ;;
	delete-buffer) print -r -- "$*" >> "$LOG/deleted" ;;
	# tmux's guard on the Enter: -F -t <pane> <condition> <command> <else>. The
	# cursor is $LOG/cursor, or for one look $LOG/moved.
	if-shell)
		# The clear keys go the same way: on to `send-keys` below.
		if [[ $6 != 'send-keys -t '*' Enter ;'* ]]; then
			"$ZSH_ARGZERO" ${=6%% \;*}; print typed; exit
		fi
		now=$LOG/cursor
		[[ ! -e $LOG/moved ]] || now=$LOG/moved
		read -r flag row < "$now"
		rm -f -- "$LOG/moved"
		if [[ $flag == 1 && $5 == *"cursor_x},2}"* && $5 == *"cursor_y},$row}"* ]]; then
			print -r -- "-t $4 Enter" >> "$LOG/keys"; print typed
		else
			print held1
		fi ;;
	list-panes)   [[ "$*" == *session_name* ]] && print 'w:%7' || print -l '%1' '%7' ;;
	display-message)
		case "$*" in
			*pane_current_command*) cat "$LOG/command" ;;
			*pane_current_path*)    print /src/repo ;;
			*'#S'*) print mgr ;;
		esac ;;
	show-option)  [[ "$*" == *@apex_role* ]] && print manager ;;
	send-keys|load-buffer)
		[[ $1 != load-buffer || ! -e $LOG/paste-fails ]] || exit 1
		verb=$1; shift
		# A paste is one call: load the buffer, then `if-shell -F -t <pane>
		# <no mode> <paste> <else>`. It is logged with the bracket flag, the pane and
		# what was pasted.
		if [[ $verb == send-keys ]]; then
			print -r -- "$*" >> "$LOG/keys"
		else
			flag=unbracketed; [[ ${@[-2]} != 'paste-buffer -p '* ]] || flag=-p
			print -r -- "paste $flag -t ${@[-4]} -- $(cat)" >> "$LOG/keys"
			print typed
		fi
		[[ ( $verb == load-buffer || "$*" == *' -l '* ) && -e $LOG/then-screen ]] && {
			mv "$LOG/then-screen" "$LOG/screen"; mv "$LOG/then-cursor" "$LOG/cursor" }
		[[ "$*" == *' C-u' && -e $LOG/clear-screen ]] && {
			mv "$LOG/clear-screen" "$LOG/screen"; mv "$LOG/clear-cursor" "$LOG/cursor" } ;;
esac
exit 0
STUB
# Exits with $LOG/exit: 2 is what a codex without `queue` does. With $LOG/hang it
# does not answer.
cat > "$T/bin/codex" <<'STUB'
#!/usr/bin/env zsh
print -rl -- "$@" >> "$LOG/codex"
[[ ! -e $LOG/hang ]] || exec sleep 20
[[ ! -e $LOG/dawdle ]] || sleep 2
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
		'{"agent":"codex","worktree":"/nowhere","status":"idle","seq":3,"pinged_seq":2,"pair_message":"","agent_session_id":"thread-9"}'
}
typed() { cat "$LOG/keys" }
# plain <fixture> — its screen without the colours, for a test to edit.
plain() { setopt localoptions extendedglob; print -r -- "${"$(sed '$d' "$FIX/codex-0.180.0-$1.ansi")"//$'\e'\[[0-9;]#m/}" }
dialog_of() { local REPLY; _codex_dialog "$(sed '$d' "$FIX/codex-0.180.0-$1.ansi")" && print -r -- "yes: $REPLY" || print no }
send_rc() { local rc=0; _send_to_pane %7 hello ${1:-} 2>/dev/null || rc=$?; print $rc }

APPROVALS=(shaded-dialog dialog shaded-patch-dialog narrow-dialog)
MANY=({shaded,narrow}-{many,many-notes,all-notes}-dialog)
FORMS=({shaded,narrow}-{mcp,elicit,question,notes}-dialog $MANY)
TRUST=({shaded,narrow}-trust)
QUESTIONS=({shaded,narrow}-{untrusted,cd-trust,resume-cwd,hooks,update,unanswered,remapped-question})
EARLY=({shaded,narrow}-{starting,resuming,forking})
DIALOGS=($APPROVALS $FORMS $TRUST $QUESTIONS)

for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	export LC_ALL=$loc
	print "[$loc] what is a dialog"
	for f in $APPROVALS; do contains "$f is one" "yes: Would you like to" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-mcp-dialog; do
		eq "$f is one" 'yes: Allow the demo MCP server to run tool "write_note"? text: hello' "$(dialog_of $f)"
	done
	for f in {shaded,narrow}-elicit-dialog; do
		eq "$f is one" "yes: Server: demo Which name should the note have? name" "$(dialog_of $f)"
	done
	for f in {shaded,narrow}-{question,notes}-dialog; do eq "$f is one" "yes: Which one?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-{many,many-notes}-dialog; do eq "$f is one" "yes: Which one?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-all-notes-dialog; do eq "$f is one" "yes: Which last?" "$(dialog_of $f)"; done
	for f in $TRUST {shaded,narrow}-cd-trust; do eq "$f is one" "yes: Trust this folder?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-untrusted; do eq "$f is one" "yes: Open this untrusted folder?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-resume-cwd; do eq "$f is one" "yes: Which directory to resume in?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-hooks; do eq "$f is one" "yes: Hooks need review" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-update; do eq "$f is one" "yes: Update available" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-unanswered; do eq "$f is one" "yes: Submit with unanswered questions?" "$(dialog_of $f)"; done
	for f in {shaded,narrow}-remapped-question; do eq "$f is one" "yes: Which one 1?" "$(dialog_of $f)"; done
	for f in $EARLY {shaded,narrow}-nostatus-{idle,draft}; do eq "$f is not" no "$(dialog_of $f)"; done
	contains "…and says what is asked" '$ touch made.txt' "$(dialog_of dialog)"
	for f in shaded-list shaded-idle shaded-working shaded-slash shaded-model; do
		[[ -e $FIX/codex-0.180.0-$f.ansi ]] || continue
		eq "$f is not" no "$(dialog_of $f)"
	done

	# Footers that codex draws elsewhere, made from the captures.
	mac=$(plain shaded-trust)
	contains "…and the capture has the key" '^c quit' "$mac"
	REPLY=""; _codex_dialog "${mac/'^c quit'/⌃c quit}" && got=yes || got=no
	eq "the trust question as on macOS is one" yes $got
	for f in shaded-notes shaded-many-notes; do
		remapped=$(plain $f-dialog | sed 's/enter to submit answer.*/& | f6 to interrupt/')
		contains "…and the footer was changed" "| f6 to interrupt" "$remapped"
		REPLY=""; _codex_dialog "$remapped" && got=yes || got=no
		eq "$f with another interrupt key is one" yes $got
	done

	# Without its title that footer is not known.
	untitled=$(plain shaded-update)
	contains "…and the capture has the title" "Update available" "$untitled"
	REPLY=""; _codex_dialog "${untitled/Update available/Something else}" && got=yes || got=no
	eq "the update question's footer under another title is not one" no $got

	# The words of a footer in a draft, or in the reply above it, with codex's
	# status line below them as always.
	print "[$loc] a footer's words are not a dialog"
	for words in "esc to clear notes | enter to submit answer" "esc to clear notes | enter to submit all" \
		"Update available, enter continue · esc skip"; do
		draft=$(sed '$d' "$FIX/codex-0.180.0-shaded-draft1.ansi")
		for screen_text in "${draft/a draft of one line/$words}" \
			"${draft/a draft of one line/why does it say $words ?}" \
			"$(print -l -- "• It says $words" '' '› a draft' '' '  stub default · /src/repo')"; do
			REPLY=""
			_codex_dialog "$screen_text" && got=yes || got=no
			eq "${words##* }: not one" no $got
		done
	done
	contains "…and the draft was put in" "a draft of one line" "$draft"

	print "[$loc] nothing is typed before there is a conversation"
	for f in $EARLY; do
		reset; screen $f
		eq "$f: refused" 3 "$(send_rc)"
		eq "$f: no keys" "" "$(typed)"
		# An npm-installed codex, not on record.
		reset; screen $f; print node > "$LOG/command"
		eq "$f, as node: refused" 3 "$(send_rc)"
	done
	reset; screen shaded-resuming
	contains "…saying why" "codex is still starting there" "$(_send_to_pane %7 hello 2>&1)"
	for f in {shaded,narrow}-nostatus-idle; do
		reset; screen $f
		eq "$f is ready" 0 "$(send_rc)"
	done
	for f in {shaded,narrow}-nostatus-draft; do
		reset; screen $f
		eq "$f: refused for its draft" 3 "$(send_rc)"
		contains "…" "unsent input" "$(_send_to_pane %7 hello 2>&1)"
	done

	# The hint names whatever key is set for it.
	for f in {shaded,narrow}-{starting,resuming,forking}; do
		for key in f1 'ctrl + x'; do
			reset; screen $f
			sed "s/?\(\(.\[[0-9;]*m\)* for shortcuts\)/$key\1/" "$LOG/screen" > "$LOG/s"; mv "$LOG/s" "$LOG/screen"
			contains "…$f, and the hint was changed" "$key" "$(grep 'for shortcuts' "$LOG/screen")"
			eq "$f with '$key for shortcuts': refused" 3 "$(send_rc)"
			eq "…with no keys" "" "$(typed)"
		done
	done
	reset; screen shaded-idle
	sed 's/?\(\(.\[[0-9;]*m\)* for shortcuts\)/f1\1/' "$LOG/screen" > "$LOG/s"; mv "$LOG/s" "$LOG/screen"
	eq "a ready box with a remapped hint is typed into" 0 "$(send_rc)"

	print "[$loc] nothing is typed into one"
	for f in $DIALOGS shaded-model; do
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

print "what is typed into codex is pasted"
reset; print 2 > "$LOG/exit"; send_rc >/dev/null
contains "as a bracketed paste, which its questions ignore" "paste -p -t %7 -- hello" "$(typed)"
for loc in C C.UTF-8; do
	reset
	long=${(l:1999::é:)}Z
	( export LC_ALL=$loc; APEX_UTF8_LOCALE=C.UTF-8; _pane_type %7 "$long" codex )
	eq "[$loc] a long text goes in pieces codex shows as they are" 3 "$(grep -c '^paste -p' "$LOG/keys")"
	eq "[$loc] …which add up to it" "$long" "$(sed 's/^paste -p -t %7 -- //' "$LOG/keys" | tr -d '\n')"
done
reset; _pane_type %7 $'a\e[201~n\tb' codex
eq "nothing in it can end the paste early" "paste -p -t %7 -- a [201~n b" "$(typed)"
reset; print claude > "$LOG/command"; cp "$FIX/claude-2.1.358-idle.ansi" "$LOG/screen"; print "0 0" > "$LOG/cursor"
APEX_SEND_SETTLE_TICKS=1 _send_to_pane %7 hello claude >/dev/null 2>&1 || true
contains "another agent is typed into as before" "paste unbracketed -t %7 -- hello" "$(typed)"

reset; touch "$LOG/paste-fails"
rc=0; _pane_type %7 "secret" codex || rc=$?
eq "a paste that fails says so" 1 $rc
contains "…and leaves no buffer behind" "delete-buffer -b apex-" "$(<"$LOG/deleted")"

print "the Enter is sent only with the cursor where the box was"
# In the box of shaded-idle, that is row 20.
fast() { APEX_SEND_SETTLE_TICKS=1 send_rc codex }
reset; fast >/dev/null
eq "it is" 1 "$(grep -c Enter "$LOG/keys")"
for moved in "0 20" "1 35"; do
	reset; print $moved > "$LOG/moved"; fast >/dev/null
	eq "cursor '$moved' for an instant: still sent, once" 1 "$(grep -c Enter "$LOG/keys")"
	# The screen still passes as the box, but tmux finds the cursor elsewhere.
	reset
	rc=$( tmux() { [[ $1 != if-shell ]] || print $moved > "$LOG/moved"; command tmux "$@" }; fast )
	eq "cursor '$moved' for good: not reported as sent" 2 $rc
	eq "…and no Enter" 0 "$(grep -c Enter "$LOG/keys" || true)"
done
# The look itself can fall on such an instant: it finds the cursor hidden, once
# or from the text on.
for looks in 1 9; do
	reset
	rc=$(
		# Counted in a file, as a look runs in a subshell.
		tmux() {
			if [[ $1 == capture-pane && " $* " == *cursor_y* && -s $LOG/keys ]] \
				&& (( $(cat "$LOG/hidden" 2>/dev/null | wc -l) < looks )); then
				print >> "$LOG/hidden"
				cp "$LOG/cursor" "$LOG/was"; print "0 20" > "$LOG/cursor"
				command tmux "$@"; mv "$LOG/was" "$LOG/cursor"
				return 0
			fi
			command tmux "$@"
		}
		fast )
	(( looks == 1 )) && want="0 1" || want="2 0"
	eq "a cursor hidden at $looks look(s) before the Enter" "$want" "$rc $(grep -c Enter "$LOG/keys" || true)"
done
reset
rc=$( tmux() { [[ $1 != if-shell ]] || { screen shaded-trust; }; command tmux "$@" }; fast )
eq "the trust question in that instant gets no Enter" "2 0" "$rc $(grep -c Enter "$LOG/keys" || true)"

# Enter there installs an update with npm (issue #170).
for f in {shaded,narrow}-update; do
	reset; screen $f; print 2 > "$LOG/exit"
	out=$(send_to) && rc=0 || rc=$?
	eq "$f: send fails" 1 $rc
	contains "…and names it" "codex is asking there whether to update itself" "$out"
	eq "…and does not answer it" "" "$(typed)"
done

print "a message that ends in @word or \$word"
# codex lists files or skills for the word at the cursor, and Enter would take one
# of those instead of submitting (issue #170).
pasted() { grep '^paste ' "$LOG/keys" | sed 's/^paste .* -- //; s/$/|/' }
for text in 'look at @src' 'use $skill' 'mail (@team' 'is it $word?' '@src'; do
	reset; rc=0; _send_to_pane %7 "$text" codex 2>/dev/null || rc=$?
	eq "$text: gets a space to close the list" "0 $text |" "$rc $(pasted)"
done
for text in 'hello' 'look at @src now' 'use $skill ' '5$ and more'; do
	reset; _send_to_pane %7 "$text" codex 2>/dev/null || true
	eq "$text: is typed as it is" "$text|" "$(pasted)"
done
# An Enter that the list took: the text is found in the box again, and the retype
# closes the list as well.
reset; screen shaded-draft1 then-
sed 's/a draft of one line/look at @src/' "$LOG/then-screen" > "$LOG/s"; mv "$LOG/s" "$LOG/then-screen"
screen shaded-idle clear-
rc=0; APEX_SEND_SETTLE_TICKS=3 APEX_SEND_IDLE_TICKS=2 _send_to_pane %7 'look at @src' codex 2>/dev/null || rc=$?
eq "one that stays in the box is not taken for sent" "0 2" "$rc $(pasted | grep -c '^look at @src |$')"
reset; cp "$FIX/claude-2.1.358-idle.ansi" "$LOG/screen"
print "0 0" > "$LOG/cursor"; print claude > "$LOG/command"
_pane_type %7 'look at @src' claude || true
eq "another agent's is not changed" "look at @src|" "$(pasted)"

print "codex queue does not answer: it may have the message, so it is not typed too"
_APEX_CODEX_QUEUE_SECS=1
events() { cat "$(apex_dir $MGR)/events.jsonl" }
reset; touch "$LOG/hang"
out=$(send_to) && rc=0 || rc=$?
eq "send fails" 1 $rc
contains "…saying why" "codex may have the message, so it was not typed" "$out"
eq "…and types nothing" "" "$(typed)"
contains "…and logs it" '"event":"send-unanswered"' "$(events)"

# pair <role of w:%7> <role of w:%1> <whose turn>
pair() {
	local m role pr=w:%1
	for m role in w:%7 $1 w:%1 $2; do
		[[ -f $(apex_member_file $MGR $m) ]] || apex_write_atomic "$(apex_member_file $MGR $m)" \
			'{"agent":"codex","worktree":"/nowhere","status":"idle","seq":3,"agent_session_id":"thread-8"}'
		apex_member_merge $MGR $m "$(jq -nc --arg p "$pr" --arg r $role --arg t $3 \
			'{pair:$p, pair_role:$r, pair_turn:$t, pair_state:"active", pair_round:1, pair_max_rounds:3,
			  pair_pr:"5", pinged_seq:2, verdict_round:1, verdict_findings:2}')"
		pr=w:%7
	done
}
for sender target turn in w:%1 w:%7 reviewer w:%7 w:%1 worker; do
	reset; touch "$LOG/hang"; pair worker reviewer $turn
	[[ $turn == reviewer ]] && next=worker round=2 || next=reviewer round=1
	rc=0; ( unsetopt err_return; _pair_advance $MGR $sender ) >/dev/null 2>&1 || rc=$?
	eq "from the $turn: the ping is left for the manager" 1 $rc
	eq "…nothing is typed" "" "$(typed)"
	eq "…the loop stays armed" active "$(apex_member_get $MGR $sender pair_state)"
	eq "…with the turn passed on" "$next $round" \
		"$(apex_member_get $MGR $target pair_turn) $(apex_member_get $MGR $target pair_round)"
	contains "…the manager is told" "PAIRED REVIEW UNCONFIRMED" "$(apex_member_get $MGR $sender pair_message)"
	eq "…by a ping that counts as new" -1 "$(apex_member_get $MGR $sender pinged_seq)"
	contains "…and it is logged" '"event":"pair-relay-unanswered"' "$(events)"
done

# The relay runs a while after the turn ended, so the plain idle event has most
# likely been delivered by then.
pending() { ( unsetopt err_return; _require_manager() { print mgr }; _cmd_pending --mark-delivered ) 2>/dev/null }
for sender turn in w:%1 reviewer w:%7 worker; do
	reset; touch "$LOG/hang"; pair worker reviewer $turn
	apex_member_merge $MGR $sender '{"pinged_seq":3}'
	( unsetopt err_return; _pair_advance $MGR $sender ) >/dev/null 2>&1 || true
	contains "from the $turn, idle event delivered: pending says it" "PAIRED REVIEW UNCONFIRMED" "$(pending)"
	eq "…once" 0 "$(pending | grep -c UNCONFIRMED || true)"
done
reset; pair worker reviewer worker
apex_member_merge $MGR w:%7 '{"pinged_seq":3,"pair_worker_head":"abc"}'
( unsetopt err_return; _pair_pushed_head() { print abc }; _pair_advance $MGR w:%7 ) >/dev/null 2>&1 || true
contains "so is a worker that pushed nothing" "PAIRED REVIEW WAITING" "$(pending)"
eq "…once" 0 "$(pending | grep -c WAITING || true)"

print "recover's nudge"
nudge() {
	( unsetopt err_return
	  APEX_RECOVER_NUDGE_WAIT=${1:-5} APEX_RECOVER_NUDGE_CONFIRM=0 _apex_continue_resumed $MGR w:%7 %7 ) 2>&1
}
# codex is running, but has not drawn its input box yet.
reset; print 2 > "$LOG/exit"; print 'starting' > "$LOG/screen"
{ sleep 2; screen shaded-idle } &
out=$(nudge)
wait
contains "is typed once the box is there" "[apex from:recover]" "$(typed)"
contains "…and says so" "Nudged it" "$out"
eq "…without printing each try" 0 "$(print -r -- "$out" | grep -c 'not typing' || true)"
reset; print 2 > "$LOG/exit"; screen dialog
start=$SECONDS
out=$(nudge 30)
eq "one at a dialog is not waited for" 1 $(( SECONDS - start < 15 ))
contains "…and says why" "nothing was typed: codex is asking for an approval" "$out"
eq "…not that it waits at an empty prompt" 0 "$(print -r -- "$out" | grep -c 'empty prompt' || true)"
eq "…and types nothing" "" "$(typed)"
# The question whether to trust the folder. Without `queue` it is not typed into.
for f in $TRUST; do
	reset; print 2 > "$LOG/exit"; screen $f
	start=$SECONDS
	out=$(nudge 30)
	eq "$f is not waited for" 1 $(( SECONDS - start < 15 ))
	contains "…and says what is waiting" "nothing was typed: codex is asking there whether to trust the folder" "$out"
	eq "…and is not answered" "" "$(typed)"
done
# The box codex shows first: nothing is typed, and a question is waited for there.
for f in {shaded,narrow}-resuming; do
	reset; print 2 > "$LOG/exit"; screen $f
	out=$(nudge 1)
	contains "$f is not typed into" "codex is still starting there" "$out"
	eq "…" "" "$(typed)"
done
reset; print 2 > "$LOG/exit"; screen shaded-update
contains "the one about an update is named" "nothing was typed: codex is asking there whether to update itself" "$(nudge 30)"
for f in $QUESTIONS; do
	reset; print 2 > "$LOG/exit"; screen $f
	start=$SECONDS
	out=$(nudge 30)
	eq "$f is not waited for" 1 $(( SECONDS - start < 15 ))
	contains "…and says why" "nothing was typed: codex is asking" "$out"
	eq "…and is not answered" "" "$(typed)"
done
reset; print 2 > "$LOG/exit"; screen shaded-resuming
{ sleep 2; screen shaded-hooks } &
start=$SECONDS
out=$(nudge 30)
wait
eq "one that comes up over that box ends the wait" 1 $(( SECONDS - start < 15 ))
contains "…and is not called starting" "codex is asking for an approval or an answer" "$out"
eq "…and is not answered" "" "$(typed)"
# The screen is read anew for the reason, as the question may be newer than it.
reset; print 2 > "$LOG/exit"; screen shaded-trust
out=$( _deliver() { APEX_SEND_BLOCKED="codex is still starting there"; return 6 }; nudge 1 )
contains "a question newer than the last try is named" "whether to trust the folder" "$out"
# It can replace the box after the text is typed.
reset; print 2 > "$LOG/exit"; screen narrow-trust then-
out=$(nudge 30)
contains "one that comes up over the typed nudge is named" "whether to trust the folder, so what was typed was not submitted" "$out"
eq "…and gets no Enter" 0 "$(grep -c Enter "$LOG/keys" || true)"
# codex takes what is queued there, and starts no turn until a person answers.
trust_nudge() {
	( unsetopt err_return
	  APEX_RECOVER_NUDGE_CONFIRM=30 _apex_continue_resumed $MGR w:%7 %7 ) 2>&1
}
reset; screen shaded-trust; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
start=$SECONDS
out=$(trust_nudge)
eq "with the nudge queued, no turn is waited for there" 1 $(( SECONDS - start < 15 ))
contains "…and says what is waiting" "codex is asking in pane %7 whether to trust the folder" "$out"
contains "…and that the nudge is queued" "do not send it again" "$out"
eq "…and is not answered" "" "$(typed)"
contains "…and records it as queued, not started" '"delivered":true,"confirmed":false' "$(events)"
for f q in hooks "Hooks need review" untrusted "Open this untrusted folder?" \
	resume-cwd "Which directory to resume in?"; do
	reset; screen shaded-$f; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
	start=$SECONDS
	out=$(trust_nudge)
	eq "queued at $f, no turn is waited for" 1 $(( SECONDS - start < 15 ))
	contains "…and says what is waiting" "codex is asking in pane %7 \"$q\"" "$out"
	contains "…and that the nudge is queued" "once that is answered: do not send it again" "$out"
	eq "…and is not answered" "" "$(typed)"
done
reset; screen shaded-update; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
out=$(trust_nudge)
contains "so at the one about an update" "codex is asking in pane %7 whether to update itself" "$out"
contains "…" "once that is answered: do not send it again" "$out"
eq "…which is not answered" "" "$(typed)"
# It is drawn a moment after codex starts.
reset; print 'starting' > "$LOG/screen"; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
{ sleep 2; screen shaded-trust } &
start=$SECONDS
out=$(trust_nudge)
wait
eq "one drawn after the nudge is not waited for either" 1 $(( SECONDS - start < 15 ))
contains "…" "whether to trust the folder" "$out"
reset; touch "$LOG/hang"; screen shaded-trust; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
out=$(trust_nudge)
contains "one codex did not answer for does not claim it is queued" "may or may not have the nudge" "$out"
contains "…nor record it as delivered" '"delivered":false' "$(events)"
reset; print 2 > "$LOG/exit"; print 'starting' > "$LOG/screen"
{ sleep 2; screen shaded-idle } &
out=$(nudge 1m)
wait
contains "a wait that is not a number does not end recover" "[apex from:recover]" "$(typed)"
# The wait is in seconds, however long a try takes.
reset; print 2 > "$LOG/exit"; touch "$LOG/dawdle"; print 'starting' > "$LOG/screen"
_APEX_CODEX_QUEUE_SECS=8
out=$(nudge 3)
eq "a slow codex queue does not stretch the wait" 1 $(( $(grep -c '^queue$' "$LOG/codex") <= 2 ))
contains "…which ends saying why" "input box is not recognised" "$out"
_APEX_CODEX_QUEUE_SECS=1
# As recover registers it: no turn yet.
reset; touch "$LOG/hang"; apex_member_merge $MGR w:%7 '{"status":"starting","seq":0}'
out=$(nudge)
contains "one codex did not answer for says so" "codex may have the nudge, so it was not typed" "$out"
eq "…and types nothing" "" "$(typed)"
contains "…and does not record it as delivered" '"delivered":false' "$(events)"

print "a dialog that opens while a retype clears the box"
# The text stays in the box, as after a lost Enter.
reset; screen shaded-draft1 then-; screen dialog clear-
rc=0; APEX_SEND_SETTLE_TICKS=3 APEX_SEND_IDLE_TICKS=2 _send_to_pane %7 "a draft of one line" codex 2>/dev/null || rc=$?
eq "is not submitted" 2 $rc
eq "…and gets no text" 1 "$(grep -c '^paste ' "$LOG/keys")"

print "a codex that runs as node, without a member's record"
send_other() { ( unsetopt err_return; _cmd_send $1 "please look" ) 2>&1 }
for f in $DIALOGS shaded-model; do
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
contains "…" " -- hello" "$(typed)"
reset; leftover
eq "one that will not clear is not typed after" 3 "$(send_rc codex)"
eq "…" 0 "$(grep -c '^paste ' "$LOG/keys" || true)"
reset; leftover
err=$(_send_to_pane %7 hello codex 2>&1) || true
contains "…and says so" "did not clear; not typing into it" "$err"
eq "…not that it is appended to" 0 "$(print -r -- "$err" | grep -c 'appended' || true)"
reset; leftover; print 2 > "$LOG/exit"
_pair_relay $MGR w:%7 "2 findings" >/dev/null 2>&1 || true
ev=$(grep pair-relay-refused "$(apex_dir $MGR)/events.jsonl")
eq "…nor does the event claim it, or that anything was cleared" "null null" \
	"$(print -r -- "$ev" | jq -r '"\(.spliced_onto) \(.cleared_input)"')"
reset; leftover; screen dialog clear-
eq "nor is a dialog that opens while clearing" 3 "$(send_rc codex)"
eq "…" 0 "$(grep -c '^paste ' "$LOG/keys" || true)"


# in_box <text> [<prefix>] — a box that holds that.
in_box() {
	screen shaded-draft1 ${2:-}
	ALT="$1" perl -pe 's/a draft of one line/$ENV{ALT}/' "$LOG/${2:-}screen" > "$LOG/s"; mv "$LOG/s" "$LOG/${2:-}screen"
}
# The watcher's own nudge (issue #170).
reset; in_box "$_APEX_NUDGE"; screen shaded-idle clear-
eq "the watcher's nudge is cleared as well" 0 "$(send_rc codex)"
contains "…" " -- hello" "$(typed)"
half=${_APEX_NUDGE%% — *}
for left in "${_APEX_NUDGE} and hold the merge" "please: ${_APEX_NUDGE}" "$half" "[apex] my own note"; do
	reset; in_box "$left"; screen shaded-idle clear-
	eq "'${left[1,12]}…${left[-12,-1]}': somebody has been at it, so it stays" 3 "$(send_rc codex)"
	eq "…untouched" "" "$(typed)"
done
reset; in_box "$_APEX_NUDGE"; screen shaded-idle clear-
eq "with APEX_SEND_CLEAR=0 it stays" "3 " "$(APEX_SEND_CLEAR=0 send_rc codex) $(typed)"
nl=$'\n  '
_apex_nudge_left "${_APEX_NUDGE/ attached/$nl attached}" && got=yes || got=no
eq "where the box wraps it does not matter" yes $got
# Of a message taller than the box only the end shows, and that could be anyone's.
reset; screen shaded-tall; screen shaded-idle clear-
err=$(_send_to_pane %7 hello codex 2>&1) && rc=0 || rc=$?
eq "text whose first line has scrolled away stays" "3 " "$rc $(typed)"
contains "…and the sender is told" "codex's input box there holds unsent input" "$err"

print "pair relay"
reset; screen shaded-dialog; print 2 > "$LOG/exit"
rc=0; _pair_relay $MGR w:%7 "2 findings" 2>/dev/null || rc=$?
eq "is refused, which is not the same as failed" 4 $rc
eq "…and logged as that" "1 0" "$(events | grep -c pair-relay-refused || true) $(events | grep -c pair-relay-failed || true)"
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
# Its own nudge, left unsubmitted, holds nothing back. A draft does (issue #170).
reset; in_box "$_APEX_NUDGE"; tick >/dev/null
eq "its own leftover is no draft to wait for" 3 "$(apex_member_get $MGR w:%7 pinged_seq)"
reset; in_box "$_APEX_NUDGE, later"; out=$(tick)
contains "…with a word more it is" "has a draft; deferring" "$out"
eq "…" "2 " "$(apex_member_get $MGR w:%7 pinged_seq) $(typed)"
no_thread() { apex_write_atomic "$(apex_file $MGR)" '{"session":"mgr","agent":"codex"}' }
reset; no_thread; in_box "$_APEX_NUDGE"; screen shaded-idle clear-; tick >/dev/null
eq "where it has to type, the leftover gets the time that any text gets" "" "$(typed)"
_apex_watch_save $MGR '{"box_since":1}'; tick >/dev/null
contains "…and is cleared then" "C-u" "$(typed)"
eq "…and the nudge typed anew" 1 "$(grep -c "^paste .* -- .apex. a member" "$LOG/keys" || true)"
reset; no_thread; in_box "$_APEX_NUDGE, later"; screen shaded-idle clear-; tick >/dev/null
_apex_watch_save $MGR '{"box_since":1}'; tick >/dev/null
eq "…but not with a word more" "" "$(typed)"
# Why it cannot deliver is what the pane shows.
why() { _apex_watch_state $MGR blocked_why }
reset; no_thread; screen shaded-update; tick >/dev/null
contains "a question there is named" "and codex is asking there whether to update itself" "$(why)"
eq "…and gets no keys" "" "$(typed)"
reset; no_thread; screen shaded-starting; tick >/dev/null
contains "one that is starting is called that" "and codex is still starting there" "$(why)"
eq "…and not logged at once, as it passes" 0 "$(events 2>/dev/null | grep -c watch-degraded || true)"
reset; no_thread; print 'no box at all' > "$LOG/screen"; tick >/dev/null
contains "a screen it does not know is called that" "input box is not recognised" "$(why)"
eq "…and logged at once" 1 "$(events | grep -c watch-degraded || true)"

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
reset; screen narrow-trust
eq "the trust question needs attention" needs-attention "$(fact .agent)"
contains "…saying which it is" "Trust this folder?" "$(fact .attention_detail)"
reset; screen shaded-draft1
sed 's/a draft of one line/esc to clear notes | enter to submit answer/' "$LOG/screen" > "$LOG/s"; mv "$LOG/s" "$LOG/screen"
eq "a draft that quotes a footer does not" idle "$(fact .agent)"

for f in $QUESTIONS; do
	reset; screen $f
	eq "$f needs attention" needs-attention "$(fact .agent)"
done

print "a question that comes up while the pane is being judged"
# The screen is the trust question from the second look on.
reset; screen shaded-model; screen shaded-trust next-
why=$(
	tmux() {
		command tmux "$@"
		[[ $1 == capture-pane && " $* " != *' -e '* && -e $LOG/next-screen ]] && mv "$LOG/next-screen" "$LOG/screen"
		return 0
	}
	_pane_refuses %7 codex; print -r -- "$APEX_SEND_BLOCKED" )
eq "is not taken for another" "codex's input box is not recognised there" "$why"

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
