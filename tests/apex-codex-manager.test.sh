#!/usr/bin/env zsh
# Tests for waking a codex manager without typing into it (issue #102):
# _apex_watch_codex in scripts/tmux-apex.sh, and reading codex's input box.
#
# The scripts are the real ones. tmux and codex are stubs on PATH: the pane's
# contents and options come from files, and what codex was sent goes to a log.
# tests/fixtures/codex-0.180.0-*.ansi are the bottom of real captures, taken with
# `capture-pane -e`.
#
# Run: tests/apex-codex-manager.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
FIX="$ROOT/tests/fixtures"
T=$(mktemp -d "${TMPDIR:-/tmp}/apex-codex-manager-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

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
	capture-pane) cat "$LOG/screen" ;;
	list-panes)   [[ "$*" == *session_name* ]] && print 'w:%7' || print '%1' ;;
	display-message)
		case "$*" in
			*@apex_wake_mode*)    cat "$LOG/wake" ;;
			*pane_current_path*)  print /src/repo ;;
			*pane_current_command*) print codex ;;
			*'#S'*) print mgr ;;
		esac ;;
	show-option)  [[ "$*" == *@apex_role* ]] && print manager ;;
	send-keys)    shift; print -r -- "$*" >> "$LOG/keys" ;;
esac
exit 0
STUB
# Records each argument on a line of its own, and fails while $LOG/refuse exists.
cat > "$T/bin/codex" <<'STUB'
#!/usr/bin/env zsh
print -rl -- "$@" "--end--" >> "$LOG/codex"
[[ ! -e $LOG/refuse ]]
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
screen() { cp "$FIX/codex-0.180.0-$1.ansi" "$LOG/screen" }
reset() {
	rm -rf "$LOG" "$(apex_dir $MGR)" "$CODEX_HOME"; mkdir -p "$LOG"; apex_init_dirs $MGR
	touch "$LOG"/{wake,keys,codex}
	screen idle
	record '{"session":"mgr","agent":"codex","agent_session":"thread-1"}'
	settled 3
}
tick()  { _apex_watch_tick $MGR 2>/dev/null }
sent()  { grep -c -- '^--end--$' "$LOG/codex" || true }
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
for s in draft tall working; do
	reset; screen $s; out=$(tick)
	contains "$s: holds the wake back" deferring "$out"
	eq "$s: …sending and typing nothing" "0 " "$(sent) $(<"$LOG/keys")"
	eq "$s: …and the event stays pending" 2 "$(pinged)"
done
screen draft; tick >/dev/null; eq "a draft that replaces a running turn still holds" 0 "$(sent)"
screen idle; tick >/dev/null; eq "an emptied box lets it go" 1 "$(sent)"
reset; screen draft; tick >/dev/null; later box_since 599; tick >/dev/null
eq "a draft holds for APEX_POLITE_STALE seconds" 0 "$(sent)"
later box_since 601; tick >/dev/null
eq "…and no longer than that" 1 "$(sent)"
eq "…without being touched" "" "$(<"$LOG/keys")"
eq "a limit that is not a number falls back" 600 "$(APEX_POLITE_STALE=soon zsh -c "source ${(q)ROOT}/scripts/tmux-apex.sh >/dev/null 2>&1; print \$APEX_POLITE_STALE")"
reset; print -r -- "no box at all" > "$LOG/screen"; tick >/dev/null
eq "a screen it cannot read does not hold" 1 "$(sent)"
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
reset; touch "$LOG/refuse"; screen draft; tick >/dev/null; later queue_failed_at 1; tick >/dev/null
eq "typing holds off for a draft too" "" "$(<"$LOG/keys")"

print "\nwhich conversation"
rollout() { mkdir -p "$CODEX_HOME/sessions/2027/01/01"
	print -r -- "{\"type\":\"session_meta\",\"payload\":{\"session_id\":\"$1\",\"cwd\":\"$2\"}}" > "$CODEX_HOME/sessions/2027/01/01/rollout-$1.jsonl" }
reset; rollout newer /src/repo; tick >/dev/null
contains "the recorded one beats a newer one in the directory" thread-1 "$(<"$LOG/codex")"
reset; record '{"session":"mgr","agent":"codex","agent_session":""}'; rollout elsewhere /src/other; rollout found /src/repo; tick >/dev/null
contains "with none recorded, the one in the pane's directory" found "$(<"$LOG/codex")"
reset; record '{"session":"mgr","agent":"codex"}'; tick >/dev/null
eq "with none at all it is typed" "0 1" "$(sent) $(grep -c typed: "$LOG/keys")"
reset; record '{"session":"mgr","agent":"opencode","agent_session":"s"}'; screen idle; tick >/dev/null
eq "another agent's manager is not sent to codex" 0 "$(sent)"

print "\nreading codex's box"
for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	export LC_ALL=$loc
	cap() { print -r -- "$(<"$FIX/codex-0.180.0-$1.ansi")" }
	eq "[$loc] the dim placeholder is an empty box" "" "$(_box_text_of "$(cap idle)")"
	eq "[$loc] every line of a draft" "draft line one draft line two draft line three" "$(_box_text_of "$(cap draft)")"
	eq "[$loc] its first line" "draft line one" "$(_box_line_of "$(cap draft)")"
	contains "[$loc] a draft taller than the box" "tall draft line 45" "$(_box_text_of "$(cap tall)")"
	_codex_working "$(cap working)" && ok "[$loc] a running turn" || bad "[$loc] a running turn" "not seen"
	_codex_working "$(cap draft)" && bad "[$loc] no running turn" "seen" || ok "[$loc] no running turn"
	_codex_input "$(<"$FIX/claude-2.1.358-multiline.ansi")" \
		&& bad "[$loc] Claude Code's box is not codex's" "taken for it" || ok "[$loc] Claude Code's box is not codex's"
done
unset LC_ALL

print "\ndoctor"
mkdir -p "$HOME/.codex"
print '{"hooks":{"UserPromptSubmit":[{"hooks":[{"command":"/x/apex-manager-notify.sh prompt json"}]}]}}' > "$HOME/.codex/hooks.json"
wakes() { _cmd_doctor 2>&1 | grep -A2 '^Wakes:' }
reset
contains "says nothing is typed, the mode and the conversation" \
	"Wakes: through 'codex queue', nothing is typed into %1 (mode polite, conversation thread-1)" "$(wakes)"
print eager > "$LOG/wake"; contains "the mode is the one set" "mode eager" "$(wakes)"
later queue_failed_at 5; contains "a refused message is reported as typing" "Wakes: TYPED into %1" "$(wakes)"
reset; record '{"session":"mgr","agent":"codex"}'
contains "so is having no conversation" "No codex conversation is on record" "$(wakes)"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
