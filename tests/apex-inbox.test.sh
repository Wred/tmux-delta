#!/usr/bin/env zsh
# Tests for in-process delivery to claude, pi (issue #78) and opencode (issue
# #86): the member inbox that `send` and pair relays write for a member whose
# integration advertises @apex_native_delivery, `tmux-apex.sh check`, and the `watch` skip for an
# advertising manager.
#
# A fake tmux on PATH answers the handful of calls involved; the member state
# is real, under a temp XDG_CACHE_HOME.
#
# Run: tests/apex-inbox.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-inbox-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

# ── fake tmux ────────────────────────────────────────────────────────
# One member pane %5 in session w, managed by `mgr`. $NATIVE_PID is what the
# pane's @apex_native_delivery holds; every send-keys is logged to $KEYS_LOG.
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	list-panes)  print -r -- "w:%5"; print -r -- "%5"; print -r -- "%1" ;;
	has-session) exit 0 ;;
	display-message)
		case "$*" in
			*'#S'*) print -r -- "mgr" ;;
			*@apex_wake_mode*) ;;
			*)      print -r -- node ;;
		esac ;;
	show-option)
		case "$*" in
			*@apex_native_delivery*) print -r -- "${NATIVE_PID:-}" ;;
			*@apex_waiter*)          print -r -- "${WAITER_PID:-}" ;;
			*@apex_session*)         print -r -- mgr ;;
			*"-t %5 "*@apex_role*)   print -r -- worker ;;
			*@apex_role*)            print -r -- manager ;;
			*@agent_pane*)           print -r -- "%1" ;;
		esac ;;
	send-keys)   shift; print -r -- "$*" >> "$KEYS_LOG" ;;
	capture-pane) print -r -- '│ >        │' ;;
esac
exit 0
STUB
chmod +x "$BIN/tmux"
# A stub opencode so a `run -s` fallback is visible rather than executed.
print -r -- '#!/usr/bin/env zsh
print -r -- "$*" >> "$RUN_LOG"' > "$BIN/opencode"
chmod +x "$BIN/opencode"
export PATH="$BIN:$PATH" KEYS_LOG="$TMPROOT/keys" XDG_CACHE_HOME="$TMPROOT/cache"
export NATIVE_PID=$$

source "$SCRIPTS/tmux-apex.sh" >/dev/null 2>&1

MGR=mgr M='w:%5'
INBOX=$(apex_inbox_file "$MGR" "$M")
typeset -i cases=0
reset() {
	# Its own run log: `opencode run` is backgrounded, so a case's line may
	# arrive during the next one.
	export RUN_LOG="$TMPROOT/run.$(( ++cases ))"
	rm -rf "$(apex_dir "$MGR")"; apex_init_dirs "$MGR"; : > "$KEYS_LOG"
	: > "$RUN_LOG"
	jq -nc --arg a "${1:-pi}" --arg wt "$TMPROOT" '{agent:$a, worktree:$wt, status:"idle", seq:1, pinged_seq:1}' \
		> "$(apex_member_file "$MGR" "$M")"
}
keys() { cat "$KEYS_LOG" 2>/dev/null }
# The send-keys path itself is covered by apex-send.test.sh; here it only has
# to be visible whether it was taken.
_send_to_pane() { print -r -- "typed into $1: $2" >> "$KEYS_LOG" }

# ── send to a pi member ──────────────────────────────────────────────
print "send to a pi member"

reset
out=$(_cmd_send "$M" "fix the tests" 2>&1)
eq "nothing is typed into an advertising pi member" "" "$(keys)"
eq "the message lands in its inbox" "[apex from:mgr] fix the tests" "$(jq -r .text "$INBOX")"
eq "with its sender" "mgr" "$(jq -r .from "$INBOX")"
contains "send says it was stored, not read" "Not yet confirmed read" "$out"
contains "and names the channel" "inbox: pi" "$out"
eq "the send is logged" send "$(tail -n 1 "$(apex_events_file "$MGR")" | jq -r .event)"

reset
NATIVE_PID= _deliver "$M" mgr "hello" || true
contains "a pi member that does not advertise is typed into as before" "typed into %5" "$(keys)"
[[ ! -e $INBOX ]] && ok "…and gets no inbox" || bad "…and gets no inbox" "inbox exists"

reset
sleep 30 & dead=$!; kill $dead; wait $dead 2>/dev/null || true
NATIVE_PID=$dead _deliver "$M" mgr "hello" || true
contains "a dead advertiser's leftover option is ignored" "typed into %5" "$(keys)"

reset codex
_deliver "$M" mgr "hello" || true
[[ ! -e $INBOX ]] && ok "codex is not sent to the inbox" || bad "codex is not sent to the inbox" "inbox exists"

# ── send to a claude member ──────────────────────────────────────────
# Advertised by apex-claude-wait.sh, which has its own suite.
print "\nsend to a claude member"

reset claude
out=$(WAITER_PID=$$ _cmd_send "$M" "fix the tests" 2>&1)
eq "nothing is typed into an advertising claude member" "" "$(keys)"
eq "the message lands in its inbox" "[apex from:mgr] fix the tests" "$(jq -r .text "$INBOX")"
contains "…and the channel is the inbox" "inbox: claude" "$out"
[[ $out != *NOTE* ]] && ok "with a waiter running there is nothing to note" || bad "with a waiter running there is nothing to note" "$out"
contains "with none, send says when it will be read" "NOTE: nothing in its pane is waiting" "$(WAITER_PID= _cmd_send "$M" "x" 2>&1)"

reset claude
NATIVE_PID= _deliver "$M" mgr "hello" || true
contains "a claude that does not advertise is typed into as before" "typed into %5" "$(keys)"
[[ ! -e $INBOX ]] && ok "…and gets no inbox" || bad "…and gets no inbox" "inbox exists"

reset claude
_pair_relay "$MGR" "$M" "PAIRED REVIEW round 1"
eq "a pair relay to a claude member lands in its inbox" "[apex from:apex-pair] PAIRED REVIEW round 1" "$(_cmd_check "$M")"
eq "…and is never typed" "" "$(keys)"

# ── send to an opencode member ───────────────────────────────────────
print "\nsend to an opencode member"
_opencode_session_for() { print -r -- ses_1 }
# `run -s` is backgrounded; give it a moment to log.
run_log() { sleep 0.3; cat "$RUN_LOG" }
# For a line that must appear: wait for it, however loaded the machine is.
run_log_line() {
	local i
	for i in {1..100}; do [[ -s $RUN_LOG ]] && break; sleep 0.1; done
	cat "$RUN_LOG"
}

reset opencode
out=$(_cmd_send "$M" "fix the tests" 2>&1)
eq "an advertising opencode member gets the message in its inbox" "[apex from:mgr] fix the tests" "$(jq -r .text "$INBOX")"
eq "…never typed" "" "$(keys)"
eq "…and never sent through opencode run" "" "$(run_log)"
contains "…and the channel is the inbox" "inbox: opencode" "$out"

reset opencode
NATIVE_PID= _deliver "$M" mgr "hello" || true
eq "a non-advertising opencode member still uses run -s" "run -s ses_1 -c [apex from:mgr] hello" "$(run_log_line)"
[[ ! -e $INBOX ]] && ok "…and gets no inbox" || bad "…and gets no inbox" "inbox exists"
eq "…and is not typed into" "" "$(keys)"
contains "…whose channel is still native, not inbox" "native: opencode" "$(NATIVE_PID= _cmd_send "$M" "x" 2>&1)"

reset opencode
mkdir -p "${INBOX:h}"; chmod 500 "${INBOX:h}"
rc=0; _deliver "$M" mgr "hello" 2>/dev/null || rc=$?
chmod 700 "${INBOX:h}"
eq "a failed opencode store is a failed delivery" 4 "$rc"
eq "…not typed" "" "$(keys)"
eq "…and not sent through opencode run" "" "$(run_log)"

reset opencode
_pair_relay "$MGR" "$M" "PAIRED REVIEW round 1"
eq "a pair relay to an opencode member lands in its inbox" "[apex from:apex-pair] PAIRED REVIEW round 1" "$(_cmd_check "$M")"

# A store that fails must not fall back to typing into the pane.
reset
mkdir -p "${INBOX:h}"; chmod 500 "${INBOX:h}"
rc=0; _deliver "$M" mgr "hello" 2>/dev/null || rc=$?
chmod 700 "${INBOX:h}"
eq "a failed store is a failed delivery" 4 "$rc"
eq "…and nothing is typed" "" "$(keys)"

# ── check ────────────────────────────────────────────────────────────
print "\ncheck"

reset
_deliver "$M" mgr "first"
_deliver "$M" mgr "second"
eq "--peek shows unread oldest first" "[apex from:mgr] first
[apex from:mgr] second" "$(_cmd_check --peek "$M")"
eq "--peek does not consume" 2 "$(_cmd_check --peek "$M" | wc -l | tr -d ' ')"
eq "check shows them oldest first" "[apex from:mgr] first
[apex from:mgr] second" "$(_cmd_check "$M")"
eq "…and marks them handled" "" "$(_cmd_check "$M")"
_deliver "$M" mgr "third"
eq "only what arrived since is unread" "[apex from:mgr] third" "$(_cmd_check "$M")"
_deliver "$M" mgr "fourth"
eq "--json prints the raw inbox line" "[apex from:mgr] fourth" "$(_cmd_check --json "$M" | jq -r .text)"
eq "an empty inbox prints nothing" "" "$(_cmd_check "$M")"
eq "the cursor is the handled line count" 4 "$(cat "$INBOX.handled")"
eq "check is wired as a subcommand" "" "$("$SCRIPTS/tmux-apex.sh" check "$M" 2>&1)"

# ── pair relay ───────────────────────────────────────────────────────
print "\npair relay"

reset
rc=0; _pair_relay "$MGR" "$M" "PAIRED REVIEW round 1" || rc=$?
eq "a relay stored in the inbox counts as delivered" 0 "$rc"
eq "…logged as a pair-relay" pair-relay "$(tail -n 1 "$(apex_events_file "$MGR")" | jq -r .event)"
eq "…lands in the inbox" "[apex from:apex-pair] PAIRED REVIEW round 1" "$(_cmd_check "$M")"
eq "…and is never typed" "" "$(keys)"

reset
mkdir -p "${INBOX:h}"; chmod 500 "${INBOX:h}"
rc=0; _pair_relay "$MGR" "$M" "PAIRED REVIEW round 2" 2>/dev/null || rc=$?
chmod 700 "${INBOX:h}"
eq "a relay that could not be stored is undelivered" 1 "$rc"
eq "…logged as failed" pair-relay-failed "$(tail -n 1 "$(apex_events_file "$MGR")" | jq -r .event)"
eq "…and not typed either" "" "$(keys)"

# ── one consumer of pending at a time ────────────────────────────────
print "\npending"

reset claude
apex_member_merge "$MGR" "$M" '{"seq":2}'
eq "_pending-sig answers for the waiter" "w:%5#2" "$("$SCRIPTS/tmux-apex.sh" _pending-sig "$MGR")"
lock="$(apex_dir "$MGR")/pending.lock"
apex_lock_acquire "$lock"
eq "while one consumer is delivering, another gets nothing" "" "$(APEX_LOCK_WAIT=1 "$SCRIPTS/tmux-apex.sh" pending --mark-delivered 2>/dev/null)"
contains "…though a plain look is never blocked" "session=w:%5" "$("$SCRIPTS/tmux-apex.sh" pending 2>/dev/null)"
apex_lock_release "$lock"
# Eight at once: each event is handed over once, whoever gets it.
for i in {1..8}; do "$SCRIPTS/tmux-apex.sh" pending --mark-delivered > "$TMPROOT/p$i" 2>/dev/null & done; wait
eq "concurrent consumers hand an event over once" 1 "$(cat "$TMPROOT"/p<1-8> | grep -c 'session=w:%5')"
eq "…and it is then delivered" "" "$("$SCRIPTS/tmux-apex.sh" _pending-sig "$MGR")"

# ── doctor ───────────────────────────────────────────────────────────
print "\ndoctor"

# An agent running this suite would answer for the manager's own.
delta_agent_self() { print -r -- claude }
contains "doctor says when nothing is typed into the manager" \
	"Wakes: in-process, nothing is typed into %1 (mode polite, waiter pid $$)" "$(WAITER_PID=$$ _cmd_doctor 2>&1)"
contains "…when no waiter is up" "no waiter right now" "$(WAITER_PID= _cmd_doctor 2>&1)"
contains "…and when the session still needs a restart" "Wakes: TYPED into %1" "$(NATIVE_PID= _cmd_doctor 2>&1)"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
