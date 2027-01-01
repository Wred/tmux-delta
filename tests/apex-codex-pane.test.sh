#!/usr/bin/env zsh
# Hooks and commands that codex's shared server runs, which have the TMUX_PANE of
# whichever codex started that server (issue #125): lib/codex-pane.sh,
# delta_codex_caller, and the two hook scripts.
#
# tmux is real, on a server of its own, so panes, ttys and options are too. The
# codexes are processes of that name that do nothing. Their conversations are the
# lock files that codex keeps for open ones, with the name only.
#
# Run: tests/apex-codex-pane.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/acp.XXXXXX")

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
contains() { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }

# ─── a server of our own, and codexes in it ──────────────────────────

REAL_TMUX=$(whence -p tmux) REAL_PS=$(whence -p ps)
SOCK="$TMPROOT/s"
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
# The list of all processes, without the codexes of whoever runs this suite.
print -r -- "#!/bin/sh
case \"\$1\" in -U) '$REAL_PS' \"\$@\" | grep -F '$TMPROOT'; exit 0 ;; esac
exec '$REAL_PS' \"\$@\"" > "$BIN/ps"
# Copies, not links or scripts: the processes have to have these names.
for a in codex claude; do cp "$(whence -p perl)" "$BIN/$a"; done
chmod +x "$BIN/"*
# What `codex app-server … -- <command>` runs here: the command, as its child.
print -r -- 'shift @ARGV while @ARGV && $ARGV[0] ne "--"; shift @ARGV; exit(system(@ARGV) >> 8);' > "$TMPROOT/app-server.pl"
export PATH="$BIN:$PATH"
export XDG_CACHE_HOME="$TMPROOT/cache" CODEX_HOME="$TMPROOT/codex"
LOCKS="$CODEX_HOME/thread-writer-locks"; mkdir -p "$LOCKS"
APEX_ROOT="$XDG_CACHE_HOME/tmux-delta/apex"
# It runs in the repo, as init needs one, and perl looks for the script there.
REPO="$TMPROOT/repo"; git init -q "$REPO"; mv "$TMPROOT/app-server.pl" "$REPO/app-server"

tmux new-session -d -s A -x 200 -y 50 -c "$REPO" zsh -f
tmux set-option -g default-shell "$(whence -p zsh)"
tmux set-option -g default-command "zsh -f"
tmux new-session -d -s B -x 200 -y 50 -c "$REPO"
export TMUX="$SOCK,0,0"
PA=$(tmux display-message -p -t A '#{pane_id}') PB=$(tmux display-message -p -t B '#{pane_id}')

# Stands in for A's watcher. Real ones would type into the panes.
perl -e 'sleep 900' tmux-apex-stand-in &
WATCHER=$!
trap 'kill $WATCHER 2>/dev/null; tmux kill-server 2>/dev/null; rm -rf "$TMPROOT"' EXIT

# wait_cmd <pane> <command>
wait_cmd() {
	local -i i
	for (( i = 0; i < 100; i++ )); do
		[[ $(tmux display-message -p -t "$1" '#{pane_current_command}') == "$2" ]] && return 0
		sleep 0.1
	done
	print -u2 -- "pane $1 never ran $2"
	return 1
}
# tui <pane> [flag] — a codex in that pane. quit <pane> — no more.
tui()  { tmux send-keys -t "$1" "$BIN/codex -e 'sleep 900' -- ${2:-}" Enter; wait_cmd "$1" codex }
quit() { tmux send-keys -t "$1" C-c; wait_cmd "$1" zsh }

# ─── what runs under them ────────────────────────────────────────────

payload() { print -r -- "{\"session_id\":\"$1\",\"cwd\":\"$REPO\",\"hook_event_name\":\"X\"}" }
# shared <pane> <command…> — as the server does, started by the codex in <pane>.
shared() { ( cd "$REPO" && TMUX_PANE=$1 codex app-server --listen unix:// -- "${@:2}" ) }
# own <pane> <command…> — as a codex with --no-daemon does.
own() { ( cd "$REPO" && TMUX_PANE=$1 codex -e 'shift @ARGV; exit(system(@ARGV) >> 8)' -- --no-daemon "${@:2}" ) }
STATUS="$SCRIPTS/agent-tmux-status.sh" NOTIFY="$SCRIPTS/apex-manager-notify.sh"
# hook <how> <pane> <conversation> <script and arguments…>
hook() { payload "$3" | "$1" "$2" "${@:4}" 2>/dev/null }

typeset -a IDS=(conv-a conv-b conv-new conv-title)
# reset — A is a manager with conv-a, B its member with conv-b, both are open.
reset() {
	command rm -rf "$APEX_ROOT"; command rm -f "$LOCKS"/*(N)
	mkdir -p "$APEX_ROOT/A/members"
	local p o
	for p in $PA $PB; do
		for o in @apex_role @apex_session @apex_member @agent_working @agent_attention @agent_present; do
			tmux set-option -p -u -t $p $o
		done
	done
	tmux set-option -t A @apex_role manager
	tmux set-option -t A @agent_pane "$PA"
	tmux set-option -p -t "$PB" @apex_role worker
	tmux set-option -p -t "$PB" @apex_session A
	tmux set-option -p -t "$PB" @apex_member "B:$PB"
	print -r -- "{\"session\":\"A\",\"repo\":\"$REPO\",\"agent_pane\":\"$PA\",\"agent\":\"codex\",\"agent_session\":\"conv-a\"}" > "$APEX_ROOT/A/apex.json"
	print -r -- '{"event":"manager-init","session":"A","at":1}' > "$APEX_ROOT/A/events.jsonl"
	print -r -- "{\"session\":\"B:$PB\",\"role\":\"worker\",\"agent\":\"codex\",\"worktree\":\"$REPO\",\"status\":\"idle\",\"seq\":1,\"pinged_seq\":0,\"agent_session_id\":\"conv-b\"}" > "$APEX_ROOT/A/members/B:$PB.json"
	print -r -- "$WATCHER" > "$APEX_ROOT/A/watch.pid"
	: > "$LOCKS/conv-a.lock"; : > "$LOCKS/conv-b.lock"; : > "$LOCKS/conv-new.lock"
}
field() { jq -r "$1" "$APEX_ROOT/A/members/B:$PB.json" }
role()  { tmux show-option -t A -qv @apex_role }
pill()  { tmux show-option -p -t "$1" -qv @agent_working }
# all — everything that a hook of the wrong session could change.
all() {
	print -r -- "role=$(role) watcher=$(cat "$APEX_ROOT/A/watch.pid" 2>/dev/null)"
	cat "$APEX_ROOT/A/apex.json" "$APEX_ROOT/A/events.jsonl" "$APEX_ROOT/A/members/"*.json
	tmux show-options -p -t "$PA"; tmux show-options -p -t "$PB"
}
# unchanged <what> <command…> — and it says nothing, as that would go to codex.
unchanged() {
	local before out
	reset; before=$(all)
	out=$("${@:2}")
	eq "$1" "$before" "$out$(all)"
}

# ─── 1. two codex sessions on one server ─────────────────────────────

print "two codex sessions, one server"
tui "$PA"; tui "$PB"

# conv-new is open, and neither on record nor the only one there can be.
unchanged "a prompt elsewhere leaves the manager's role, watcher and events alone" \
	hook shared "$PA" conv-new $NOTIFY prompt json
unchanged "so does another conversation starting" \
	hook shared "$PA" conv-new $NOTIFY session-start json
unchanged "a tool call elsewhere writes no status and no pill" \
	hook shared "$PB" conv-new $STATUS set
unchanged "nor does the end of a turn" \
	shared "$PB" $STATUS clear '{"type":"agent-turn-complete","thread-id":"conv-new"}'
unchanged "a payload without a conversation is nobody's" \
	shared "$PA" $NOTIFY prompt json

reset
hook shared "$PA" conv-b $STATUS set
eq "a member's own hook reaches it from another pane's environment" working "$(field .status)"
eq "with its pill" 1 "$(pill "$PB")"
eq "and not that of the pane in the environment" "" "$(pill "$PA")"

reset
out=$(hook shared "$PB" conv-a $NOTIFY prompt json)
contains "the manager's own hook delivers" "session=B:$PB" "$out"
eq "and counts the event" 1 "$(field .pinged_seq)"
eq "its role stays" manager "$(role)"

reset
hook shared "$PA" conv-b $NOTIFY prompt json > "$TMPROOT/out"
eq "a member's prompt does not take the manager's events" "0 " "$(field .pinged_seq) $(<"$TMPROOT/out")"
eq "nor end its role" manager "$(role)"

# A record from before tmux restarted may name a pane that is someone else's now.
reset
jq -c --arg p "$PB" '.agent_pane = $p' "$APEX_ROOT/A/apex.json" > "$TMPROOT/j"; cp "$TMPROOT/j" "$APEX_ROOT/A/apex.json"
eq "a pane on record in another session is not taken" "1 " \
	"$(out=$(shared "$PA" "$SCRIPTS/tmux-apex.sh" _codex-pane conv-a); print "$? $out")"

# ─── 2. commands ─────────────────────────────────────────────────────

print "\ncommands"
# As codex runs a tool call: with the conversation in the environment.
tool() { CODEX_THREAD_ID=$2 CODEX_SESSION_ID=$2 shared "$1" "$SCRIPTS/tmux-apex.sh" "${@:3}" 2>&1 }

reset; before=$(all)
out=$(tool "$PA" conv-new init); rc=$?
eq "init refuses when it cannot tell its pane" 1 $rc
contains "and says why" "cannot tell which pane this codex is in" "$out"
contains "and how to go on" "codex --no-daemon resume conv-new" "$out"
eq "nothing is written" "$before" "$(all)"
tool "$PA" conv-new stop >/dev/null
eq "stop from another codex does not end the role" "$before" "$(all)"
tool "$PB" conv-a stop >/dev/null
eq "the manager's own stop does, from whatever environment" "" "$(role)"

reset
CODEX_THREAD_ID=sub CODEX_SESSION_ID=conv-a shared "$PB" "$SCRIPTS/tmux-apex.sh" stop >/dev/null 2>&1
eq "a subagent's command belongs to the session it is in" "" "$(role)"

out=$(tool "$PA" conv-new profiles 2>&1)
eq "a command that needs no pane still runs" "" "${(M)out:#*cannot tell*}"

reset
( cd "$REPO" && TMUX_PANE=$PA "$BIN/codex" app-server --listen unix:// -- sleep 60 ) &
SERVER=$!
warned() { TMUX_PANE=$PA "$SCRIPTS/tmux-apex.sh" doctor --quiet 2>&1 }
for i in {1..50}; do out=$(warned); [[ $out == *"all open codex"* ]] && break; sleep 0.1; done
contains "doctor names an exposed manager" "A:$PA  manager, conversation conv-a" "$out"
contains "and an exposed member" "B:$PB  member, conversation conv-b" "$out"

# ─── 3. --no-daemon ──────────────────────────────────────────────────

print "\n--no-daemon"
quit "$PB"; tui "$PB" --no-daemon
out=$(warned)
eq "doctor does not warn about a codex with --no-daemon" "" "${(M)out:#*B:$PB  member*}"
contains "but still about the other" "A:$PA  manager" "$out"
pkill -P $SERVER 2>/dev/null; kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null

reset
hook own "$PB" conv-new $STATUS set
eq "its hooks are for the pane they name" "working conv-new" "$(field '"\(.status) \(.agent_session_id)"')"

# ─── 4. the only codex on the server ─────────────────────────────────

print "\none codex session"
pane_of() { shared "$PB" "$SCRIPTS/tmux-apex.sh" _codex-pane "$1" 2>/dev/null }
reset; command rm "$LOCKS/conv-a.lock"
eq "a new conversation is in the only pane it can be in" "$PA" "$(pane_of conv-new)"
hook shared "$PB" conv-new $NOTIFY prompt json >/dev/null
eq "so the role ends as it always did" "" "$(role)"
contains "for that reason" agent-session-changed "$(<"$APEX_ROOT/A/events.jsonl")"

reset
eq "not while the one on record is still open" "" "$(pane_of conv-new)"
hook shared "$PB" conv-new $NOTIFY prompt json >/dev/null
eq "and the role stays until it is closed" manager "$(role)"
out=$(tool "$PA" conv-new init)
contains "init then says to try again" "try again in a minute" "$out"

reset; command rm "$LOCKS/conv-a.lock"
eq "a conversation that is not open has no pane" "" "$(pane_of conv-title)"
command mv "$LOCKS" "$LOCKS.off"
eq "a codex without lock files is found all the same" "$PA" "$(pane_of conv-new)"
command mv "$LOCKS.off" "$LOCKS"
quit "$PA"
eq "without a codex in a pane there is none to find" "" "$(pane_of conv-new)"

# ─── 5. a codex that an agent runs, and codex's own turns ────────────

print "\nnested"
tui "$PA" --no-daemon
# within <agent> <pane> <command…> — <agent> runs a codex, which runs the command.
within() {
	( cd "$REPO" && TMUX_PANE=$2 "$1" -e 'exit(system(@ARGV) >> 8)' -- \
		codex -e 'exit(system(@ARGV) >> 8)' -- "${@:3}" )
}
for a in claude codex; do
	reset; before=$(all)
	payload conv-new | within $a "$PA" $NOTIFY prompt json >/dev/null 2>&1
	eq "a codex run by $a does not end the manager's role" "$before" "$(all)"
	payload conv-new | within $a "$PB" $STATUS set >/dev/null 2>&1
	eq "nor write the status of the member that ran it" "$before" "$(all)"
done

print "\nanother codex in the manager's session"
PC=$(tmux split-window -d -t A -P -F '#{pane_id}')
tui "$PC" --no-daemon
reset; before=$(all)
out=$(hook own "$PC" conv-new $NOTIFY prompt json)
eq "its prompt leaves the role and the events" "$before" "$out$(all)"
reset
hook own "$PA" conv-new $NOTIFY prompt json >/dev/null
eq "one in the manager's own pane still ends it" "" "$(role)"
tmux kill-pane -t "$PC"

print "\nnotify"
reset; command rm -f "$LOCKS/conv-title.lock"
hook own "$PB" conv-b $STATUS set
own "$PB" $STATUS clear '{"type":"agent-turn-complete","thread-id":"conv-title"}' </dev/null
eq "a title that codex thought up does not end the member's turn" "working conv-b 1" \
	"$(field '"\(.status) \(.agent_session_id)"') $(pill "$PB")"
own "$PB" $STATUS clear '{"type":"agent-turn-complete","thread-id":"conv-b"}' </dev/null
eq "the turn's own notify does" "idle " "$(field .status) $(pill "$PB")"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
