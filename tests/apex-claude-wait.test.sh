#!/usr/bin/env zsh
# Tests for in-process apex delivery to Claude Code: scripts/apex-claude-wait.sh,
# the asyncRewake hook that wakes the session by exiting 2 with the message on
# stderr.
#
# The script and lib/ are the real ones, copied next to stub tmux-apex.sh and
# apex-manager-notify.sh; tmux is a stub on PATH. It must run under a process
# named `claude`, so each case launches it from zsh through a symlink of that
# name.
#
# Run: tests/apex-claude-wait.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
zmodload zsh/datetime
emulate -L zsh
setopt err_return extendedglob

ROOT="${0:A:h:h}"
T=$(mktemp -d "${TMPDIR:-/tmp}/apex-claude-wait-test.XXXXXX")
trap 'pkill -f "$T/" 2>/dev/null; rm -rf "$T"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

export LOG="$T/log" XDG_CACHE_HOME="$T/cache"
mkdir -p "$T/scripts" "$T/bin" "$LOG"
cp -R "$ROOT/scripts/lib" "$T/scripts/lib"
cp "$ROOT/scripts/apex-claude-wait.sh" "$T/scripts/"
ln -s "$(command -v zsh)" "$T/bin/claude"

# tmux: identity and screen come from files, so a case can change them midway.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	display-message) cat "$LOG/ident" ;;
	capture-pane)    cat "$LOG/screen" ;;
	*)               print -r -- "$*" >> "$LOG/tmux" ;;
esac
STUB
# _pending-sig: non-empty while $LOG/pending is. check: prints and empties the inbox.
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/apex"
case "$1" in
	_pending-sig) [[ -s $LOG/pending ]] && print sig ;;
	check)        cat "$LOG/inbox" 2>/dev/null; : > "$LOG/inbox" ;;
esac
exit 0
STUB
cat > "$T/scripts/apex-manager-notify.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/notify"
[[ -s $LOG/pending ]] && { print "[apex] pending events since you last checked:"; cat "$LOG/pending"; : > "$LOG/pending" }
exit 0
STUB
chmod +x "$T/bin/tmux" "$T/scripts/"*.sh

# The hook's parent: `claude hook.zsh <event>` runs it like Claude Code does and
# records how it ended.
cat > "$T/hook.zsh" <<'PARENT'
print $$ > "$LOG/claude.pid"
/bin/sh -c "zsh -f $T/scripts/apex-claude-wait.sh $1" <<< '{"session_id":"s"}' 2>"$LOG/err"
print $? > "$LOG/rc"
PARENT
export T

export PATH="$T/bin:$PATH" TMUX=/tmp/fake,1,0 TMUX_PANE=%1 APEX_WAIT_MIN=0
export AI_AGENT=claude-code_2-1-358_harness
unset APEX_POLITE_STALE

RULE=────────────────────────────────────────
E=$'\e' N=$'\xc2\xa0'
MANAGER=$'mgr\t%1\tmanager\t\t%1\t'
MEMBER=$'w\t%1\tworker\tmgr\t%1\t'
box() { print -r -- "● ok"$'\n'"$RULE"$'\n'"$1"$'\n'"$RULE"$'\n'"  ⏵⏵ auto mode on" }
EMPTY=$(box "${E}[39m❯$N")

reset() {
	pkill -f "$T/scripts/apex-claude-wait" 2>/dev/null || true
	pkill -f "$T/hook.zsh" 2>/dev/null || true
	rm -rf "$LOG" "$XDG_CACHE_HOME"; mkdir -p "$LOG" "$XDG_CACHE_HOME/tmux-delta/apex/mgr/"{members,inbox}
	print -r -- "${1-$MANAGER}" > "$LOG/ident"
	print -r -- "$EMPTY" > "$LOG/screen"
	touch "$LOG"/{pending,inbox,tmux,apex,notify,err}
}
# Orphaned on purpose: this suite may itself be run by an agent, and a Claude
# with an agent above it is one the script stays out of.
start() { ( claude -f "$T/hook.zsh" "${1:-stop}" & ) }
# done_in <secs> — did the hook end by then? Its exit code is in $RC.
done_in() {
	local -i i
	for (( i = 0; i < $1 * 10; i++ )); do
		[[ -s $LOG/rc ]] && { RC=$(<"$LOG/rc"); return 0 }
		sleep 0.1
	done
	RC=running; return 1
}
ends()  { done_in 8 || true; eq "$1" "$2" "$RC" }
holds() { done_in 3 || true; eq "$1" running "$RC" }
event() { print -r -- "[apex] session=w:%5 status=idle" > "$LOG/pending"; touch "$XDG_CACHE_HOME/tmux-delta/apex/mgr/members" }
# Wait until the waiter has advertised, by when it holds its lock and has its
# trap. A loaded machine can take longer than `holds` to get the hook that far.
advertised() {
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ $(<"$LOG/tmux") == *@apex_waiter* ]] && break
		sleep 0.1
	done
}

# called <pattern> <file> — wait for the first such call, which a loaded machine
# can be late with.
called() {
	local -i i
	for (( i = 0; i < 100; i++ )); do
		grep -q -- "$1" "$2" 2>/dev/null && break
		sleep 0.1
	done
}

print "where it stays out"
reset; event; TMUX= start;                          ends "outside tmux it does nothing" 0
reset; event; AI_AGENT= start;                      ends "an unidentified Claude Code is left alone" 0
reset; event; AI_AGENT=claude-code_2-1-286_harness start
ends "so is one too old to run it in the background" 0
eq "…and neither advertises, so tmux-apex.sh keeps typing" "" "$(<"$LOG/tmux")"
reset $'x\t%1\t\t\t\t'; event; start;               ends "a pane outside apex is left alone" 0
eq "…with nothing set on it" "" "$(<"$LOG/tmux")"
reset $'mgr\t%1\tmanager\t\t%9\t'; event; start;    ends "so is a second Claude in the manager's session" 0
reset; event
( claude -f -c 'claude -f "$T/hook.zsh" stop; :' & )
ends "and a Claude run by the pane's own agent" 0
eq "…which takes no events" "" "$(<"$LOG/notify")"

print "\nmanager"
reset; start; holds "it waits while nothing is pending"
advertised
contains "it advertises Claude's pid" "set-option -p -t %1 @apex_native_delivery $(<"$LOG/claude.pid")" "$(<"$LOG/tmux")"
contains "and its own" "@apex_waiter" "$(<"$LOG/tmux")"
event; ends "an event ends it with exit 2, which wakes Claude" 2
contains "with the event on stderr" "session=w:%5 status=idle" "$(<"$LOG/err")"
contains "after a line saying it is not a hook failure" "not a hook failure: review them and act" "${${(f)"$(<"$LOG/err")"}[1]}"
eq "it takes the events through the notify script" poll "$(<"$LOG/notify")"

reset; event; print -r -- "$(box "❯${N}half a thou")" > "$LOG/screen"
start; holds "a draft holds the wake back"
eq "…and leaves the events pending" "" "$(<"$LOG/notify")"
print -r -- "$EMPTY" > "$LOG/screen"; ends "until the box is empty" 2

reset; event; print -r -- "$(box "❯${N}half a thou")" > "$LOG/screen"
APEX_POLITE_STALE=2 start; ends "a draft nobody touches stops holding it" 2

reset; event; print -r -- "${MANAGER}eager" > "$LOG/ident"; print -r -- "$(box "❯${N}half a thou")" > "$LOG/screen"
start; ends "eager does not wait for a draft" 2
reset; event; print -r -- "${MANAGER}quiet" > "$LOG/ident"
start; holds "quiet never wakes"
advertised
contains "…but still keeps keystrokes out" @apex_native_delivery "$(<"$LOG/tmux")"

reset; start; holds "a waiter whose pane leaves apex"
advertised
print -r -- $'mgr\t%1\t\t\t\t' > "$LOG/ident"; ends "…exits" 0
contains "…and takes its advertisement back" "set-option -p -u -t %1 @apex_native_delivery" "$(<"$LOG/tmux")"

# Timed rather than looked at midway, where a busy machine can be late (issue
# #132). Whole seconds, as the script counts them.
reset; event; t0=$EPOCHSECONDS; APEX_WAIT_MIN=4 start
done_in 20 || true; eq "it fires once its minimum lifetime is over" 2 "$RC"
(( EPOCHSECONDS - t0 >= 4 )) && ok "…and not before" \
	|| bad "…and not before" "fired after $(( EPOCHSECONDS - t0 ))s"

print "\nmember"
reset "$MEMBER"; print -r -- "$(box "❯${N}half a thou")" > "$LOG/screen"
start; holds "it waits on an empty inbox"
print -rl -- '{"text":"[apex from:mgr] fix the tests","line":3}' '{"text":"[apex from:mgr] and rebase","line":4}' > "$LOG/inbox"
touch "$XDG_CACHE_HOME/tmux-delta/apex/mgr/inbox/w:%1.jsonl"
ends "a message wakes it, draft or not" 2
contains "with every unread message, in order" "[apex from:mgr] fix the tests
[apex from:mgr] and rebase" "$(<"$LOG/err")"
contains "it reads its own inbox" "check --json w:%1" "$(<"$LOG/apex")"
contains "and reports how far it got" "event injected 4" "$(<"$LOG/apex")"

print "\nmember, when check or jq goes wrong (issue #144)"
cp "$T/scripts/tmux-apex.sh" "$T/tmux-apex.stub"
# Ended by a signal after printing, perhaps after marking too.
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
[[ $1 == check ]] && { cat "$LOG/inbox"; : > "$LOG/inbox"; kill -TERM $$ }
exit 0
STUB
reset "$MEMBER"
start; holds "it waits on an empty inbox"
print -r -- '{"text":"[apex from:mgr] cut short","line":1}' > "$LOG/inbox"
touch "$XDG_CACHE_HOME/tmux-delta/apex/mgr/inbox/w:%1.jsonl"
ends "a check ended by a signal still wakes it" 2
contains "with what it printed" "[apex from:mgr] cut short" "$(<"$LOG/err")"
cp "$T/tmux-apex.stub" "$T/scripts/tmux-apex.sh"

# jq fails on the text, with the message already marked.
print -r -- "#!/bin/sh
case \"\$*\" in *'.text // empty'*) exit 2 ;; esac
exec '$(whence -p jq)' \"\$@\"" > "$T/bin/jq"
chmod +x "$T/bin/jq"
reset "$MEMBER"
start; holds "it waits on an empty inbox"
print -r -- '{"text":"[apex from:mgr] keep this","line":1}' > "$LOG/inbox"
touch "$XDG_CACHE_HOME/tmux-delta/apex/mgr/inbox/w:%1.jsonl"
ends "a jq that fails does not drop a marked message" 2
contains "…which arrives raw" "[apex from:mgr] keep this" "$(<"$LOG/err")"
rm -f "$T/bin/jq"

reset "$MEMBER"
start; holds "it waits on an empty inbox"
print -r -- 'half a li' > "$LOG/inbox"
touch "$XDG_CACHE_HOME/tmux-delta/apex/mgr/inbox/w:%1.jsonl"
ends "a broken line, marked like the rest, is handed over" 2
contains "…as it is" "half a li" "$(<"$LOG/err")"

print "\nmember whose read position cannot be saved (issue #121)"
# The real check this time: what it exits with is what keeps the waiter quiet.
cp "$T/scripts/tmux-apex.sh" "$T/tmux-apex.stub"
cp "$T/bin/tmux" "$T/tmux.stub"
cp "$ROOT/scripts/tmux-apex.sh" "$T/scripts/tmux-apex.real"
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/apex"
exec zsh "${0:h}/tmux-apex.real" "$@"
STUB
# A shorter wait after a failure, so the retry is not half a minute away.
cp "$T/scripts/apex-claude-wait.sh" "$T/waiter.stub"
sed 's/^RESCAN=30$/RESCAN=6/' "$T/waiter.stub" > "$T/scripts/apex-claude-wait.sh"
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$*" in
	display-message*apex_wake_mode*) cat "$LOG/ident" ;;
	display-message*)  print -r -- mgr ;;
	capture-pane*)     cat "$LOG/screen" ;;
	list-panes*)       print -r -- "w:%1" ;;
	show-option*@apex_session*) print -r -- mgr ;;
	show-option*@apex_role*)    print -r -- worker ;;
	*)                 print -r -- "$*" >> "$LOG/tmux" ;;
esac
STUB
reset "$MEMBER"
A="$XDG_CACHE_HOME/tmux-delta/apex/mgr"
print -r -- '{}' > "$A/members/w:%1.json"
print -r -- '{"at":1,"from":"mgr","text":"fix the tests"}' > "$A/inbox/w:%1.jsonl"
: > "$A/inbox/w:%1.jsonl.lock"
chmod 500 "$A/inbox"
start; called '^check ' "$LOG/apex"; holds "the waiter does not wake the session"
advertised
eq "…and has said nothing" "" "$(<"$LOG/err")"
eq "…nor asked again every second" 1 "$(grep -c '^check ' "$LOG/apex")"
chmod 700 "$A/inbox"
touch "$A/inbox/w:%1.jsonl"
ends "once the position can be saved it does" 2
contains "with the message" "fix the tests" "$(<"$LOG/err")"
rm -f "$LOG/rc"; : > "$LOG/err"
start; holds "and the next waiter does not repeat it"
cp "$T/tmux-apex.stub" "$T/scripts/tmux-apex.sh"
cp "$T/tmux.stub" "$T/bin/tmux"
cp "$T/waiter.stub" "$T/scripts/apex-claude-wait.sh"

# The manager's side: events it cannot mark are polled for at the same pace.
reset; event; : > "$LOG/pending.keep"
cp "$T/scripts/apex-manager-notify.sh" "$T/notify.stub"
print -r -- '#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/notify"' > "$T/scripts/apex-manager-notify.sh"
start; called . "$LOG/notify"; holds "a manager whose events are held back is not woken"
eq "…and they are not polled for every second" 1 "$(grep -c . "$LOG/notify")"
cp "$T/notify.stub" "$T/scripts/apex-manager-notify.sh"

print "\none per Claude, for as long as Claude lives"
reset
print -r -- 'zsh -f "$T/scripts/apex-claude-wait.sh" stop </dev/null 2>/dev/null &
for i in {1..100}; do [[ $(<"$LOG/tmux") == *@apex_waiter* ]] && break; sleep 0.1; done
zsh -f "$T/scripts/apex-claude-wait.sh" stop </dev/null 2>/dev/null; print $? > "$LOG/rc"; wait' > "$T/two.zsh"
( claude -f "$T/two.zsh" & )
ends "a second waiter leaves at once" 0
reset; start; holds "a waiter"
kill -9 "$(<"$LOG/claude.pid")"
for (( i = 0; i < 40; i++ )); do pgrep -f "$T/scripts/apex-claude-wait" >/dev/null || break; sleep 0.1; done
eq "…does not outlive its Claude" "" "$(pgrep -f "$T/scripts/apex-claude-wait" || true)"
reset; start; holds "a waiter"
advertised
pkill -TERM -f "^zsh -f $T/scripts/apex-claude-wait"; ends "…stopped by a signal is not reported as a failure" 0

print "\nreading the draft"
# Run in a fresh zsh per locale: a hook can be handed LC_ALL=C.
draft() { LC_ALL=$1 zsh -f -c 'source "$1"; _draft_of "$2"' - "$T/scripts/lib/claude-box.sh" "$2" }
for loc in C "${LC_ALL:-${LANG:-C.UTF-8}}"; do
	eq "[$loc] an empty box" "" "$(draft $loc "$EMPTY")"
	eq "[$loc] the dimmed placeholder" "" "$(draft $loc "$(box "${E}[39m❯$N${E}[2mTry \"fix lint errors\"${E}[0m")")"
	eq "[$loc] a coloured suggestion" "" "$(draft $loc "$(box "❯$N${E}[2m${E}[38;5;246mrun the tests${E}[0m")")"
	eq "[$loc] typed text" "hi there" "$(draft $loc "$(box "${E}[39m❯${N}hi there")")"
	eq "[$loc] text after a dim run" "hi" "$(draft $loc "$(box "❯$N${E}[2mx${E}[0mhi")")"
	contains "[$loc] every line of a draft counts" "line two" "$(draft $loc "$(box "❯${N}line one"$'\n'"  line two")")"
	contains "[$loc] a draft whose caret scrolled away" "draft line 15" \
		"$(draft $loc $'● ok\n─── ↑ 14 more ────────\n  draft line 15\n  draft line 16\n'"$RULE"$'\n  footer')"
	eq "[$loc] an old message above an empty box is not a draft" "" \
		"$(draft $loc "❯ [apex] a member just changed state"$'\n\n'"$EMPTY")"
	eq "[$loc] a dialog is not a draft" "" "$(draft $loc "$RULE"$'\n Ask\n ❯ 1. Yes\n   2. No')"
done

print "\nwiring"
HOOKS="$ROOT/claude-plugin/hooks/hooks.json"
# In the foreground this would hang the session, so the flag is not optional.
eq "every entry runs in the background" "SessionStart start true
Stop stop true
UserPromptSubmit prompt true" "$(jq -r '.hooks | to_entries[] | .key as $e | .value[].hooks[]
	| select(.command | test("apex-claude-wait")) | "\($e) \(.command | split(" ") | last) \(.asyncRewake)"' "$HOOKS" | sort)"
contains "with no startup files, whose output would reach the model" "zsh -f " \
	"$(jq -r '.. | .command? // empty | select(test("apex-claude-wait"))' "$HOOKS")"
[[ -x $ROOT/scripts/apex-claude-wait.sh ]] && ok "and the script is executable" || bad "and the script is executable" "no x bit"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
