#!/usr/bin/env zsh
# Tests for the fast automatic ping poller: scripts/tmux-apex.sh's
# _apex_pending_sig and _apex_watch_tick (issue #14).
#
# A tick is a pure function of three things — the member state files, what
# `tmux capture-pane` reports for the manager's input box, and the watcher's
# own saved state — so a fake tmux on PATH and a temp $APEX_ROOT are enough.
# No live agent, no real pane, no daemon: the loop is one `sleep` around
# _apex_watch_tick, and the tick is what all the decisions live in.
#
# Run: tests/apex-watch.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
export FAKE_TYPING="${0:A:h}/lib/fake-typing.zsh"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-watch-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }
lacks() { if [[ $3 != *$2* ]]; then ok "$1"; else bad "$1" "expected NOT to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi }

# ── fake tmux ────────────────────────────────────────────────────────
# Renders the manager's pane from $PANE_FILE and logs send-keys. The box
# drains on Enter (a well-behaved TUI); the send path's misbehaving-TUI cases
# are already covered by tests/apex-send.test.sh and are not re-tested here.
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
source "$FAKE_TYPING"
case "$1" in
	capture-pane) cat "$PANE_FILE" ;;
	list-panes)
		# The member-liveness probe asks for session:pane. w:%7 is running.
		case "$*" in
			*session_name*) printf '%s\n' 'w:%7' ;;
			*)              printf '%s\n' "$MGR_PANE" ;;
		esac ;;
	list-clients) [ -n "${CLIENT_ACTIVITY:-}" ] && printf '%s\n' "client-0" ;;
	has-session)  exit 0 ;;
	display-message)
		case "$*" in
			*client_activity*) printf '%s\n' "$CLIENT_ACTIVITY" ;;
			# Which pane the client is looking at — $CLIENT_PANE lets a test put
			# it on a sibling pane rather than the manager's.
			*pane_id*)         printf '%s\n' "${CLIENT_PANE:-$MGR_PANE}" ;;
			*)                 printf '%s\n' "${PANE_CMD:-node}" ;;
		esac ;;
	show-option)
		# Only the in-process advertisement (issue #78) ever answers.
		case "$*" in
			*@apex_native_delivery*) printf '%s\n' "${NATIVE_PID:-}" ;;
			*)                       printf '%s\n' "" ;;
		esac ;;
	send-keys)
		shift; args="$*"
		printf '%s\n' "$args" >> "$KEYS_LOG"
		case "$args" in
			*"-l -- "*) printf '\xe2\x94\x82 > %s   \xe2\x94\x82\n' "${args#*-l -- }" > "$PANE_FILE" ;;
			*Enter*)    printf '%s\n' "$EMPTY_BOX" > "$PANE_FILE" ;;
			*C-u*)      printf '%s\n' "$EMPTY_BOX" > "$PANE_FILE" ;;
		esac ;;
esac
exit 0
STUB
chmod +x "$BIN/tmux"
export PATH="$BIN:$PATH"
export PANE_FILE="$TMPROOT/pane" KEYS_LOG="$TMPROOT/keys" MGR_PANE='%1'
export PANE_CMD=node CLIENT_ACTIVITY="" CLIENT_PANE=""
export EMPTY_BOX='│ >                                    │'
export XDG_CACHE_HOME="$TMPROOT/cache"

source "$SCRIPTS/tmux-apex.sh" >/dev/null 2>&1

MGR=fake-manager
# The manager is a bare session name, so _agent_pane reads @agent_pane off it;
# the stub answers every show-option with "", so point it at the pane directly.
_agent_pane() { print -r -- "$MGR_PANE" }

member() {  # member <id> <status> <seq> <pinged_seq> [pair_message]
	apex_init_dirs "$MGR"
	jq -nc --arg st "$2" --argjson seq "$3" --argjson p "$4" --arg pm "${5-}" \
		'{status:$st, seq:$seq, pinged_seq:$p, pair_message:$pm}' \
		> "$(apex_member_file "$MGR" "$1")"
}
reset() {
	rm -rf "$(apex_dir "$MGR")"; apex_init_dirs "$MGR"
	print -r -- "$EMPTY_BOX" > "$PANE_FILE"; : > "$KEYS_LOG"
}
keys() { cat "$KEYS_LOG" 2>/dev/null }
tick() { _apex_watch_tick "$MGR" 2>/dev/null }

# ── the cheap gate ───────────────────────────────────────────────────
# The whole reason a 1s cadence is affordable is that this predicate touches
# nothing but the state files. If it ever grows a git or gh call the tick cost
# stops being negligible, so it is tested directly and separately.
print "_apex_pending_sig"

reset
eq "no members reports nothing" "" "$(_apex_pending_sig "$MGR")"

member 'w:%7' idle 3 -1
eq "an undelivered idle member is reported" "w:%7#3" "$(_apex_pending_sig "$MGR")"

member 'w:%7' idle 3 3
eq "already-delivered member is not reported" "" "$(_apex_pending_sig "$MGR")"

member 'w:%7' working 4 3
eq "a member mid-turn is not reported" "" "$(_apex_pending_sig "$MGR")"

member 'w:%7' starting 4 3
eq "a starting member is not reported" "" "$(_apex_pending_sig "$MGR")"

member 'w:%7' attention 5 3
eq "attention is reported like idle" "w:%7#5" "$(_apex_pending_sig "$MGR")"

# Keyed on seq, not session: settle → ping → wake → settle again is a second
# event to deliver, and keying on the session alone would eat it.
member 'w:%7' idle 6 5
eq "the sequence number is part of the fingerprint" "w:%7#6" "$(_apex_pending_sig "$MGR")"

reset
member 'b:%9' attention 1 -1
member 'a:%8' idle 2 -1
eq "several members are reported in a stable order" "a:%8#2,b:%9#1" "$(_apex_pending_sig "$MGR")"

# `pending` reports a pair escalation on its own merit rather than through the
# `status` it forces, so a terminal "READY FOR HUMAN REVIEW" can arrive while
# the member reads as working. The gate has to agree, or the poller stays quiet
# through exactly the handoff that most wants a human.
reset
member 'w:%7' working 4 3 'READY FOR HUMAN REVIEW'
eq "a pair escalation is reported even mid-turn" "w:%7#4!" "$(_apex_pending_sig "$MGR")"

# The `!` is not decoration: without it a pair message landing on a member that
# was already reported idle at the same seq would fingerprint identically, and
# the debounce would swallow the escalation as a duplicate.
member 'w:%7' idle 4 3
eq "the escalation marker distinguishes the fingerprint" "w:%7#4" "$(_apex_pending_sig "$MGR")"

# ── the gate and `pending` must agree, exhaustively ──────────────────
# The invariant the watcher rests on: it nudges exactly when `pending` has
# something to say. Nothing used to assert that. The decision was written twice
# — here in jq, and in `_cmd_pending` in shell — and the two drifted, so the
# gate returned empty while `pending` reported READY FOR HUMAN REVIEW and the
# handoff was suppressed for as long as nobody looked (issue #23).
#
# `_cmd_pending` now shares this file's `reportable` definition, so the two
# cannot disagree about the predicate by construction. They still *enumerate*
# members differently — one jq over all files vs. one read per member — which
# is exactly the kind of difference a shared definition does not cover, so the
# agreement is asserted directly over every state either one distinguishes.
print "\npending and the gate agree"

# _cmd_pending reaches for the manager and for per-member git/PR facts; neither
# is what is under test here, and the stub tmux answers show-option with "".
_require_manager() { print -r -- "$MGR" }

pending_reports() {  # 1 if `pending` emits a line for w:%7, else 0
	[[ $(_cmd_pending 2>/dev/null) == *'session=w:%7'* ]] && print 1 || print 0
}
gate_reports() {     # 1 if the cheap gate fingerprints w:%7, else 0
	[[ $(_apex_pending_sig "$MGR" 2>/dev/null) == *'w:%7'* ]] && print 1 || print 0
}

typeset -a DISAGREE=()
typeset -i REPORTED=0 CHECKED=0
for st in idle attention working starting; do
	for seqs in '4 3' '4 4'; do
		for pm in '' 'READY FOR HUMAN REVIEW'; do
			reset
			member 'w:%7' "$st" ${=seqs} "$pm"
			p=$(pending_reports); g=$(gate_reports)
			(( CHECKED += 1 ))
			(( REPORTED += p ))
			[[ $p == "$g" ]] || DISAGREE+=("status=$st seq/pinged='$seqs' pair_message='${pm:-<none>}': pending=$p gate=$g")
		done
	done
done

eq "every member state agrees between pending and the gate" "" "${(j:; :)DISAGREE}"
# Both answering "no" everywhere would satisfy the agreement check while
# asserting nothing, so pin that the matrix actually exercises both answers.
eq "…over all 16 states"          16 "$CHECKED"
eq "…and some of them do report"   6 "$REPORTED"

# Still one-shot. seq is the delivery ledger for escalations too, so a message
# left in the record after delivery must not re-report forever.
member 'w:%7' working 4 4 'READY FOR HUMAN REVIEW'
eq "a delivered escalation is not re-reported" "" "$(_apex_pending_sig "$MGR")"

member 'w:%7' working 4 3 ''
eq "an empty pair message is not an escalation" "" "$(_apex_pending_sig "$MGR")"

# ── a member that never took its first turn (issue #42) ──────────────
# `starting` is written at registration and only ever moved off by the
# member's own hooks, so an agent whose launch failed — or that came back
# from `recover` and is sitting at an empty prompt — holds `starting` with
# seq 0 for the life of the pane. Every reporting path agreed it had nothing
# to say, and two workers sat like that for ~24h. Past APEX_STARTING_STALE
# that is a failure, not a state.
print "\nstale starting"

# member_started <id> <status> <seq> <pinged_seq> <age-seconds>
member_started() {
	apex_init_dirs "$MGR"
	jq -nc --arg st "$2" --argjson seq "$3" --argjson p "$4" \
		--argjson t "$(( $(date +%s) - $5 ))" \
		'{status:$st, seq:$seq, pinged_seq:$p, pair_message:"", spawned_at:$t}' \
		> "$(apex_member_file "$MGR" "$1")"
}

reset
member_started 'w:%7' starting 0 -1 5
eq "a member that just started is not reported" "" "$(_apex_pending_sig "$MGR")"

member_started 'w:%7' starting 0 -1 60
eq "…and is reported once it is stale" "w:%7#0" \
	"$(APEX_STARTING_STALE=30 _apex_pending_sig "$MGR")"

# The default is what an unconfigured manager actually gets, so pin the
# threshold itself rather than only the knob-overridden path. An age below a
# limit grows while the machine is busy, so it keeps 60s clear of it (issue
# #132); the number itself is pinned separately.
eq "the default starting threshold is 900s" 900 "$APEX_STARTING_STALE"
member_started 'w:%7' starting 0 -1 840
eq "the default threshold has not been reached at 840s" "" "$(_apex_pending_sig "$MGR")"
member_started 'w:%7' starting 0 -1 901
eq "…and has at 901s" "w:%7#0" "$(_apex_pending_sig "$MGR")"

# recover keeps the original spawned_at, so the new pane's clock is recovered_at.
apex_member_merge "$MGR" 'w:%7' "{\"recovered_at\":$(date +%s)}"
eq "a member just recovered is not a stalled start" "" "$(_apex_pending_sig "$MGR")"

# Gated on seq, not on status alone: a member that has run turns has a live
# agent, and whatever put it back at `starting` is a different problem than
# "it never started".
member_started 'w:%7' starting 4 3 5000
eq "a member that has taken turns is never a stalled start" "" \
	"$(_apex_pending_sig "$MGR")"

# Records predating spawned_at must read as healthy, not as stalled: the
# false positive sends the manager to poke a working member, and there is no
# way to tell a missing timestamp from an ancient one.
reset
member 'w:%7' starting 0 -1
eq "a record with no spawned_at is never stale" "" "$(_apex_pending_sig "$MGR")"

# One-shot, like every other reportable state — the manager is told, and then
# left to decide, not re-interrupted every second by a condition that by
# definition will not change on its own.
reset
member_started 'w:%7' starting 0 0 5000
eq "a delivered stalled start is not re-reported" "" "$(_apex_pending_sig "$MGR")"

# `pending` has to say something a manager can act on, and its usual line —
# read the facts, decide what to tell it — is the wrong reflex here: nothing
# has happened yet and the real question is whether the agent is running.
reset
member_started 'w:%7' starting 0 -1 5000
out=$(_cmd_pending 2>/dev/null)
contains "pending names the member"        "session=w:%7" "$out"
contains "…says it never took a turn"     "never taken a turn" "$out"
contains "…names the recover/empty-prompt cause" "waiting at an empty prompt" "$out"
contains "…and hands over the send to run" "send w:%7" "$out"
lacks "…and does not claim it is idle"    "status=idle" "$out"

# Same invariant as above, over the states this clause introduces: the cheap
# 1s gate and `pending` must not disagree, or the watcher stays quiet through
# exactly the stall it was added to surface.
typeset -a SDISAGREE=()
typeset -i SREPORTED=0 SCHECKED=0
for st in starting idle; do
	for seq in 0 4; do
		for age in 5 5000; do
			reset
			member_started 'w:%7' "$st" "$seq" -1 "$age"
			p=$(pending_reports); g=$(gate_reports)
			(( SCHECKED += 1 )) || true; (( SREPORTED += p )) || true
			[[ $p == "$g" ]] || SDISAGREE+=("status=$st seq=$seq age=${age}s: pending=$p gate=$g")
		done
	done
done
eq "pending and the gate agree on stalled starts" "" "${(j:; :)SDISAGREE}"
eq "…over all 8 states"           8 "$SCHECKED"
eq "…and some of them do report"  5 "$SREPORTED"

# The threshold is read out of the environment by the predicate itself, not
# passed in as a binding every reader has to remember — a reader that forgot
# would make jq exit non-zero, which reads as "nothing to report" on every
# path at once. Same argument for a garbage value: clamped inside the
# predicate, where no caller can skip it.
reset
member_started 'w:%7' starting 0 -1 5000
eq "a garbage threshold falls back to the default" "w:%7#0" \
	"$(APEX_STARTING_STALE=soon _apex_pending_sig "$MGR")"
member_started 'w:%7' starting 0 -1 5
eq "…the default, not zero" "" "$(APEX_STARTING_STALE=soon _apex_pending_sig "$MGR")"

member 'w:%7' idle 3 -1
eq "…and takes nothing else down with it" "w:%7#3" \
	"$(APEX_STARTING_STALE=soon _apex_pending_sig "$MGR")"

# The predicate's last resort is a literal rather than a third env lookup,
# because `stale_after` returning null would make `>= stale_after` true for
# every member — reporting healthy workers at the moment the default went
# missing, the one direction this check must not fail in.
member_started 'w:%7' starting 0 -1 5
eq "a missing default does not report every starting member" "" \
	"$(zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1
		unset APEX_STARTING_STALE _APEX_STARTING_STALE_DEFAULT
		_apex_pending_sig "'"$MGR"'"')"
member_started 'w:%7' starting 0 -1 5000
eq "…and still reports a genuinely stale one" "w:%7#0" \
	"$(zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1
		unset APEX_STARTING_STALE _APEX_STARTING_STALE_DEFAULT
		_apex_pending_sig "'"$MGR"'"')"

# That literal is a backstop, not a second configuration point. Pin the two
# together so a changed default cannot leave a stale copy behind — the drift
# this threshold was single-sourced to prevent.
# ── a member left waiting in `attention` (issue #63) ─────────────────
# The seven-hour case: `attention` is delivered once on its seq bump, and a
# member blocked at a dialog has no further transitions to make, so nothing
# reports it again. The condition most in need of reporting is the one that
# stops generating reports. Past the threshold, the silence is the event.
print "stalled attention"

member_attention() {
	# status/seq/pinged_seq/age, plus an optional already-escalated seq.
	apex_init_dirs "$MGR"
	jq -nc --argjson seq "$2" --argjson p "$3" \
		--argjson t "$(( $(date +%s) - $4 ))" \
		--argjson esc "${5:-null}" \
		'{status:"attention", seq:$seq, pinged_seq:$p, pair_message:"",
		  spawned_at:$t, updated_at:$t}
		 + (if $esc == null then {} else {attention_escalated_seq:$esc} end)' \
		> "$(apex_member_file "$MGR" "$1")"
}

reset
member_attention 'w:%7' 5 5 5
eq "a freshly delivered attention is not re-reported" "" "$(_apex_pending_sig "$MGR")"

eq "the default attention threshold is 900s" 900 "$APEX_ATTENTION_STALE"
member_attention 'w:%7' 5 5 901
eq "…but one still waiting past the threshold is" "w:%7#5" "$(_apex_pending_sig "$MGR")"

member_attention 'w:%7' 5 5 840
eq "the default threshold has not been reached at 840s" "" "$(_apex_pending_sig "$MGR")"

member_attention 'w:%7' 5 5 60
eq "…and the knob moves it" "w:%7#5" \
	"$(APEX_ATTENTION_STALE=30 _apex_pending_sig "$MGR")"

# pinged_seq cannot be the one-shot marker here: it already equals seq by the
# time the escalation fires, so advancing it marks nothing and the line would
# repeat on every pull. The escalation records the seq it fired on instead.
member_attention 'w:%7' 5 5 5000 5
eq "an escalated attention is not escalated twice" "" "$(_apex_pending_sig "$MGR")"

member_attention 'w:%7' 6 6 5000 5
eq "…but a later attention episode earns a fresh one" "w:%7#6" "$(_apex_pending_sig "$MGR")"

# A garbage threshold must not report the whole team at once — the same
# direction-of-failure argument as APEX_STARTING_STALE.
member_attention 'w:%7' 5 5 5
eq "a garbage attention threshold falls back to the default" "" \
	"$(APEX_ATTENTION_STALE=soon zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1
	   _apex_pending_sig "'"$MGR"'"' 2>/dev/null)"

# The 1s gate and `pending` must not disagree over the states this clause
# introduces either, or the watcher stays quiet through exactly the stall it
# was added to surface.
typeset -a ADISAGREE=()
typeset -i AREPORTED=0 ACHECKED=0
for seq in 5 6; do
	for pinged in 5 -1; do
		for age in 5 5000; do
			reset
			member_attention 'w:%7' "$seq" "$pinged" "$age" 5
			p=$(pending_reports); g=$(gate_reports)
			(( ACHECKED += 1 )) || true; (( AREPORTED += p )) || true
			[[ $p == "$g" ]] || ADISAGREE+=("seq=$seq pinged=$pinged age=${age}s: pending=$p gate=$g")
		done
	done
done
eq "pending and the gate agree on stalled attention" "" "${(j:; :)ADISAGREE}"
eq "…over all 8 states" 8 "$ACHECKED"
eq "…and some of them do report" 6 "$AREPORTED"

# The escalation line has to say the thing that makes it different from the
# first report: how long, and that nobody asked for it.
reset
member_attention 'w:%7' 5 5 5000
out=$(_cmd_pending 2>/dev/null)
contains "the escalation names the member"      "session=w:%7" "$out"
contains "…and says how long it has waited"     "has been waiting" "$out"
contains "…and says why it is raising itself"   "no further pings" "$out"

# Marking delivered has to actually stop it, and via the new field.
_cmd_pending --mark-delivered >/dev/null 2>&1
eq "delivery records the escalated seq" 5 \
	"$(apex_member_get "$MGR" 'w:%7' attention_escalated_seq)"
eq "…and the escalation does not repeat" "" "$(_apex_pending_sig "$MGR")"

# Scoped to the named def rather than to "the first literal in the string":
# there are two thresholds in the predicate now (starting, attention) and a
# whole-string match would silently pin whichever came first.
fallback_of() {
	print -r -- "$_APEX_REPORTABLE_JQ" \
		| awk -v want="def $1:" '$0 ~ want {inside=1} inside && match($0, /\/\/ [0-9]+;/) {print substr($0, RSTART+3, RLENGTH-4); exit}'
}
eq "the predicate's fallback matches the binding" "$_APEX_STARTING_STALE_DEFAULT" \
	"$(fallback_of stale_after)"
eq "the attention fallback matches its binding" "$_APEX_ATTENTION_STALE_DEFAULT" \
	"$(fallback_of attn_stale_after)"

# `tonumber?` screens non-numeric, not nonsense: it takes `15m` for the default
# without a word, and accepts `-5`, which makes the age comparison true for a
# member spawned a second ago. `<->` catches both, so the diagnostic runs at
# source time and the predicate clamp stays as the backstop.
warn=$(APEX_STARTING_STALE=15m zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh"' 2>&1 >/dev/null) || true
contains "a rejected threshold is reported"  "APEX_STARTING_STALE='15m'" "$warn"
contains "…and names the value used instead" "using 900" "$warn"
eq "…and the clamped value is what jq sees" 900 \
	"$(APEX_STARTING_STALE=15m zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1
		print -r -- "$APEX_STARTING_STALE"')"

# A negative is perfectly numeric, so only `<->` stops it reporting every
# starting member on the spot.
member_started 'w:%7' starting 0 -1 5
eq "a negative threshold does not report a fresh member" "" \
	"$(APEX_STARTING_STALE=-5 zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1
		_apex_pending_sig "'"$MGR"'"')"

# Set in the invoking shell without `export`, the knob would be invisible to
# jq while looking configured — a threshold that silently is not the one you
# set. The script exports it for exactly that reason.
member_started 'w:%7' starting 0 -1 60
eq "the knob reaches jq from a plain shell assignment" "w:%7#0" \
	"$(APEX_STARTING_STALE=30 zsh -c 'source "'"$SCRIPTS"'/tmux-apex.sh" >/dev/null 2>&1; _apex_pending_sig "'"$MGR"'"')"

# ── nudging ──────────────────────────────────────────────────────────
print "_apex_watch_tick"

reset
tick >/dev/null
eq "nothing pending sends nothing" "" "$(keys)"

reset
member 'w:%7' idle 3 -1
out=$(tick)
contains "a pending member nudges the manager" "nudged $MGR for: w:%7#3" "$out"
contains "the nudge is typed into the pane" "[apex] a member just changed state" "$(keys)"
contains "and submitted" "Enter" "$(keys)"
# A second `local` of a variable prints it in zsh.
lacks "…and the tick prints nothing else" "agent=" "$out"

# The nudge deliberately carries no event detail — the manager's own
# UserPromptSubmit hook attaches the real `pending` output as context, so
# duplicating it here would only risk the two disagreeing.
lacks "the nudge does not restate the event itself" "status=idle" "$(keys)"

# A manager whose extension takes delivery in-process (pi, issue #78) must
# never be typed into: the extension pulls `pending` itself.
reset
member 'w:%7' idle 3 -1
out=$(NATIVE_PID=$$ tick)
eq "a manager that advertises native delivery is not typed into" "" "$(keys)"
contains "…and the tick says why" "takes delivery in-process" "$out"
eq "…and nothing is consumed" "w:%7#3" "$(_apex_pending_sig "$MGR")"

# A crashed extension leaves the option behind; its pid is dead, so the
# manager falls back to the typed nudge rather than going deaf.
reset
member 'w:%7' idle 3 -1
sleep 30 & dead=$!; kill $dead; wait $dead 2>/dev/null || true
out=$(NATIVE_PID=$dead tick)
contains "a dead advertiser's manager is nudged as before" "[apex] a member just changed state" "$(keys)"

# The process that a loaded opencode plugin names is an opencode (issue #190).
ln -s "$(whence -p zsh)" "$TMPROOT/opencode"
"$TMPROOT/opencode" -fc 'zmodload zsh/zselect; zselect -t 12000; true' &
oc_pid=$!
reset
member 'w:%7' idle 3 -1
out=$(PANE_CMD=opencode NATIVE_PID=$$ tick)
eq "a recorded id that is another process's by now is not typed past" "" "$(keys)"
contains "…and is no loaded plugin" "has not loaded the plugin" "$out"

# npm installs opencode as `opencode2` too, and its binary is `opencode.exe`. Such a
# pane is opencode's also where apex has no agent on record (issue #190). The second
# one is on the allow list only when somebody put it there.
for name in opencode2 opencode.exe; do
	reset
	member 'w:%7' idle 3 -1
	out=$(PANE_CMD=$name NATIVE_PID=$oc_pid tick)
	contains "$name without a conversation is not called delivered" "has no conversation of its own" "$out"

	reset
	member 'w:%7' idle 3 -1
	functions -c _agent_cmds _agent_cmds_real
	_agent_cmds() { print -r -- "opencode opencode2 opencode.exe" }
	out=$(PANE_CMD=$name tick)
	functions -c _agent_cmds_real _agent_cmds; unfunction _agent_cmds_real
	eq "$name without the plugin is not typed into" "" "$(keys)"
	contains "…and the tick says why" "has not loaded the plugin" "$out"
done
kill $oc_pid

# ── not nudging twice for one event ───────────────────────────────────
# A nudge can sit queued behind a long manager turn. Re-sending every second
# until it lands would bury the manager in duplicates, so the same fingerprint
# is only re-sent after APEX_WATCH_RENUDGE.
print "debounce"

reset
member 'w:%7' idle 3 -1
tick >/dev/null
: > "$KEYS_LOG"
tick >/dev/null
eq "the same pending set is not re-sent immediately" "" "$(keys)"

APEX_WATCH_RENUDGE=0
tick >/dev/null
contains "but is re-sent once the re-nudge window passes" "-l -- " "$(keys)"
APEX_WATCH_RENUDGE=60

# A genuinely new event must get through the debounce.
reset
member 'w:%7' idle 3 -1
tick >/dev/null
: > "$KEYS_LOG"
member 'w:%7' idle 4 3
tick >/dev/null
contains "a new event nudges again straight away" "-l -- " "$(keys)"

# ── never clobbering live typing ──────────────────────────────────────
# This is the guard that makes writing into the manager's pane acceptable at
# all (issue #5). A human mid-draft moves the box; the agent's own ghost
# autosuggestion does not (issue #10) — so an unchanged box eventually loses
# its protection, otherwise ghost text would block delivery forever, which is
# the exact failure this command exists to fix.
print "input-box protection"

reset
member 'w:%7' idle 3 -1
print -r -- '│ > half a thought                     │' > "$PANE_FILE"
: > "$KEYS_LOG"
out=$(tick)
contains "unsent input defers the nudge" "deferring" "$out"
eq "and sends nothing" "" "$(keys)"

# Still typing: the box changed, so the grace window restarts.
print -r -- '│ > half a thought and more            │' > "$PANE_FILE"
: > "$KEYS_LOG"
tick >/dev/null
eq "a changing box keeps deferring" "" "$(keys)"

# Unchanged past the grace window: treat it as stale and deliver, clearing it.
APEX_WATCH_BOX_GRACE=0
: > "$KEYS_LOG"
tick >/dev/null
contains "a box unchanged past the grace window is cleared" "C-u" "$(keys)"
contains "and the nudge is delivered" "[apex] a member just changed state" "$(keys)"
APEX_WATCH_BOX_GRACE=15

# A resolved event must not leave its grace clock ticking — otherwise the next
# real event finds an "already waited long enough" box and clears a draft that
# has only just been typed.
reset
member 'w:%7' idle 3 -1
print -r -- '│ > a draft                            │' > "$PANE_FILE"
tick >/dev/null
member 'w:%7' idle 3 3          # delivered; nothing pending
tick >/dev/null
eq "settling clears the deferred-box clock" "0" "$(_apex_watch_state "$MGR" box_since)"

# ── only ever into an agent pane ──────────────────────────────────────
# Sending into a shell would execute the nudge as a command.
print "pane safety"

reset
member 'w:%7' idle 3 -1
PANE_CMD=zsh
: > "$KEYS_LOG"
out=$(tick)
contains "a non-agent pane is refused" "no agent pane" "$out"
eq "and nothing is typed into it" "" "$(keys)"
PANE_CMD=node

# ── surviving a damaged state file ───────────────────────────────────
# Every "" the state reader can return has to fail *closed*. Read as
# "never nudged" and "box first seen at the epoch", an unreadable state file
# turns the 1s daemon into a nudge per second, each one running
# _clear_pane_input over whatever the human is typing — the exact hazard the
# guards above exist to prevent. The old code did precisely that, and the
# suite missed it because it only ever exercised a healthy file.
print "damaged state file"

reset
member 'w:%7' idle 3 -1
tick >/dev/null                          # one legitimate nudge
: > "$KEYS_LOG"
print -r -- 'not json at all' > "$(_apex_watch_statefile "$MGR")"
repeat 5 { tick >/dev/null }
# The file is reset and that tick skipped, so the worst case is one duplicate
# nudge for an event already delivered — not one per tick, which is what an
# unguarded "" default produced (five ticks, five nudges).
n=$(grep -c -- '-l -- \[apex\]' "$KEYS_LOG" 2>/dev/null) || n=0
if (( n <= 1 )); then ok "garbage state costs at most one duplicate nudge, not one per tick"
else bad "garbage state costs at most one duplicate nudge, not one per tick" "nudges: $n"; fi

# ...and a save must repair the file rather than leaving it wedged: the old
# `cat` base meant one bad merge emptied it and every later save failed
# identically, with no recovery short of deleting it by hand.
_apex_watch_save "$MGR" '{"box":"","box_since":0}'
eq "a save over garbage restores parseable state" "0" "$(_apex_watch_state "$MGR" box_since)"

# A draft in the box must still be safe when the state file is unreadable.
reset
member 'w:%7' idle 3 -1
print -r -- '│ > a draft I am still writing         │' > "$PANE_FILE"
print -r -- 'not json at all' > "$(_apex_watch_statefile "$MGR")"
: > "$KEYS_LOG"
repeat 5 { tick >/dev/null }
lacks "an unreadable state file never clears a draft" "C-u" "$(keys)"

# ── one bad member file must not blind the rest ───────────────────────
# The cheap gate slurps every member file in one jq, and a slurp aborts on the
# first unparseable document. Returning "" for the whole set would leave a
# poller that reports itself healthy in `doctor` and `watch --status` and will
# never fire again, while `pending` keeps answering correctly.
print "malformed member file"

reset
member 'good:%8' idle 4 -1
print -r -- '{ truncated' > "$(apex_member_file "$MGR" 'bad:%9')"
eq "a corrupt member only loses itself" "good:%8#4" "$(_apex_pending_sig "$MGR" 2>/dev/null)"
contains "and the degradation is recorded" "watch-degraded" \
	"$(cat "$(apex_events_file "$MGR")" 2>/dev/null)"

# The fallback reads each file with a second copy of the predicate. It is the
# same jq definition spliced into a different call site, so it gets the same
# escalation case to keep the two from drifting apart unnoticed.
reset
member 'good:%8' working 4 3 'READY FOR HUMAN REVIEW'
print -r -- '{ truncated' > "$(apex_member_file "$MGR" 'bad:%9')"
eq "the fallback honours escalations too" "good:%8#4!" \
	"$(_apex_pending_sig "$MGR" 2>/dev/null)"

# The two paths are two serializations of the same answer, and the poller
# compares sigs as opaque strings — so a difference in *shape* alone is a
# changed fingerprint, i.e. a nudge typed into the manager's pane for a pending
# set that did not change. Pin them byte-identical over a multi-member set,
# which is the only case where joining can disagree.
reset
member 'a:%1' idle 2 -1
member 'b:%2' attention 1 -1
slurped=$(_apex_pending_sig "$MGR")
print -r -- '{ truncated' > "$(apex_member_file "$MGR" 'bad:%9')"
fallback=$(_apex_pending_sig "$MGR" 2>/dev/null)
eq "the slurped path joins on comma, sorted" "a:%1#2,b:%2#1" "$slurped"
eq "and the fallback serializes identically" "$slurped" "$fallback"

# ── a comma in a session name ────────────────────────────────────────
# tmux allows it (`tmux new-session -s a,b` succeeds), so the names cannot ride
# alongside the slurped documents on a comma — one name would split into two
# and misalign every name after it, attaching the wrong seq to the wrong
# member.
reset
member 'has,comma:%3' idle 9 -1
member 'plain:%4' idle 1 -1
eq "a comma in a session name does not misalign names" \
	"has,comma:%3#9,plain:%4#1" "$(_apex_pending_sig "$MGR")"

# ── client activity, not just a timer ────────────────────────────────
# The grace window is really asking "is a human present?". tmux answers it
# directly: client_activity moves only on client *input*, and ghost text is
# painted with none at all. So a present human keeps their draft while an
# unattended pane still expires on schedule.
print "client activity"

reset
member 'w:%7' idle 3 -1
print -r -- '│ > mid-sentence                       │' > "$PANE_FILE"
tick >/dev/null                          # records the box
# Backdated past the grace window, so that only the client input can defer, and
# 30s short of the 2 x grace cap on that.
_apex_watch_save "$MGR" "{\"box_since\":$(( $(date +%s) - 90 ))}"
export CLIENT_ACTIVITY=$(date +%s)
APEX_WATCH_BOX_GRACE=60
: > "$KEYS_LOG"
out=$(tick)
contains "recent client input keeps deferring" "deferring" "$out"
eq "and clears nothing" "" "$(keys)"

# Nobody attached: the timer is all there is, and it still fires.
export CLIENT_ACTIVITY=""
APEX_WATCH_BOX_GRACE=0
: > "$KEYS_LOG"
tick >/dev/null
contains "an unattended stale box still gets delivery" "[apex] a member just changed state" "$(keys)"
APEX_WATCH_BOX_GRACE=60

# client_activity is a *client* attribute, so an unscoped read counts typing in
# a sibling shell pane, a window switch or a scroll as "mid-draft in the
# manager's box" — which defers delivery for as long as someone works next door.
reset
member 'w:%7' idle 3 -1
print -r -- '│ > ghost text the agent painted       │' > "$PANE_FILE"
tick >/dev/null
export CLIENT_ACTIVITY=$(date +%s) CLIENT_PANE='%99'   # busy, but next door
APEX_WATCH_BOX_GRACE=0
: > "$KEYS_LOG"
tick >/dev/null
contains "activity in a sibling pane does not defer" "[apex] a member just changed state" "$(keys)"
export CLIENT_PANE=""
APEX_WATCH_BOX_GRACE=60

# And the extension is capped from box_since, so "ghost text delays delivery,
# never blocks it" holds unconditionally rather than only once the human stops.
reset
member 'w:%7' idle 3 -1
print -r -- '│ > ghost text the agent painted       │' > "$PANE_FILE"
now=$(date +%s)
tick >/dev/null
# Backdate the box well past 2 x grace while a client keeps reporting activity.
_apex_watch_save "$MGR" "$(jq -nc --argjson t "$(( now - 500 ))" '{box_since:$t}')"
export CLIENT_ACTIVITY=$now
APEX_WATCH_BOX_GRACE=60
: > "$KEYS_LOG"
tick >/dev/null
contains "continuous client activity cannot defer past the cap" "[apex] a member just changed state" "$(keys)"
export CLIENT_ACTIVITY=""

# ── a nudge that cannot be recorded, or announces nothing (issue #121) ──
print "when saving fails"
nudges() { grep -c -- '-l -- ' "$KEYS_LOG" || true }

reset
member 'w:%7' idle 3 -1
apex_write_atomic() { return 1 }
for i in 1 2 3 4 5; do tick >/dev/null || true; done
eq "a nudge that cannot be recorded is not typed" 0 "$(nudges)"
source "$SCRIPTS/lib/apex-state.sh"
tick >/dev/null
eq "…and is, once it can be" 1 "$(nudges)"

# The records can be written and the watcher's own state cannot.
reset
member 'w:%7' idle 3 -1
chmod 500 "$(apex_dir "$MGR")"
for i in 1 2 3 4 5; do tick >/dev/null || true; done
eq "nor is one typed when only the watcher's state cannot be saved" 0 "$(nudges)"
chmod 700 "$(apex_dir "$MGR")"
tick >/dev/null
eq "…and it is, once it can be" 1 "$(nudges)"

reset
member 'w:%7' idle 3 -1
chmod 500 "$(apex_members_dir "$MGR")"
for i in 1 2 3; do
	tick >/dev/null
	_apex_watch_save "$MGR" '{"nudged_at":1}'
done
eq "events that cannot be marked delivered are not announced" 0 "$(nudges)"
contains "…and the log says why" "cannot be marked delivered" "$(<"$(apex_events_file "$MGR")")"
contains "…as does doctor, for a manager that is not codex" "Wakes: NOT WORKING, they cannot be marked delivered" \
	"$(setopt no_err_return; _resolve_manager() { print -r -- "$MGR" }; _cmd_doctor 2>&1)"
chmod 700 "$(apex_members_dir "$MGR")"
tick >/dev/null
eq "…and are once they can be" 1 "$(nudges)"

# ── pidfile ownership ────────────────────────────────────────────────
# The pidfile outlives reboots under $XDG_CACHE_HOME, after which the pid has
# very likely been reassigned. Trusting `kill -0` alone both blocks `init` from
# starting a real poller and points `watch --stop` at somebody else's process.
print "pidfile ownership"

reset
print -r -- "$$" > "$(_apex_watch_pidfile "$MGR")"
if _apex_watch_running "$MGR" >/dev/null 2>&1; then
	bad "a live pid that is not a watcher reads as not running" "reported running"
else
	ok "a live pid that is not a watcher reads as not running"
fi
[[ -f $(_apex_watch_pidfile "$MGR") ]] \
	&& bad "and the stale pidfile is unlinked" "still present" \
	|| ok "and the stale pidfile is unlinked"

reset
print -r -- 'not-a-pid' > "$(_apex_watch_pidfile "$MGR")"
if _apex_watch_running "$MGR" >/dev/null 2>&1; then
	bad "a garbage pidfile reads as not running" "reported running"
else
	ok "a garbage pidfile reads as not running"
fi

# ── knob validation ──────────────────────────────────────────────────
# A non-numeric interval makes `sleep` fail instantly, which the loop cannot
# tell from a slept second — it would spin a core running full ticks forever.
print "knob validation"

_die() { print -u2 -- "die: $*"; return 1 }
out=$(APEX_WATCH_INTERVAL=1s _apex_watch_check_knobs 2>&1) || true
contains "a non-numeric interval is refused" "APEX_WATCH_INTERVAL must be a number" "$out"
out=$(APEX_WATCH_INTERVAL=0.5 _apex_watch_check_knobs 2>&1) || true
eq "a fractional interval is accepted" "" "$out"

# ── code reload (issue #84) ──────────────────────────────────────────
# A real daemon, because the thing under test is the exec: the watcher must
# pick up edited scripts without a restart, keep its pid, and survive a script
# that does not parse. It runs a copy of scripts/ so the test can edit it.
print "code reload"

RBIN="$TMPROOT/rbin"; mkdir -p "$RBIN"
cat > "$RBIN/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	show-option) case "$*" in *@apex_role*) print manager ;; esac ;;
esac
exit 0
STUB
chmod +x "$RBIN/tmux"
cp -R "$SCRIPTS" "$TMPROOT/live"
LIVE="$TMPROOT/live/tmux-apex.sh"
RMGR=reload-manager
apex_init_dirs "$RMGR"
rpid() { cat "$(_apex_watch_pidfile "$RMGR")" 2>/dev/null }
revents() { cat "$(apex_events_file "$RMGR")" 2>/dev/null }
# wait_event <seconds> <pattern> [n] — polls until the events hold n (default 1)
# lines matching, since a reload is asynchronous
wait_event() {
	local i
	for (( i = 0; i < ${1}*10; i++ )); do
		(( $(revents | grep -c -- "$2") >= ${3:-1} )) && return 0
		sleep 0.1
	done
	return 1
}

PATH="$RBIN:$PATH" APEX_WATCH_INTERVAL=0.2 zsh "$LIVE" watch --daemon "$RMGR" >/dev/null 2>&1 &
DPID=$!
trap 'kill $DPID 2>/dev/null; rm -rf "$TMPROOT"' EXIT
wait_event 5 watch-start
eq "the daemon claims the pidfile" "$DPID" "$(rpid)"
stamp0=$(_apex_watch_state "$RMGR" code_stamp)
[[ -n $stamp0 ]] && ok "and records the code stamp it loaded" || bad "records a code stamp" "empty"

print '# edited' >> "$LIVE"
wait_event 5 watch-reload \
	&& ok "editing the script makes the watcher reload" \
	|| bad "editing the script makes the watcher reload" "no watch-reload event: $(revents)"
sleep 0.5
eq "the reload keeps the pid (no orphan, no second watcher)" "$DPID" "$(rpid)"
kill -0 $DPID 2>/dev/null && ok "and the process is alive" || bad "process alive after reload" "gone"
eq "watch-start is not repeated by a reload" "1" "$(grep -c watch-start <<<"$(revents)")"
[[ $(_apex_watch_state "$RMGR" code_stamp) != $stamp0 ]] \
	&& ok "the new stamp is recorded" || bad "the new stamp is recorded" "unchanged"
PATH="$RBIN:$PATH" APEX_WATCH_INTERVAL=0.2 out=$(zsh "$LIVE" watch "$RMGR" 2>&1)
contains "a second watch for the same manager finds the first" "already running (pid $DPID)" "$out"

# A script that does not parse must not replace the working process.
print 'if then fi (' >> "$LIVE"
wait_event 5 watch-degraded \
	&& ok "a syntax error is logged as watch-degraded" \
	|| bad "a syntax error is logged as watch-degraded" "$(revents)"
sleep 0.5
kill -0 $DPID 2>/dev/null && ok "and the old process keeps running" || bad "old process keeps running" "died"
eq "refused once, not once per tick" "1" "$(grep -c watch-degraded <<<"$(revents)")"
[[ -n $(_apex_watch_state "$RMGR" reload_error) ]] \
	&& ok "the refusal is recorded in the state file" || bad "refusal recorded" "empty"
_apex_watch_stale "$RMGR" \
	&& ok "and the watcher reads as stale" || bad "watcher reads as stale" "not stale"

# Fixing the script recovers.
grep -v '^if then fi' "$LIVE" > "$LIVE.new" && mv "$LIVE.new" "$LIVE"
wait_event 5 watch-reload 2
sleep 1.5
eq "a fixed script reloads" "2" "$(grep -c watch-reload <<<"$(revents)")"
eq "still the same pid" "$DPID" "$(rpid)"
eq "and the refusal is cleared" "" "$(_apex_watch_state "$RMGR" reload_error)"
_apex_watch_stale "$RMGR" \
	&& bad "an up-to-date watcher is not stale" "reported stale" || ok "an up-to-date watcher is not stale"

PATH="$RBIN:$PATH" zsh "$LIVE" watch --stop "$RMGR" >/dev/null 2>&1
sleep 0.3
kill -0 $DPID 2>/dev/null && bad "watch --stop stops a reloaded watcher" "still alive" || ok "watch --stop stops a reloaded watcher"

# ── summary ──────────────────────────────────────────────────────────
print ""
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
