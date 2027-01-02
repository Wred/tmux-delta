#!/usr/bin/env zsh
# Tests for waking a codex manager without typing into it (issue #102):
# _apex_watch_codex in scripts/tmux-apex.sh, and reading codex's input box.
#
# The scripts are the real ones. tmux and codex are stubs on PATH: the pane's
# contents and options come from files, and what codex was sent goes to a log.
# tests/fixtures/codex-0.180.0-*.ansi are real captures, taken with `capture-pane -e`.
# shaded-* are of a pane with a client attached, whose background codex could ask
# for; the others of one without. idle, draft, tall and working are only the bottom
# of the screen. The rest are all of it, and end with a line for the cursor:
# '#{cursor_flag} #{cursor_y}'.
#
# Run: tests/apex-codex-manager.test.sh

source "${0:A:h}/lib/hermetic.zsh"
source "${0:A:h}/lib/codex-locks.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
FIX="$ROOT/tests/fixtures"
T=$(mktemp -d "${TMPDIR:-/tmp}/apex-codex-manager-test.XXXXXX")
trap 'close_locks; rm -rf "$T"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }
lacks() { if [[ $3 != *$2* ]]; then ok "$1"; else bad "$1" "expected NOT to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi }

export LOG="$T/log" XDG_CACHE_HOME="$T/cache" CODEX_HOME="$T/codex"
mkdir -p "$T/bin" "$LOG"
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	capture-pane)
		cat "$LOG/screen"
		[[ "$*" == *'; display-message'*cursor_y* ]] && print -r -- "$(<"$LOG/cursor") 2 %1" ;;
	list-clients) cat "$LOG/clients" ;;
	list-panes)   [[ "$*" == *session_name* ]] && print 'w:%7' || print '%1' ;;
	display-message)
		case "$*" in
			*@apex_wake_mode*)    cat "$LOG/wake" ;;
			*pane_current_path*)  print /src/repo ;;
			*pane_current_command*) print codex ;;
			*'#S'*) print mgr ;;
			'display-message -c '*) print -r -- "$*" >> "$LOG/told" ;;
		esac ;;
	show-option)
		case "$*" in
			*@apex_role*) print manager ;;
			*@apex_native_delivery*) print -r -- "${NATIVE:-}" ;;
			*@opencode_session*) print -r -- "${CHAT:-}" ;;
		esac ;;
	send-keys)    shift; print -r -- "$*" >> "$LOG/keys" ;;
	# A paste, which tmux's guard finds in no mode.
	load-buffer)  print -r -- "paste -- $(cat)" >> "$LOG/keys"; print typed ;;
	# tmux's guard on the Enter, which finds the cursor where it was.
	if-shell)
		[[ $6 == *' Enter ;'* ]] && print -r -- "-t $4 Enter" >> "$LOG/keys" \
			|| print -r -- "${${6%% \;*}#send-keys }" >> "$LOG/keys"
		print typed ;;
esac
exit 0
STUB
# Records each argument on a line of its own, and fails while $LOG/refuse exists.
# With $LOG/hang it never takes the message, with $LOG/stubborn it also ignores
# being asked to stop, with $LOG/tidy it does stop but with an exit code of its own,
# and with $LOG/slow it takes it but answers too late.
cat > "$T/bin/codex" <<'STUB'
#!/usr/bin/env zsh
[[ -e $LOG/stubborn ]] && trap '' TERM
[[ -e $LOG/tidy ]] && { trap 'exit 1' TERM; sleep 15 & wait; exit 1 }
[[ -e $LOG/stubborn || -e $LOG/hang ]] && { sleep 15; exit 1 }
print -rl -- "$@" "--end--" >> "$LOG/codex"
[[ -e $LOG/slow ]] && sleep 15
[[ ! -e $LOG/refuse ]]
STUB
# A stock macOS has none, so nothing here may need it.
cat > "$T/bin/timeout" <<'STUB'
#!/bin/sh
echo "$*" >> "$LOG/timeout"
exit 127
STUB
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

source "$ROOT/scripts/tmux-apex.sh" >/dev/null 2>&1
MGR=mgr
_agent_pane() { [[ $1 == *:* ]] && print -r -- "${1#*:}" || print %1 }
# What typing does is covered by apex-send.test.sh; here only whether it happens.
_send_to_pane() { print -r -- "typed: $2" >> "$LOG/keys"; APEX_SEND_CLEARED="" }

record() { apex_write_atomic "$(apex_file $MGR)" "$1" }
# settled <seq> — w:%7 went idle, and the manager has not been told.
settled() { print -r -- "{\"status\":\"idle\",\"seq\":$1,\"pinged_seq\":$(( $1 - 1 )),\"pair_message\":\"\"}" > "$(apex_member_file $MGR w:%7)" }
pinged() { jq -r .pinged_seq "$(apex_member_file $MGR w:%7)" }
# screen <name> — a capture, or something made up: a turn running over an empty box
# (from two captures), codex's approval dialog with nothing shaded (worded as in its
# source), a dialog in front of an empty box that stays visible, a copy of the
# working line as the last output, and something unknown. The cursor of the captures
# without one is put where codex had it, on the last line of the box.
screen() {
	print "0 0" > "$LOG/cursor"
	case $1 in
		shaded-*|after)
			sed '$d' "$FIX/codex-0.180.0-$1.ansi" > "$LOG/screen"; tail -n1 "$FIX/codex-0.180.0-$1.ansi" > "$LOG/cursor"; return ;;
		covered) screen shaded-idle; print "0 12" > "$LOG/cursor"; return ;;
		copied)  screen shaded-idle; sed '17s/$/• Working (9s • esc to interrupt)/' "$LOG/screen" > "$LOG/s"; mv "$LOG/s" "$LOG/screen"; return ;;
		working-empty) { grep interrupt "$FIX/codex-0.180.0-working.ansi"; cat "$FIX/codex-0.180.0-idle.ansi" } > "$LOG/screen" ;;
		dialog)  print -l -- '  Would you like to run the following command?' '' '  $ rm -rf build' '' \
			'› 1. Yes, proceed (y)' '  2. No, and tell Codex what to do differently (esc)' '' \
			'  Press enter to confirm or esc to cancel' > "$LOG/screen" ;;
		unknown) print -r -- "no box at all" > "$LOG/screen" ;;
		*)       cp "$FIX/codex-0.180.0-$1.ansi" "$LOG/screen" ;;
	esac
	local rule=$(grep -n '───' "$LOG/screen" | tail -n1)
	[[ -n $rule ]] && print "1 $(( ${rule%%:*} - 2 ))" > "$LOG/cursor"
	return 0
}
reset() {
	close_locks
	rm -rf "$LOG" "$(apex_dir $MGR)" "$CODEX_HOME"; mkdir -p "$LOG"; apex_init_dirs $MGR
	touch "$LOG"/{wake,keys,codex,clients,told}
	screen idle
	record '{"session":"mgr","agent":"codex","agent_session":"thread-1"}'
	settled 3
}
# freeze — from here to `unfunction date` the clock stands still, for checks whose
# limit is too short for a slow machine (issue #132).
freeze() {
	frozen=$(date +%s)
	date() { [[ "$*" == +%s ]] && print -r -- $frozen || command date "$@" }
}
tick()  { _apex_watch_tick $MGR 2>/dev/null }
sent()  { grep -c -- '^--end--$' "$LOG/codex" || true }
degraded() { grep -c watch-degraded "$(apex_events_file $MGR)" 2>/dev/null || true }
later() { _apex_watch_save $MGR "$(jq -nc --argjson t $(( $(date +%s) - $2 )) "{$1:\$t}")" }

print "an idle manager"
reset; out=$(tick)
contains "is sent the event" "queued for mgr: w:%7#3" "$out"
eq "…to the conversation init recorded" "queue
--thread
thread-1
--message" "$(head -n 4 "$LOG/codex")"
contains "…with the event in the message" "session=w:%7" "$(<"$LOG/codex")"
contains "…and what to do with it" "review them and act" "$(<"$LOG/codex")"
eq "nothing is typed" "" "$(<"$LOG/keys")"
eq "the event counts as delivered" 3 "$(pinged)"
tick >/dev/null; eq "a second tick does not send it again" 1 "$(sent)"
eq "nor does codex's own prompt hook" "" "$(_cmd_pending --mark-delivered 2>/dev/null)"
settled 4; tick >/dev/null; eq "a new event is sent" 2 "$(sent)"
contains "the log says how" '"via":"codex queue"' "$(<"$(apex_events_file $MGR)")"

reset; _cmd_pending --mark-delivered >/dev/null 2>&1; tick >/dev/null
eq "an event the prompt hook took first is not sent" 0 "$(sent)"

print "\npolite, the default"
for s in draft tall working shaded-draft1 shaded-draft shaded-tall shaded-ultra shaded-slash shaded-shell shaded-working shaded-working-draft; do
	reset; screen $s; out=$(tick)
	contains "$s: holds the wake back" deferring "$out"
	eq "$s: …sending and typing nothing" "0 " "$(sent) $(<"$LOG/keys")"
	eq "$s: …and the event stays pending" 2 "$(pinged)"
done
for s in working-empty shaded-working; do
	reset; screen $s; tick >/dev/null; later turn_since 700
	sed 's/([0-9]*s/(11m 40s/' "$LOG/screen" > "$LOG/s"; mv "$LOG/s" "$LOG/screen"; tick >/dev/null
	eq "$s: holds for as long as its clock runs" 0 "$(sent)"
	freeze
	later turn_since 9; tick >/dev/null; eq "$s: …which may hang for a moment" 0 "$(sent)"
	later turn_since 10; tick >/dev/null; eq "$s: …but not longer" 1 "$(sent)"
	unfunction date
done
reset; screen working; tick >/dev/null
screen draft; tick >/dev/null; eq "a draft that replaces a running turn still holds" 0 "$(sent)"
screen idle; tick >/dev/null; eq "an emptied box lets it go" 1 "$(sent)"
reset; screen draft; tick >/dev/null; later box_since 570; tick >/dev/null
eq "a draft holds for APEX_POLITE_STALE seconds" 0 "$(sent)"
later box_since 601; tick >/dev/null
eq "…and no longer than that" 1 "$(sent)"
eq "…without being touched" "" "$(<"$LOG/keys")"
eq "a limit that is not a number falls back" 600 "$(APEX_POLITE_STALE=soon zsh -c "source ${(q)ROOT}/scripts/tmux-apex.sh >/dev/null 2>&1; print \$APEX_POLITE_STALE")"
reset; print -r -- "no box at all" > "$LOG/screen"; tick >/dev/null
eq "a screen it cannot read does not hold" 1 "$(sent)"
for s in after covered; do
	reset; screen $s; tick >/dev/null
	eq "$s: what only looks like a draft does not hold" 1 "$(sent)"
done
reset; screen shaded-dialog; tick >/dev/null
eq "an approval dialog does: codex would keep the message if it were declined" 0 "$(sent)"
reset; print eager > "$LOG/wake"; screen shaded-dialog; tick >/dev/null
eq "…except in eager mode" 1 "$(sent)"
reset; screen shaded-draft; print "1 2" > "$LOG/cursor"; tick >/dev/null
eq "nor does a box without the cursor in it" 1 "$(sent)"
for s in shaded-after copied; do
	reset; screen $s; tick >/dev/null; later turn_since 10; tick >/dev/null
	eq "$s: output that looks like a running turn holds for seconds only" 1 "$(sent)"
done
reset; print polite > "$LOG/wake"; screen draft; contains "polite can be spelled out" deferring "$(tick)"

print "\neager"
for s in draft working; do
	reset; print eager > "$LOG/wake"; screen $s; tick >/dev/null
	eq "$s: sent at once" 1 "$(sent)"
	eq "$s: …with nothing typed" "" "$(<"$LOG/keys")"
done

print "\nquiet"
reset; print quiet > "$LOG/wake"; contains "never wakes" quiet "$(tick)"
eq "…by either route" "0 " "$(sent) $(<"$LOG/keys")"
contains "…but the events are there for the next turn" "session=w:%7" "$(_cmd_pending --mark-delivered 2>/dev/null)"
reset; print quiet > "$LOG/wake"; record '{"session":"mgr","agent":"codex"}'; tick >/dev/null
eq "nor does it type when no conversation is known" "" "$(<"$LOG/keys")"

print "\nwhen codex does not take it"
reset; touch "$LOG/refuse"; tick >/dev/null
eq "the event is still pending" 2 "$(pinged)"
contains "…and is typed instead" "typed: [apex]" "$(<"$LOG/keys")"
later nudged_at 30; tick >/dev/null
eq "the queue is not retried every second" 1 "$(sent)"
rm "$LOG/refuse"; later queue_failed_at 61; later nudged_at 61; tick >/dev/null
eq "…only after a while" 2 "$(sent)"
eq "…which delivers it" 3 "$(pinged)"
reset; touch "$LOG/refuse"; screen draft; later box_since 601
_apex_watch_save $MGR '{"box":"draft line one draft line two draft line three"}'; tick >/dev/null
eq "a draft held as long as it may be is tried" 1 "$(sent)"
eq "…and not typed over when that fails" "" "$(<"$LOG/keys")"
later box_since 9999; tick >/dev/null
eq "…however long it has been there" "" "$(<"$LOG/keys")"
eq "…with the event still pending" 2 "$(pinged)"
screen idle; tick >/dev/null
eq "…and typed once the box is empty" 1 "$(grep -c typed: "$LOG/keys")"

print "\ntyping, when it comes to that"
# A turn's clock that stood still for 10s between two ticks would no longer count.
freeze
for why in "a failed call" "no conversation"; do
	for s in draft tall working working-empty dialog unknown idle \
		shaded-draft shaded-tall shaded-ultra shaded-shell shaded-working shaded-working-draft shaded-dialog covered shaded-idle; do
		reset; screen $s
		# eager, so that the screen does not already hold back the call.
		print eager > "$LOG/wake"
		if [[ $why == "a failed call" ]]; then touch "$LOG/refuse"; else record '{"session":"mgr","agent":"codex"}'; fi
		tick >/dev/null
		# The typing path's own grace period for what is in the box, long over.
		_apex_watch_save $MGR "$(jq -nc --arg b "$(_box_text_of "$(<"$LOG/screen")")" '{box:$b, box_since:1}')"
		tick >/dev/null
		if [[ $s == (shaded-|)idle ]]; then
			eq "$why, $s: types, once" 1 "$(grep -c typed: "$LOG/keys")"
		else
			eq "$why, $s: types nothing" "" "$(<"$LOG/keys")"
		fi
		eq "$why, $s: …and the event stays pending" 2 "$(pinged)"
	done
done
unfunction date

reset; touch "$LOG/refuse"; screen shaded-after; tick >/dev/null; later turn_since 10; tick >/dev/null
eq "output that looks like a running turn does not keep it from typing" 1 "$(grep -c typed: "$LOG/keys")"

print "\nafter an interrupt"
# turns <event>… — thread-1's rollout file with these turn events, written as codex
# 0.180.0 does, and something else after the last one.
turns() {
	local d="$CODEX_HOME/sessions/2027/01/01" e
	mkdir -p "$d"
	for e in "$@" '"type":"token_count","info":null'; do
		print -r -- '{"timestamp":"2027-01-01T16:42:10.339Z","ordinal":1,"type":"event_msg","payload":{'"$e"'}}'
	done > "$d/rollout-2027-01-01T11-23-50-thread-1.jsonl"
}
started='"type":"task_started","turn_id":"t"' complete='"type":"task_complete","turn_id":"t","last_agent_message":"ok"'
aborted='"type":"turn_aborted","root_turn_id":"t","turn_id":"t","reason":"interrupted"'
for w in polite eager; do
	reset; print $w > "$LOG/wake"; screen shaded-idle; turns $started $complete $started $aborted; tick >/dev/null
	eq "$w: the queue, which would not run, is not used" 0 "$(sent)"
	eq "$w: …but the nudge typed, as that starts a turn" 1 "$(grep -c typed: "$LOG/keys")"
	eq "$w: …and the event left pending for it" 2 "$(pinged)"
	tick >/dev/null; eq "$w: …once" 1 "$(grep -c typed: "$LOG/keys")"
	reset; print $w > "$LOG/wake"; screen shaded-draft; turns $started $aborted; tick >/dev/null; later box_since 601; tick >/dev/null
	eq "$w: with a draft neither is done, however old it is" "0 " "$(sent) $(<"$LOG/keys")"
	eq "$w: …and the event stays pending" 2 "$(pinged)"
done
reset; screen unknown; turns $started $aborted; tick >/dev/null
contains "on a screen it does not know, the log says why" "codex was interrupted" "$(grep watch-degraded "$(apex_events_file $MGR)")"
reset; print quiet > "$LOG/wake"; turns $started $aborted; tick >/dev/null
eq "quiet stays quiet" "0 " "$(sent) $(<"$LOG/keys")"
reset; turns $started "${aborted/interrupted/budget_limited}"; tick >/dev/null
eq "a turn that ran out of budget counts too" 0 "$(sent)"
reset; turns $started $aborted $started $complete; tick >/dev/null
eq "the next turn makes the queue usable again" 1 "$(sent)"
reset; turns $started "${aborted/interrupted/replaced}"; tick >/dev/null
eq "other ends of a turn do not stop it" 1 "$(sent)"
quoted=$(jq -Rn --arg l "{\"type\":\"event_msg\",\"payload\":{$aborted}}" '$l')
reset; turns $started "${complete/\"ok\"/$quoted}"; tick >/dev/null
eq "nor does a message that quotes an interrupt" 1 "$(sent)"
reset; turns; print -r -- "not json" > "$CODEX_HOME/sessions/2027/01/01/rollout-2027-01-01T11-23-50-thread-1.jsonl"; tick >/dev/null
eq "a file it cannot read leaves the queue in use" 1 "$(sent)"

print "\nwhen the pane may show another conversation"
zmodload zsh/datetime
# aged <file> <seconds> — as if last written that long ago. locked <conversation>
# <seconds> — open since then, which is what codex's lock files say.
aged()   { touch "$1"; TZ=UTC touch -t "$(TZ=UTC strftime %Y%m%d%H%M.%S $(( EPOCHSECONDS - $2 )))" "$1" }
locked() { open_lock $1; aged "$CODEX_HOME/thread-writer-locks/$1.lock" $2 }
# killed <conversation> <seconds> — its codex was killed, which left the lock file.
killed() { locked $1 $2; kill_lock $1 }
# used <seconds> <event>… — the last turn of thread-1 was that long ago.
used()   { turns "${@:2}"; aged "$CODEX_HOME"/sessions/2027/01/01/*-thread-1.jsonl $1 }
for w in polite eager; do
	reset; print $w > "$LOG/wake"; used 300 $started $complete; locked other 300; out=$(tick)
	eq "$w: a closed conversation is sent nothing" 0 "$(sent)"
	eq "$w: …nor is anything typed, as the pane is not the manager's" "" "$(<"$LOG/keys")"
	eq "$w: …and the event stays pending" 2 "$(pinged)"
	contains "$w: …which is logged, with the reason" "the codex conversation that ran 'init' is closed" "$(<"$(apex_events_file $MGR)")"
	locked thread-1 0; tick >/dev/null; eq "$w: once it is resumed the event is sent" 1 "$(sent)"

	for last in "$started $complete" "$started"; do
		reset; print $w > "$LOG/wake"; used 300 ${=last}; killed thread-1 300; locked other 300; tick >/dev/null
		eq "$w: nor is one whose codex was killed${${last:#*$complete}:+ in a turn}" "0 2" "$(sent) $(pinged)"
		contains "$w: …which is logged too" "the codex conversation that ran 'init' is closed" "$(<"$(apex_events_file $MGR)")"
	done

	reset; print $w > "$LOG/wake"; used 300 $started $complete; locked thread-1 300; tick >/dev/null
	eq "$w: one that is open is sent it" 1 "$(sent)"

	reset; print $w > "$LOG/wake"; used 300 $started $complete; locked thread-1 300; locked other 5; tick >/dev/null
	eq "$w: with a later one just opened, it waits" "0 2" "$(sent) $(pinged)"
	eq "$w: …typing nothing" "" "$(<"$LOG/keys")"
	locked other 70; tick >/dev/null; eq "$w: …until the first would have closed" 1 "$(sent)"
	locked other 60; _apex_watch_save $MGR "{\"codex_seen\":$EPOCHSECONDS}"; settled 4; tick >/dev/null
	eq "$w: …once for each" 2 "$(sent)"

	reset; print $w > "$LOG/wake"; used 5 $started $complete; locked thread-1 300; locked other 70; tick >/dev/null
	eq "$w: that is a minute after its last turn" 0 "$(sent)"
	reset; print $w > "$LOG/wake"; used 300 $started; locked thread-1 300; locked other 200; tick >/dev/null
	eq "$w: …and not while one is running" 0 "$(sent)"
done
reset; used 5 $started $complete; locked other 400; locked thread-1 300; tick >/dev/null
eq "one that was opened earlier does not matter" 1 "$(sent)"
reset; used 300 $started $complete; locked thread-1 300; killed other 5; tick >/dev/null
eq "nor does one whose codex was killed" 1 "$(sent)"
reset; used 300 $started $complete; locked thread-1 300; killed other 5; locked another 10; tick >/dev/null
eq "…though one behind it may" 0 "$(sent)"
reset; used 300 $started $complete; locked thread-1 300; locked other 5
print -r -- '{"status":"idle","seq":3,"pinged_seq":2,"pair_message":"","agent_session_id":"other"}' > "$(apex_member_file $MGR w:%7)"; tick >/dev/null
eq "nor does a member's own" 1 "$(sent)"
reset; used 300 $started $complete; tick >/dev/null
eq "a codex without lock files is sent the event" 1 "$(sent)"
reset; locked other 5; tick >/dev/null
eq "so is one whose conversation is kept somewhere else" 1 "$(sent)"

print "\nwhen nothing can be delivered"
for why in "a failed call" "no conversation"; do
	reset; screen unknown; print /dev/pts/1 > "$LOG/clients"; print /dev/pts/2 >> "$LOG/clients"
	if [[ $why == "a failed call" ]]; then touch "$LOG/refuse"; else record '{"session":"mgr","agent":"codex"}'; fi
	tick >/dev/null; tick >/dev/null; later queue_failed_at 61; tick >/dev/null
	eq "$why: is logged once" 1 "$(degraded)"
	contains "$why: …with the reason" "input box is not recognised" "$(grep watch-degraded "$(apex_events_file $MGR)")"
	later blocked_since 150; tick >/dev/null
	eq "$why: nobody is bothered at first" "" "$(<"$LOG/told")"
	later blocked_since 181; tick >/dev/null; tick >/dev/null
	eq "$why: after a few minutes every client is told, once" "/dev/pts/1 /dev/pts/2" "$(awk '{print $3}' "$LOG/told" | paste -sd' ' -)"
	eq "$why: the event stays pending" 2 "$(pinged)"
done
reset; screen unknown; touch "$LOG/refuse"; tick >/dev/null; later blocked_since 181; tick >/dev/null
print /dev/pts/1 > "$LOG/clients"; tick >/dev/null
eq "whoever attaches later is told too" 1 "$(wc -l < "$LOG/told" | tr -d ' ')"
rm "$LOG/refuse"; later queue_failed_at 61; tick >/dev/null
eq "a delivery ends it" "1 " "$(degraded) $(_apex_watch_state $MGR blocked_since)"
touch "$LOG/refuse"; settled 4; tick >/dev/null; eq "…so that the next time counts again" 2 "$(degraded)"
screen idle; later nudged_at 61; tick >/dev/null
eq "typing ends it" "1 " "$(grep -c typed: "$LOG/keys") $(_apex_watch_state $MGR blocked_since)"
reset; screen unknown; touch "$LOG/refuse"; tick >/dev/null; _cmd_pending --mark-delivered >/dev/null 2>&1; tick >/dev/null
eq "so does a prompt hook that takes the events" "" "$(_apex_watch_state $MGR blocked_since)"
reset; screen unknown; touch "$LOG/refuse"; tick >/dev/null; print quiet > "$LOG/wake"; tick >/dev/null
eq "and choosing quiet" "" "$(_apex_watch_state $MGR blocked_since)"
for s in draft shaded-working; do
	reset; screen unknown; touch "$LOG/refuse"; tick >/dev/null; screen $s; later queue_failed_at 61; tick >/dev/null
	eq "$s: and having a normal reason to wait" "1 " "$(degraded) $(_apex_watch_state $MGR blocked_since)"
done
for s in draft shaded-draft working shaded-working; do
	reset; screen $s; touch "$LOG/refuse"; print eager > "$LOG/wake"; print /dev/pts/1 > "$LOG/clients"
	tick >/dev/null; tick >/dev/null
	eq "$s: is no reason for any of this" "0 " "$(degraded) $(<"$LOG/told")"
done

# A question holds the events back until a person answers it (issue #184).
reset; screen dialog; print /dev/pts/1 > "$LOG/clients"; tick >/dev/null; tick >/dev/null
eq "a question: is no reason for any of this at first" "0 " "${$(degraded):-0} $(<"$LOG/told")"
later blocked_since 181; tick >/dev/null; tick >/dev/null
eq "…but is once it has stayed for some minutes" "1 1" "$(degraded) $(wc -l < "$LOG/told" | tr -d ' ')"
contains "…with the reason" "codex is asking for an approval or an answer there" "$(grep watch-degraded "$(apex_events_file $MGR)")"
contains "…which the client sees too" "events are waiting for this manager, because codex is asking" "$(<"$LOG/told")"
eq "…and nothing is sent to it" 0 "$(sent)"
screen idle; tick >/dev/null
eq "the answer ends it" "1 " "$(sent) $(_apex_watch_state $MGR blocked_since)"

print "\nwhen codex does not answer"
# Short only where codex is not to answer: a busy machine can take over 1s to get
# an answer from the stub (issue #132).
queue_secs=$_APEX_CODEX_QUEUE_SECS
_APEX_CODEX_QUEUE_SECS=1
for s in hang stubborn tidy; do
	reset; touch "$LOG/$s"; t0=$SECONDS; tick >/dev/null
	(( SECONDS - t0 < 6 )) && ok "$s: the call is cut off" || bad "$s: the call is cut off" "took $(( SECONDS - t0 ))s"
	eq "$s: …with nothing typed" "" "$(<"$LOG/keys")"
	eq "$s: …and a note in the log" 1 "$(degraded)"
	contains "$s: …and the lock free for the prompt hook" "session=w:%7" "$(APEX_LOCK_WAIT=1 _cmd_pending --mark-delivered 2>/dev/null)"
done
reset; tick >/dev/null
[[ ! -e $LOG/timeout ]] && ok "timeout(1) is not used" || bad "timeout(1) is not used" "$(<"$LOG/timeout")"
reset; touch "$LOG/slow"; tick >/dev/null
eq "a message it may have taken is not typed as well" "1 " "$(sent) $(<"$LOG/keys")"
eq "…and the event stays pending" 2 "$(pinged)"
settled 4; tick >/dev/null; eq "…without another try at once, even for a new one" "1 " "$(sent) $(<"$LOG/keys")"
rm "$LOG/slow"; _APEX_CODEX_QUEUE_SECS=$queue_secs; later nudged_at 61; tick >/dev/null
eq "…only after a while" "2 4" "$(sent) $(pinged)"
lock="$(apex_dir $MGR)/pending.lock"
reset; ( apex_lock_acquire "$lock"; sleep 4 ) & sleep 0.5
out=$(APEX_LOCK_WAIT=1 _apex_watch_tick $MGR 2>/dev/null); wait
lacks "while another consumer is delivering, nothing is said to be sent" "queued for" "$out"
eq "…or typed" "0 " "$(sent) $(<"$LOG/keys")"
lacks "…or logged as sent" watch-nudge "$(cat "$(apex_events_file $MGR)" 2>/dev/null)"
tick >/dev/null; eq "…and what it left is sent on the next tick" 1 "$(sent)"

print "\nwhich conversation"
rollout() { mkdir -p "$CODEX_HOME/sessions/2027/01/01"
	print -r -- "{\"type\":\"session_meta\",\"payload\":{\"session_id\":\"$1\",\"cwd\":\"$2\"}}" > "$CODEX_HOME/sessions/2027/01/01/rollout-$1.jsonl" }
reset; rollout newer /src/repo; tick >/dev/null
contains "the recorded one beats a newer one in the directory" thread-1 "$(<"$LOG/codex")"
# That one may be another agent's, which would then get the manager's events.
reset; record '{"session":"mgr","agent":"codex","agent_session":""}'; rollout found /src/repo; tick >/dev/null
eq "with none recorded it is typed, not sent to the newest" "0 1" "$(sent) $(grep -c typed: "$LOG/keys")"
eq "…and the event stays pending" 2 "$(pinged)"
reset; record '{"session":"mgr","agent":"opencode","agent_session":"s"}'; screen idle; tick >/dev/null
eq "another agent's manager is not sent to codex" 0 "$(sent)"
# It has no live plugin here, and in opencode's permission dialog Enter allows the command.
eq "an opencode manager without its plugin is not typed into" 0 "$(grep -c typed: "$LOG/keys")"
eq "…the event stays pending" 2 "$(pinged)"
contains "…and doctor can say why" "has not loaded tmux-delta's plugin" "$(_apex_watch_state $MGR blocked_why)"
# Its plugin runs, and leaves the events pending while the pane has no conversation.
reset; record '{"session":"mgr","agent":"opencode","agent_session":"s"}'; screen idle
NATIVE=$$ tick >/dev/null
contains "one without a conversation is reported" "no conversation of its own" "$(_apex_watch_state $MGR blocked_why)"
eq "…and not typed into" 0 "$(grep -c typed: "$LOG/keys")"
NATIVE=$$ CHAT=s tick >/dev/null
eq "…until it has one" "" "$(_apex_watch_state $MGR blocked_why)"

print "\nwhich conversation a message for a member goes to"
# talk <conversation> <root> <seconds> — a codex conversation in /src/wt, last used
# that long ago and open. Its root is itself, except for a subagent.
talk() {
	local d="$CODEX_HOME/sessions/2027/01/01"; mkdir -p "$d"
	print -r -- '{"type":"session_meta","payload":{"id":"'$1'","session_id":"'$2'","cwd":"/src/wt"}}' > "$d/rollout-2027-01-01T11-00-00-$1.jsonl"
	aged "$d/rollout-2027-01-01T11-00-00-$1.jsonl" $3
	locked $1 $3
}
# has <member> <conversation> — what is on record for it.
has()  { print -r -- '{"agent":"codex","worktree":"/src/wt","status":"idle","seq":1,"pinged_seq":1,"agent_session_id":"'$2'"}' > "$(apex_member_file $MGR $1)" }
# to_worker — sends to w:%7, and says which conversation got it.
to_worker() { : > "$LOG/codex"; _send_native codex /src/wt "carry on" $MGR w:%7 && sed -n 3p "$LOG/codex" || print "none: $(sent)" }
reset; talk thread-w thread-w 300; talk thread-r thread-r 10; has w:%7 thread-w; has r:%8 thread-r
eq "its own, though its reviewer's in the same worktree is newer" thread-w "$(to_worker)"
has w:%7 ""
eq "not on record: the one that is nobody else's" thread-w "$(to_worker)"
talk thread-sub thread-w 5
eq "…of which a subagent is a part" thread-w "$(to_worker)"
has r:%8 ""
eq "…and none when there are two" "none: 0" "$(to_worker)"
kill_lock thread-r
eq "…unless only one is open" thread-w "$(to_worker)"
has w:%7 thread-r
eq "a closed one, which would keep the message, is sent nothing" "none: 0" "$(to_worker)"

print "\nreading codex's box"
for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	export LC_ALL=$loc
	cap() { print -r -- "$(<"$FIX/codex-0.180.0-$1.ansi")" }
	eq "[$loc] the dim placeholder is an empty box" "" "$(_box_text_of "$(cap idle)")"
	eq "[$loc] every line of a draft" "draft line one draft line two draft line three" "$(_box_text_of "$(cap draft)")"
	eq "[$loc] its first line" "draft line one" "$(_box_line_of "$(cap draft)")"
	contains "[$loc] a draft taller than the box" "tall draft line 45" "$(_box_text_of "$(cap tall)")"
	# look <name> — what _codex_look makes of it: box, draft, running turn.
	look() { reset; screen $1; _codex_look %1; print -r -- "$codex_box|$codex_draft|$codex_turn" }
	eq "[$loc] a running turn" "1|busy draft one busy draft two|• Working (9s • esc to interrupt) · 1 background terminal running · /ps to view · /stop to close" "$(look working)"
	eq "[$loc] no running turn" "1|draft line one draft line two draft line three|" "$(look draft)"
	eq "[$loc] shaded: an empty box" "1||" "$(look shaded-idle)"
	eq "[$loc] shaded: a draft of one line" "1|a draft of one line|" "$(look shaded-draft1)"
	eq "[$loc] shaded: a draft and a running turn" "1|draft line one draft line two|• Working (7s • esc to interrupt)" "$(look shaded-working-draft)"
	eq "[$loc] shaded: the caret at Ultra effort" "1|draft at ultra|" "$(look shaded-ultra)"
	eq "[$loc] shaded: a menu above the box" "1|/mo|" "$(look shaded-slash)"
	eq "[$loc] shaded: shell mode is not an empty box" "1|!|" "$(look shaded-shell)"
	contains "[$loc] shaded: a draft taller than the box" "its last line|" "$(look shaded-tall)"
	eq "[$loc] an approval dialog is no box" "||" "$(look shaded-dialog)"
	eq "[$loc] nor is a past message, which is shaded either way" "1||" "$(look after)"
	eq "[$loc] …also where the cursor is not known" "" "$(_box_text_of "$(reset; screen after; cat "$LOG/screen")")"
	eq "[$loc] a shaded draft where the cursor is not known" "draft line one draft line two" "$(_box_text_of "$(reset; screen shaded-draft; cat "$LOG/screen")")"
	_codex_input "$(<"$FIX/claude-2.1.358-multiline.ansi")" \
		&& bad "[$loc] Claude Code's box is not codex's" "taken for it" || ok "[$loc] Claude Code's box is not codex's"
done
unset LC_ALL

print "\nwhen the event cannot be marked delivered (issue #121)"
reset; chmod 500 "$(apex_members_dir $MGR)"
tick >/dev/null; tick >/dev/null
eq "nothing is sent, and nothing typed" "0 " "$(sent) $(<"$LOG/keys")"
eq "it is logged once" 1 "$(degraded)"
contains "…with why" "cannot be marked delivered" "$(<"$(apex_events_file $MGR)")"
eq "it is not tried again at once" "" "$(_apex_watch_tick $MGR 2>&1)"
chmod 700 "$(apex_members_dir $MGR)"; later nudged_at 120; tick >/dev/null
eq "once it can be marked it is sent" 1 "$(sent)"

print "\ndoctor"
mkdir -p "$HOME/.codex"
print '{"hooks":{"UserPromptSubmit":[{"hooks":[{"command":"/x/apex-manager-notify.sh prompt json"}]}]}}' > "$HOME/.codex/hooks.json"
wakes() { _cmd_doctor 2>&1 | grep -A2 '^Wakes:' }
reset
contains "says nothing is typed, the mode and the conversation" \
	"Wakes: through 'codex queue', nothing is typed into %1 (mode polite, conversation thread-1)" "$(wakes)"
print eager > "$LOG/wake"; contains "the mode is the one set" "mode eager" "$(wakes)"
reset; touch "$LOG/refuse"; tick >/dev/null
contains "a failed call is reported as typing, and when" "Wakes: TYPED into %1 by the poller, only while its input box is empty" "$(wakes)"
contains "…with how it failed" "call failed (exit 1), for conversation thread-1" "$(wakes)"
_apex_watch_save $MGR '{"queue_rc":127}'
contains "…and what that means when codex is not found" "no codex on the poller's PATH" "$(wakes)"
reset; touch "$LOG/slow"; _APEX_CODEX_QUEUE_SECS=1; tick >/dev/null; _APEX_CODEX_QUEUE_SECS=$queue_secs
contains "a late answer is reported" "'codex queue' does not answer" "$(wakes)"
_cmd_pending --mark-delivered >/dev/null 2>&1; tick >/dev/null
lacks "…until the prompt hook has taken the events" again "$(wakes)"
reset; turns $started $aborted
contains "after an interrupt it says that it types" "Wakes: TYPED into %1" "$(wakes)"
contains "…and why" "codex was interrupted" "$(wakes)"
reset; screen unknown; touch "$LOG/refuse"; tick >/dev/null; later blocked_since 125
contains "when nothing can be delivered it says so, and since when" "Wakes: NOT WORKING. Events have been waiting for 2 min and are not being delivered to %1" "$(wakes)"
contains "…and why" "'codex queue' failed (exit 1), and codex's input box is not recognised there" "$(wakes)"
lacks "…and not that it types" TYPED "$(wakes)"
_cmd_pending --mark-delivered >/dev/null 2>&1; lacks "…until the events are taken" "NOT WORKING" "$(wakes)"
reset; used 300 $started $complete; locked other 300
contains "a closed conversation is reported before there are events" "Wakes: NONE. The codex conversation that ran 'init' is closed (thread-1)" "$(_cmd_pending --mark-delivered >/dev/null 2>&1; wakes)"
tick >/dev/null; settled 4; tick >/dev/null
contains "…and with them as what holds them" "  the codex conversation that ran 'init' is closed." "$(wakes)"
reset; used 300 $started $complete; locked thread-1 300; locked other 5
contains "so is waiting to see which one the pane shows" "Wakes: WAITING. A conversation was opened after the one that manages (thread-1)" "$(wakes)"
reset; record '{"session":"mgr","agent":"codex"}'
contains "so is having no conversation" "No codex conversation is on record" "$(wakes)"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
