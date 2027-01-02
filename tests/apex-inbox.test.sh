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
zmodload zsh/system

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
export FAKE_TYPING="${0:A:h}/lib/fake-typing.zsh"
cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
source "$FAKE_TYPING"
case "$1" in
	list-panes)  print -r -- "w:%5"; print -r -- "%5"; print -r -- "%1" ;;
	has-session) exit 0 ;;
	display-message)
		case "$*" in
			*'#S'*) print -r -- "mgr" ;;
			*@apex_wake_mode*) ;;
			*)      print -r -- "${PANE_CMD:-node}" ;;
		esac ;;
	show-option)
		case "$*" in
			*@apex_native_delivery*) print -r -- "${NATIVE_PID:-}" ;;
			*@apex_waiter*)          print -r -- "${WAITER_PID:-}" ;;
			*@opencode_session*)     print -r -- "${CHAT-ses_1}" ;;
			*@apex_session*)         print -r -- mgr ;;
			*"-t %5 "*@apex_role*)   print -r -- worker ;;
			*@apex_role*)            print -r -- manager ;;
			*@agent_pane*)           print -r -- "%1" ;;
			*@agent_working*)        print -r -- "${WORKING:-}" ;;
		esac ;;
	send-keys)   shift; print -r -- "$*" >> "$KEYS_LOG" ;;
	capture-pane) print -r -- '│ >        │' ;;
esac
exit 0
STUB
chmod +x "$BIN/tmux"
# A stub opencode: whatever is run through it is visible rather than executed.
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
# The id a loaded opencode plugin names is that of an opencode process (issue #190).
ln -s "$(whence -p zsh)" "$TMPROOT/opencode"
"$TMPROOT/opencode" -fc 'zmodload zsh/zselect; zselect -t 30000; true' &
oc_pid=$!
export NATIVE_PID=$oc_pid
# Something in the background may still be about to log.
run_log() { sleep 0.3; cat "$RUN_LOG" }

reset opencode
out=$(_cmd_send "$M" "fix the tests" 2>&1)
eq "an advertising opencode member gets the message in its inbox" "[apex from:mgr] fix the tests" "$(jq -r .text "$INBOX")"
eq "…never typed" "" "$(keys)"
eq "…and never sent through opencode run" "" "$(run_log)"
contains "…and the channel is the inbox" "inbox: opencode" "$out"

# Its plugin leaves the inbox unread while the pane has no conversation of its own.
reset opencode
out=$(CHAT= _cmd_send "$M" "hello" 2>&1)
contains "send says that it is not delivered to a pane without a conversation" "NOT DELIVERED: the opencode there has no conversation of its own" "$out"
contains "…and that it is not to be repeated" "do not send it again" "$out"
eq "…as it is stored" "[apex from:mgr] hello" "$(jq -r .text "$INBOX")"

# Its plugin is not loaded. Typed text could answer a permission dialog there, and
# `opencode run` is not for a conversation that a TUI has open.
reset opencode
rc=0; out=$(unsetopt err_return; NATIVE_PID= _cmd_send "$M" "hello" 2>&1) || rc=$?
(( rc )) && ok "send to an opencode member whose plugin is not loaded fails" || bad "send to an opencode member whose plugin is not loaded fails" "$out"
contains "…and says so" "has not loaded tmux-delta's plugin" "$out"
contains "…and that nothing arrived" "nothing was typed" "$out"
[[ ! -e $INBOX ]] && ok "…and gets no inbox" || bad "…and gets no inbox" "inbox exists"
eq "…and is not typed into" "" "$(keys)"
eq "…and nothing goes through opencode run" "" "$(run_log)"
rc=0; NATIVE_PID= _pair_relay "$MGR" "$M" "PAIRED REVIEW round 1" >/dev/null 2>&1 || rc=$?
(( rc )) && ok "…and a pair relay does not count as delivered" || bad "…and a pair relay does not count as delivered" "rc=0"
contains "…with the same reason" "has not loaded tmux-delta's plugin" "$_PAIR_RELAY_WHY"

# An id that is another process's by now, where tmux calls the pane something else:
# the member's record says that it is opencode's.
reset opencode
rc=0; out=$(unsetopt err_return; NATIVE_PID=$$ PANE_CMD=node _cmd_send "$M" "hello" 2>&1) || rc=$?
(( rc )) && ok "send does not take a reused process id for a plugin" || bad "send does not take a reused process id for a plugin" "$out"
contains "…and says that it is not loaded" "has not loaded tmux-delta's plugin" "$out"
[[ ! -e $INBOX ]] && ok "…and stores nothing that nobody would read" || bad "…and stores nothing that nobody would read" "inbox exists"

reset opencode
rc=0; NATIVE_PID= PANE_CMD=zsh _deliver "$M" mgr "hello" 2>/dev/null || rc=$?
eq "one whose opencode has exited is reported as that" 3 "$rc"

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

# Ended here: a later `wait` would sit until it is gone.
kill $oc_pid
export NATIVE_PID=$$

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

# ── a read position that cannot be saved (issue #121) ────────────────
print "\ncheck, when the read position cannot be saved"

# try <args…> — run check; its output is in $out, its stderr in $err, status in $rc.
try() {
	rc=0
	out=$(_cmd_check "$@" 2>"$TMPROOT/err") || rc=$?
	err=$(<"$TMPROOT/err")
}
pending() { "$SCRIPTS/tmux-apex.sh" pending "$@" 2>/dev/null }
status_json() { "$SCRIPTS/tmux-apex.sh" status --json 2>/dev/null | jq -c '.members[0].inbox_held' }

reset claude
_deliver "$M" mgr "first"
chmod 500 "${INBOX:h}"
for i in 1 2 3; do
	try "$M"
	eq "call $i hands nothing over" "" "$out"
	eq "…and exits 1" 1 "$rc"
done
contains "with the reason" "cannot save the read position" "$err"
eq "one event for the episode" 1 "$(grep -c '"inbox-stuck"' "$(apex_events_file "$MGR")")"
eq "--peek still shows it" "[apex from:mgr] first" "$(_cmd_check --peek "$M")"
eq "status counts what is held back" 1 "$(status_json)"
contains "…and says so" "Messages held back" "$("$SCRIPTS/tmux-apex.sh" status 2>/dev/null)"
contains "the manager's watcher has something to deliver" "w:%5#1s" "$("$SCRIPTS/tmux-apex.sh" _pending-sig "$MGR")"
contains "pending says so" "Messages to it are held back" "$(pending --mark-delivered)"
eq "…once" "" "$(pending --mark-delivered)"
chmod 700 "${INBOX:h}"
try "$M"
eq "once it can be saved the message arrives" "[apex from:mgr] first" "$out"
try "$M"
eq "…once" "" "$out"
eq "…and the record is clear again" null "$(jq -c .inbox_stuck "$(apex_member_file "$MGR" "$M")")"
eq "…as is status" null "$(status_json)"

# A full disk: files can be made, and nothing can be written to them.
if [[ -c /dev/full ]]; then
	reset claude
	_deliver "$M" mgr "first"
	mktemp() { ln -sf /dev/full "$TMPROOT/full"; print -r -- "$TMPROOT/full" }
	for i in 1 2; do
		try "$M"
		eq "on a full disk, call $i hands nothing over" "" "$out"
		eq "…and exits 1" 1 "$rc"
	done
	unfunction mktemp
	try "$M"
	eq "with room again the message arrives" "[apex from:mgr] first" "$out"
fi

# The position file cannot be replaced.
reset claude
_deliver "$M" mgr "first"
mv() { return 1 }
try "$M"
unfunction mv
eq "with a position that cannot be replaced, nothing is handed over" "" "$out"
eq "…and it exits 1" 1 "$rc"
try "$M"
eq "…and arrives when it can be" "[apex from:mgr] first" "$out"

# The disk fills between the two saves: one repeat, then nothing.
reset claude
_deliver "$M" mgr "first"
typeset -i moves=0
mv() { (( ++moves == 1 )) && command mv "$@" }
try "$M"
eq "when only the new position cannot be saved, the message is handed over" "[apex from:mgr] first" "$out"
eq "…and check exits 1" 1 "$rc"
mv() { return 1 }
try "$M"
eq "…and not again while saving fails" "" "$out"
unfunction mv
try "$M"
eq "…then once more" "[apex from:mgr] first" "$out"
try "$M"
eq "…and no more" "" "$out"

# A lock file this user cannot write, as with another owner (issue #134).
if (( EUID )); then
	reset claude
	_deliver "$M" mgr "first"
	: >> "$INBOX.lock"; chmod 400 "$INBOX.lock"
	try --peek "$M"
	eq "a peek at an inbox that cannot be locked records nothing" null \
		"$(jq -c .inbox_stuck "$(apex_member_file "$MGR" "$M")")"
	try "$M"
	eq "an inbox that cannot be locked hands nothing over" "" "$out"
	eq "…and exits 1" 1 "$rc"
	contains "…the manager is told" "Messages to it are held back" "$(pending --mark-delivered)"
	eq "…and status counts it" 1 "$(status_json)"
	chmod 600 "$INBOX.lock"
	try "$M"
	eq "…and it arrives once it can be locked" "[apex from:mgr] first" "$out"
	eq "…with the record clear" null "$(jq -c .inbox_stuck "$(apex_member_file "$MGR" "$M")")"
	chmod 400 "$INBOX.lock"
	try "$M"
	eq "with nothing unread, a lock that cannot be written holds nothing back" null \
		"$(jq -c .inbox_stuck "$(apex_member_file "$MGR" "$M")")"
	chmod 600 "$INBOX.lock"
fi

# ── printing that fails (issue #144) ─────────────────────────────────
print "\ncheck, when printing fails"

stuck() { jq -c '.inbox_stuck != null' "$(apex_member_file "$MGR" "$M")" }
# unread_after <label> <args of check> — after a failed check, $rc holds its
# status: the message is unread, on record, and arrives with the next one.
unread_after() {
	eq "$1: check exits 1" 1 "$rc"
	eq "…it is on record" true "$(stuck)"
	eq "…status counts it" 1 "$(status_json)"
	contains "…the manager is told" "Messages to it are held back" "$(pending --mark-delivered)"
	try "$M"
	eq "…and the next check has it" "[apex from:mgr] first" "$out"
	eq "…with the record clear" false "$(stuck)"
}

for mode in "" --json; do
	if [[ -c /dev/full ]]; then
		reset claude
		_deliver "$M" mgr "first"
		rc=0; "$SCRIPTS/tmux-apex.sh" check $mode "$M" >/dev/full 2>&1 || rc=$?
		unread_after "output to a full device ${mode:-plain}"
	fi

	# jq fails only where check renders the messages.
	reset claude
	_deliver "$M" mgr "first"
	jq() { [[ $1 == -nRr ]] && { print -r -- partial; return 2 }; command jq "$@" }
	try $mode "$M"
	unfunction jq
	eq "nothing half printed goes out ${mode:-plain}" "" "$out"
	unread_after "a failing jq ${mode:-plain}"

	reset claude
	_deliver "$M" mgr "first"
	jq() { [[ $1 == -nRr ]] && { kill -KILL $sysparams[pid] }; command jq "$@" }
	try $mode "$M"
	unfunction jq
	unread_after "a killed jq ${mode:-plain}"
done

# A reader that has gone: the write fails, rather than the signal ending check.
reset claude
_deliver "$M" mgr "first"
rc=$( { sleep 0.5; r=0; "$SCRIPTS/tmux-apex.sh" check "$M" 2>/dev/null || r=$?; print -r -- $r >"$TMPROOT/rc" } | true; <"$TMPROOT/rc" )
unread_after "a closed pipe"

reset claude
_deliver "$M" mgr "first"
rc=0; "$SCRIPTS/tmux-apex.sh" check --peek "$M" >/dev/full 2>&1 || rc=$?
eq "a peek that cannot be printed exits 1" 1 "$rc"
eq "…and records nothing" false "$(stuck)"

# The script itself, so that nothing but its own handling is at work.
script() {
	rc=0
	out=$("$SCRIPTS/tmux-apex.sh" check "$@" 2>/dev/null) || rc=$?
}
if (( EUID )); then
	reset claude
	_deliver "$M" mgr "first"
	chmod 000 "$INBOX"
	script "$M"
	eq "an inbox that cannot be read hands nothing over" "" "$out"
	eq "…and exits 1" 1 "$rc"
	eq "…and is on record" true "$(stuck)"
	contains "…the manager is told" "Messages to it are held back" "$(pending --mark-delivered)"
	chmod 600 "$INBOX"
	script "$M"
	eq "…with everything still unread" "[apex from:mgr] first" "$out"
fi

# zsh keeps here-strings in files under TMPPREFIX, and goes on when one cannot
# be written: nothing here may depend on that.
reset claude
_deliver "$M" mgr "first"
TMPPREFIX=/nonexistent/zsh script "$M"
eq "without room for a here-string the message still arrives" "[apex from:mgr] first" "$out"
eq "…and exits 0" 0 "$rc"

reset claude
mkdir -p "${INBOX:h}"; : > "$INBOX"
script "$M"
eq "an empty inbox prints nothing and succeeds" "0:" "$rc:$out"
[[ ! -e $INBOX.handled ]] && ok "…and marks nothing" || bad "…and marks nothing" "$(<"$INBOX.handled")"

# Every line counts once: a broken one, an empty one and one without a newline.
reset claude
mkdir -p "${INBOX:h}"
printf '%s\n' '{"text":"a"}' 'brok' '' > "$INBOX"
printf '%s' '{"text":"last"}' >> "$INBOX"
script "$M"
broken='[apex] inbox line 2 is broken, so a message may be missing or cut. Do not act on what it says; ask its sender to repeat it. It begins: brok'
eq "a broken line is reported, an empty one passed over, an unended one read" \
	$'a\n'"$broken"$'\nlast' "$out"
eq "…and all are counted" 4 "$(<"$INBOX.handled")"
script "$M"
eq "…so none comes again" "0:" "$rc:$out"
print >> "$INBOX"
_deliver "$M" mgr "next"
script --json "$M"
eq "the next one has its own line number" 5 "$(print -r -- "$out" | jq -r .line)"

# Nothing is unread: a failure has nothing to report.
jq() { [[ $1 == -nRr ]] && return 2; command jq "$@" }
try "$M"
unfunction jq
eq "a failing jq with nothing unread exits 1" 1 "$rc"
eq "…and records nothing" false "$(stuck)"

# Large backlogs: memory must grow with their size, not with size times lines.
# Only ever run under a limit. Where memory cannot be limited, as on macOS,
# they are skipped.
limited() {
	rc=0
	( ulimit -v 600000; "$SCRIPTS/tmux-apex.sh" check "$@" "$M" >/dev/null 2>&1 ) || rc=$?
}
if (ulimit -v 600000) 2>/dev/null; then
	reset claude
	mkdir -p "${INBOX:h}"
	jq -nc 'range(2000) | {at:1, from:"mgr", text:("x" * 1000)}' > "$INBOX"
	limited --json
	eq "a backlog of many messages is handed over within a memory limit" 0 "$rc"
	eq "…and marked" 2000 "$(cat "$INBOX.handled" 2>/dev/null)"

	reset claude
	mkdir -p "${INBOX:h}"
	jq -nc 'range(5) | {at:1, from:"mgr", text:(("x" * 79 + "\n") * 1250)}' > "$INBOX"
	limited --peek
	eq "so are a few long texts with many line breaks" 0 "$rc"

	reset claude
	mkdir -p "${INBOX:h}"
	jq -nr '"{\"text\":\"" + ("a" * 150000)' > "$INBOX"
	rc=0
	out=$(ulimit -v 600000; "$SCRIPTS/tmux-apex.sh" check "$M" 2>/dev/null) || rc=$?
	eq "a long broken line is reported" "0:1" "$rc:$(cat "$INBOX.handled" 2>/dev/null)"
	eq "…quoting its first 300 characters" '{"text":"'"${(l:291::a:)}" "${out##*It begins: }"
fi

# A hangup after the position is saved: not 1, which would say unread.
reset claude
_deliver "$M" mgr "first"
mkdir -p "$TMPROOT/hup"
print -r -- "#!/bin/sh
'$(whence -p mv)' \"\$@\" || exit
# The second save is the one that marks.
echo >> '$TMPROOT/hup/saves'
[ \$(wc -l < '$TMPROOT/hup/saves') -ne 2 ] || kill -HUP \$PPID" > "$TMPROOT/hup/mv"
chmod +x "$TMPROOT/hup/mv"
PATH="$TMPROOT/hup:$PATH" script "$M"
eq "a hangup after marking exits above 128" 129 "$rc"
eq "…having printed" "[apex from:mgr] first" "$out"
eq "…and marked" 1 "$(<"$INBOX.handled")"


# What a full disk can leave of a line. It must not hold the others back.
reset claude
_deliver "$M" mgr "first"
print -r -- '{"at":1,"from":"mgr","te' >> "$INBOX"
_deliver "$M" mgr "second"
try "$M"
eq "a broken line is reported, and the rest arrive" '[apex from:mgr] first
[apex] inbox line 2 is broken, so a message may be missing or cut. Do not act on what it says; ask its sender to repeat it. It begins: {"at":1,"from":"mgr","te
[apex from:mgr] second' "$out"
eq "…and exits 0" 0 "$rc"
try "$M"
eq "…and it is reported once" "" "$out"

# Cut in the middle of a character, as a write to a full disk can be.
reset
_deliver "$M" mgr "ünï"
head -c $(( $(grep -b -o 'ü' "$INBOX" | cut -d: -f1) + 1 )) "$INBOX" > "$TMPROOT/cut"
cat "$TMPROOT/cut" > "$INBOX"
_deliver "$M" mgr "second"
_deliver "$M" mgr "third"
try "$M"
eq "the messages after one cut in a character arrive" $'[apex from:mgr] second\n[apex from:mgr] third' \
	"${out#*$'\n'}"

odd=$'-n "q" \'s\' \\n \\\\ $(x) `y` %s *\ttab\r\nünï 🙂 [apex] end'
reset
_deliver "$M" mgr "$odd"
try "$M"
eq "odd text arrives unchanged" "[apex from:mgr] $odd" "$out"

# A broken line ends in whatever the disk left of it.
reset
mkdir -p "${INBOX:h}"
printf '{"te\033[2J\r\0\303\n' > "$INBOX"
try "$M"
eq "a broken line's control characters are not passed on" 'It begins: {"te?[2J??' \
	"It begins: ${${out##*It begins: }%?}"

reset
mkdir -p "${INBOX:h}"
printf '\n\n' > "$INBOX"
rc=0
_cmd_check "$M" > "$TMPROOT/out" || rc=$?
eq "an inbox of empty lines prints nothing at all" "0:0" "$rc:$(wc -c < "$TMPROOT/out" | tr -d ' ')"
eq "…and they are marked" 2 "$(<"$INBOX.handled")"

# A sender without the lock, and a member that moves as it looks at the end of
# the inbox.
reset
mkdir -p "${INBOX:h}"
print -r -- '{"text":"old"}' > "$INBOX"
rc=0
(
	functions -c _inbox_take _real_take
	_inbox_take() { _real_take "$@"; apex_lock_release "$_INBOX.lock"; return 1 }
	tail() {
		[[ -f $INBOX ]] || { command tail "$@"; return }
		mv "$(apex_member_file "$MGR" "$M")" "$(apex_member_file "$MGR" 'w:%6')"
		mkdir -p "$(apex_dir "$MGR")/moved"
		print -r -- 'w:%6' > "$(apex_moved_file "$MGR" "$M")"
		rm -f "$INBOX"
		return 1
	}
	_inbox_put "$MGR" "$M" mgr "moved meanwhile"
) || rc=$?
eq "a member that moves then does not make the sender give up" "0:moved meanwhile" \
	"$rc:$(jq -r .text "$(apex_inbox_file "$MGR" 'w:%6')" 2>/dev/null)"

# --json is what the integrations read: for them it has to be a message.
reset
mkdir -p "${INBOX:h}"
print -r -- '[1]' > "$INBOX"
try --json "$M"
eq "a line that is no object is a message to --json too" $'apex\t1\t[apex] inbox line 1 is broken, so a message may be missing or cut. Do not act on what it says; ask its sender to repeat it. It begins: [1]' \
	"$(print -r -- "$out" | jq -r '[.from, .line, .text] | @tsv')"

# Cut off by a full disk: no newline for the next message to start after.
reset
mkdir -p "${INBOX:h}"
printf '%s' '{"at":1,"from":"mgr","te' > "$INBOX"
_deliver "$M" mgr "next"
eq "a line without its newline does not swallow the next message" "[apex from:mgr] next" \
	"$(jq -Rr 'fromjson? | .text' "$INBOX")"
eq "…which has a line of its own, with none between" 2 "$(wc -l < "$INBOX" | tr -d ' ')"

# One that `check` has already counted: the next message must still be unread.
reset
mkdir -p "${INBOX:h}"
printf '%s' '{"at":1,"from":"mgr","te' > "$INBOX"
try "$M"
_deliver "$M" mgr "next"
try "$M"
eq "…also when it was read before that message came" "[apex from:mgr] next" "$out"

reset
mkdir -p "${INBOX:h}"
printf '%s' '{"at":1,"from":"mgr","te' > "$INBOX"
for i in {1..8}; do
	_inbox_put "$MGR" "$M" mgr "at once $i" &
done
wait
eq "senders at the same time each get a line of their own" "{1..8}" \
	"{$(jq -Rr 'fromjson? | .text | ltrimstr("at once ")' "$INBOX" | sort -n | sed -n '1p;$p' | paste -sd. - | sed 's/\./../')}"
eq "…after the cut one, with no empty line" "9 0" \
	"$(wc -l < "$INBOX" | tr -d ' ') $(grep -c '^$' "$INBOX" || true)"

# The lock directory of a zsh without zsh/system may be gone at release.
reset claude
_deliver "$M" mgr "first"
rc=0
( apex_lock_release() { return 1 }; _cmd_check "$M" >/dev/null ) || rc=$?
eq "a release that fails does not turn a marked message into exit 1" 0 "$rc"
eq "…and it is marked" 1 "$(cat "$INBOX.handled")"

# A lock that is only busy is not a stuck inbox.
reset claude
_deliver "$M" mgr "first"
apex_lock_acquire "$INBOX.lock"
APEX_LOCK_WAIT=1 "$SCRIPTS/tmux-apex.sh" check "$M" >/dev/null 2>&1 || true
apex_lock_release "$INBOX.lock"
eq "a busy lock records nothing" null "$(jq -c .inbox_stuck "$(apex_member_file "$MGR" "$M")")"

print "\npending, with a stuck inbox (issue #121)"

# A prompt approved since: corrected, whether or not the inbox is stuck.
reset claude
apex_member_merge "$MGR" "$M" '{"seq":2,"status":"attention","inbox_stuck":77,"inbox_stuck_pinged":77}'
export WORKING=1
eq "an approved prompt is not reported for a stuck member" "" "$(pending --mark-delivered)"
eq "…whose status is corrected" working "$(apex_member_get "$MGR" "$M" status)"
reset claude
apex_member_merge "$MGR" "$M" '{"seq":2,"status":"attention","inbox_stuck":77}'
out=$(pending --mark-delivered)
contains "a stuck inbox not yet reported still is" "Messages to it are held back" "$out"
contains "…as working" "status=working " "$out"
eq "…with the status corrected" working "$(apex_member_get "$MGR" "$M" status)"
eq "…once" "" "$(pending --mark-delivered)"
unset WORKING

reset claude
apex_member_merge "$MGR" "$M" "{\"seq\":0,\"status\":\"starting\",\"spawned_at\":$(date +%s),\"inbox_stuck\":77}" 'del(.pinged_seq)'
contains "a starting member's stuck inbox is reported" "Messages to it are held back" "$(pending --mark-delivered)"
apex_member_merge "$MGR" "$M" '{"spawned_at":1}'
contains "…and later that it never took a turn" "never taken a turn" "$(pending --mark-delivered)"
eq "…once" "" "$(pending --mark-delivered)"

# `check` can clear inbox_stuck between pending reading it and marking it, which
# leaves the mark alone on the record.
reset claude
apex_member_merge "$MGR" "$M" '{"seq":0,"status":"starting","spawned_at":1,"inbox_stuck_pinged":77}' 'del(.pinged_seq)'
contains "a leftover mark does not hide that it never took a turn" "never taken a turn" "$(pending --mark-delivered)"
for i in 1 2 3; do
	eq "…which is said once (pull $i after)" "" "$(pending --mark-delivered)"
done
reset claude
apex_member_merge "$MGR" "$M" '{"seq":2,"status":"attention","inbox_stuck_pinged":77}'
export WORKING=1
eq "nor does it bring back an approved prompt" "" "$(pending --mark-delivered)"
unset WORKING

# The mark is not written back for an episode that ended while pending was at it.
# The queue call comes between reading the records and marking them.
reset claude
apex_member_merge "$MGR" "$M" '{"seq":2,"inbox_stuck":77}'
(
	setopt no_err_return
	_require_manager() { print -r -- "$MGR" }
	_codex_queue() { apex_member_merge "$MGR" "$M" '{}' 'del(.inbox_stuck, .inbox_stuck_pinged)' }
	_cmd_pending --mark-delivered --codex-thread=t
) >/dev/null 2>&1
eq "no mark is left for an episode that is over" '[null,2]' \
	"$(jq -c '[.inbox_stuck_pinged, .pinged_seq]' "$(apex_member_file "$MGR" "$M")")"

print "\npending, when a member is reaped half way (issue #134)"

reset claude
apex_member_merge "$MGR" "$M" '{"seq":2}'
rc=0
(
	setopt no_err_return
	_require_manager() { print -r -- "$MGR" }
	# Reaped between the look at what is reportable and the test write.
	apex_member_merge_existing() { rm -f "$(apex_member_file "$1" "$2")"; return 1 }
	_cmd_pending --mark-delivered
) >"$TMPROOT/out" 2>"$TMPROOT/err" || rc=$?
eq "a reaped record is not an event held back" "" "$(<"$TMPROOT/err")"
eq "…nor reported" "" "$(<"$TMPROOT/out")"
eq "…and pending succeeds" 0 "$rc"

print "\npending, when a delivery cannot be marked"

reset claude
apex_member_merge "$MGR" "$M" '{"seq":2}'
chmod 500 "$(apex_members_dir "$MGR")"
for i in 1 2 3; do
	rc=0; out=$(pending --mark-delivered) || rc=$?
	eq "call $i hands nothing over" "" "$out"
	eq "…and exits 74" 74 "$rc"
done
contains "a plain look still shows it" "session=w:%5" "$(pending)"
notify() { "$SCRIPTS/apex-manager-notify.sh" "$@" </dev/null 2>/dev/null }
contains "a turn the human opens is told" "events are held back" "$(TMUX=x notify prompt)"
eq "no other delivery point says anything" "" "$(TMUX=x notify stop)$(TMUX=x notify poll)"
chmod 700 "$(apex_members_dir "$MGR")"
contains "once it can be marked the event arrives" "session=w:%5" "$(pending --mark-delivered)"
eq "…once" "" "$(pending --mark-delivered)"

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
