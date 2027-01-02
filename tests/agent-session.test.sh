#!/usr/bin/env zsh
# Which coding agent is running us, and which of its conversations — for every
# harness, not just claude (lib/agent-session.sh), and how a member's recorded
# conversation follows it (_record_agent_session in tmux-apex.sh).
#
# The ancestry walk is exercised with symlinks to zsh named after each agent:
# ps reports a process by the name it was exec'd as, which is exactly the
# signal the helper reads. A trailing `:` keeps such a shell alive as a parent
# rather than letting it exec into its only child.
#
# Run: tests/agent-session.test.sh
source "${0:A:h}/lib/hermetic.zsh"
source "${0:A:h}/lib/codex-locks.zsh"

set -u
emulate -L zsh

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-session-test.XXXXXX")
trap 'close_locks; rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}

# The suite runs under some agent; none of its own ids may leak in.
AGENT_VARS=(CLAUDE_CODE_SESSION_ID PI_SESSION_ID CODEX_THREAD_ID OPENCODE_SESSION_ID DELTA_AGENT_SESSION_ID)
unset $AGENT_VARS

FAKE="$TMPROOT/fake"; mkdir -p "$FAKE"
for a in claude pi codex opencode; do ln -s "$(command -v zsh)" "$FAKE/$a"; done

# under <agent> <shell-snippet> — run <snippet> with the helper sourced, as a
# child of a process named <agent>. Extra env comes from the caller.
under() {
	"$FAKE/$1" -c 'zsh -c ". \"$0\"; $1"; :' "$SCRIPTS/lib/agent-session.sh" "$2"
}

print "delta_agent_self"
for a in claude pi codex opencode; do
	eq "a $a ancestor is recognised" "$a" "$(under $a 'delta_agent_self')"
done
# npm installs opencode under other names too (issue #190).
for a in opencode2 opencode.exe; do
	ln -s "$(command -v zsh)" "$FAKE/$a"
	eq "an $a ancestor is opencode" opencode "$(under $a 'delta_agent_self')"
done
eq "the nearest agent wins over an outer one" pi \
	"$("$FAKE/claude" -c '"$0" -c "zsh -c \". $1; delta_agent_self\"; :"; :' "$FAKE/pi" "$SCRIPTS/lib/agent-session.sh")"
eq "posix sh can source it" pi \
	"$("$FAKE/pi" -c 'sh -c ". \"$0\"; delta_agent_self"; :' "$SCRIPTS/lib/agent-session.sh")"

print "\ndelta_agent_session_id"
eq "claude reads CLAUDE_CODE_SESSION_ID" c-1 "$(CLAUDE_CODE_SESSION_ID=c-1 under claude delta_agent_session_id)"
eq "pi reads PI_SESSION_ID"              p-1 "$(PI_SESSION_ID=p-1 under pi delta_agent_session_id)"
eq "codex reads CODEX_THREAD_ID"         x-1 "$(CODEX_THREAD_ID=x-1 under codex delta_agent_session_id)"
eq "a codex subagent belongs to its session" x-1 \
	"$(CODEX_THREAD_ID=sub CODEX_SESSION_ID=x-1 under codex delta_agent_session_id)"
eq "opencode reads OPENCODE_SESSION_ID"  o-1 "$(OPENCODE_SESSION_ID=o-1 under opencode delta_agent_session_id)"
eq "a variable leaked from another agent is not read" "" \
	"$(CLAUDE_CODE_SESSION_ID=leaked under pi delta_agent_session_id)"
eq "a named agent pins the variable" p-2 \
	"$(CLAUDE_CODE_SESSION_ID=leaked PI_SESSION_ID=p-2 under claude 'delta_agent_session_id pi')"
eq "an explicit handoff beats everything" h-1 \
	"$(DELTA_AGENT_SESSION_ID=h-1 PI_SESSION_ID=p-3 under pi delta_agent_session_id)"
eq "no recognisable ancestor falls back to whichever is set" p-4 \
	"$(PI_SESSION_ID=p-4 zsh -c ". $SCRIPTS/lib/agent-session.sh; delta_agent_self() { return 1 }; delta_agent_session_id")"

# ─── delta_codex_caller ──────────────────────────────────────────────

print "\ndelta_codex_caller"
# A server is a codex whose first argument is app-server: here a script of that name.
print -r -- '"$@"; :' > "$TMPROOT/app-server"
L="$SCRIPTS/lib/agent-session.sh"
for sh in sh bash zsh; do
	ask=($sh -c ". '$L'; delta_codex_caller")
	eq "$sh: under codex's shared server" shared "$(cd "$TMPROOT" && "$FAKE/codex" app-server "$ask[@]")"
	eq "$sh: …which a codex started" shared \
		"$(cd "$TMPROOT" && "$FAKE/codex" -c '"$0" app-server "$@"; :' "$FAKE/codex" "$ask[@]")"
	eq "$sh: under a codex of its own" "" "$("$FAKE/codex" -c '"$@"; :' x "$ask[@]")"
	eq "$sh: under a codex that the server runs" nested \
		"$(cd "$TMPROOT" && "$FAKE/codex" app-server "$FAKE/codex" -c '"$@"; :' x "$ask[@]")"
	eq "$sh: under a codex that claude runs" nested "$("$FAKE/claude" -c '"$@"; :' x "$FAKE/codex" -c '"$@"; :' x "$ask[@]")"
	eq "$sh: under another agent that codex runs" shared \
		"$(cd "$TMPROOT" && "$FAKE/codex" app-server "$FAKE/claude" -c '"$@"; :' x "$ask[@]")"
done
# zsh keeps here-documents in files under TMPPREFIX, bash 3.2 under TMPDIR.
for sh in sh bash zsh; do
	eq "$sh: with no room for a temp file it is still told apart" shared \
		"$(cd "$TMPROOT" && TMPPREFIX=/nonexistent/zsh TMPDIR=/nonexistent "$FAKE/codex" app-server $sh -c ". '$L'; delta_codex_caller")"
done
eq "the hooks of another agent do not pay for the walk" "" \
	"$(cd "$TMPROOT" && CLAUDE_PLUGIN_ROOT=x "$FAKE/codex" app-server "$ask[@]")"

# caller <line>… — asked from the last of these processes, each run by the one before
# it: "<tty> <command line>", as ps shows them.
mkdir -p "$TMPROOT/ps"
print -r -- '#!/bin/sh
cat "$PS_TABLE"' > "$TMPROOT/ps/ps"
chmod +x "$TMPROOT/ps/ps"
caller() {
	local -i n=100
	local l
	for l in "$@"; do print -r -- "$(( n + 1 )) $n $l"; n+=1; done > "$TMPROOT/table"
	PATH="$TMPROOT/ps:$PATH" PS_TABLE="$TMPROOT/table" bash -c ". '$L'; delta_codex_caller $n"
}
HOOK="? sh -c agent-tmux-status.sh set"

# Nothing limits an argument of a process above us, so the memory used must not
# grow faster than it does. Only ever run under a limit. Where memory cannot be
# limited, as on macOS, this is skipped.
if (ulimit -v 200000) 2>/dev/null; then
	long=${(l:40000::a:)}
	print -r -- "101 100 pts/1 codex app-server
102 101 ? node $long
103 102 ? sh -c hook" > "$TMPROOT/table"
	for sh in sh bash zsh; do
		eq "$sh: a very long argument above is read in little memory" shared \
			"$(ulimit -v 200000; PATH="$TMPROOT/ps:$PATH" PS_TABLE="$TMPROOT/table" CODEX_THREAD_ID=x \
				$sh -c ". '$L'; delta_codex_caller 103" 2>&1)"
	done
fi
eq "a wrapper called codex, such as Volta's, is the same codex" "" \
	"$(caller "pts/1 zsh" "pts/1 codex --no-daemon" "pts/1 /x/bin/codex --no-daemon" $HOOK)"
eq "…also in a codex that a tool call runs" nested \
	"$(caller "pts/1 /x/codex" "? zsh -c codex exec hi" "? codex exec hi" "? /x/codex exec hi" $HOOK)"
eq "a codex in a tool call is not" nested "$(caller "pts/1 /x/codex" "? zsh -c codex exec hi" "? /x/codex exec hi" $HOOK)"
eq "nor is one that got a terminal of its own" nested "$(caller "pts/1 /x/codex" "pts/2 /x/codex exec hi" $HOOK)"
SANDBOX="? codex-linux-sandbox --sandbox-policy-cwd /w" # process 1 in there
eq "in codex's sandbox, which hides what is above it" sandboxed "$(CODEX_THREAD_ID=x caller "$SANDBOX" "? zsh -c init")"
eq "…on macOS, by its variable" sandboxed "$(CODEX_THREAD_ID=x CODEX_SANDBOX=seatbelt caller "? zsh -c init")"
eq "a codex in the sandbox is run by an agent all the same" nested "$(caller "$SANDBOX" "? codex exec hi" $HOOK)"
eq "a variable that a tmux server got from codex is no sandbox" "" \
	"$(CODEX_THREAD_ID=x caller "? tmux new-session -d" "pts/3 -zsh" "pts/3 zsh tmux-apex.sh init")"

print "\ndelta_codex_open"
export CODEX_HOME="$TMPROOT/codex"
# opened <conversation> [<list of locks>] — in each shell.
opened() {
	local sh
	for sh in sh bash zsh; do
		DELTA_PROC_LOCKS=${2:-/proc/locks} $sh -c ". '$L'; delta_codex_open $1; printf '%s ' \$?"
	done
}
eq "no telling without lock files" "2 2 2 " "$(opened conv)"
open_lock conv; open_lock dead; kill_lock dead
ways=(/proc/locks)
[[ -r /proc/locks ]] || ways=()
# What is used where there is no /proc/locks.
command -v lsof >/dev/null && ways+=(/nowhere)
for w in $ways; do
	eq "[$w] one that is held is open" "0 0 0 " "$(opened conv $w)"
	eq "[$w] one left by a codex that was killed is not" "1 1 1 " "$(opened dead $w)"
	eq "[$w] nor is one without a file" "1 1 1 " "$(opened none $w)"
done
: > "$TMPROOT/empty"
eq "no telling from an empty list, which is what a sandbox shows" "2 2 2 " "$(opened conv "$TMPROOT/empty")"
mkdir -p "$TMPROOT/few"
for c in ls sh bash zsh; do ln -s "$(whence -p $c)" "$TMPROOT/few/$c"; done
eq "nor without lsof" "2 2 2 " "$(PATH="$TMPROOT/few" opened conv /nowhere)"
unset CODEX_HOME

# ─── _record_agent_session ───────────────────────────────────────────

print "\n_record_agent_session"
source "$SCRIPTS/lib/agent-session.sh"
DELTA_DEFAULT_AGENT=pi
eval "$(sed -n '/^_record_agent_session()/,/^}/p' "$SCRIPTS/tmux-apex.sh")"
(( ${+functions[_record_agent_session]} )) || { print -u2 "could not extract _record_agent_session"; exit 1; }

typeset -A REC=()
# Runs inside $(...), so it counts through a file, not a variable.
SCANS="$TMPROOT/scans"; : > "$SCANS"
scans() { grep -c '' "$SCANS" }
apex_member_get()   { print -r -- "${REC[$3]:-}" }
apex_member_merge() { REC[agent_session_id]=$(jq -r '.agent_session_id' <<< "$3") }
apex_event()        { : }
_agent_session_for() { print >> "$SCANS"; print -r -- scanned-id }
WT="$TMPROOT/wt"; mkdir -p "$WT"

REC=(agent pi worktree "$WT")
PI_SESSION_ID=live-1 _record_agent_session mgr m
eq "a member's live conversation is recorded" live-1 "${REC[agent_session_id]}"
eq "without scanning its session store" 0 "$(scans)"

PI_SESSION_ID=live-2 _record_agent_session mgr m
eq "a new conversation (/new, /clear) replaces it" live-2 "${REC[agent_session_id]}"

CLAUDE_CODE_SESSION_ID=leaked _record_agent_session mgr m
eq "another agent's variable does not" live-2 "${REC[agent_session_id]}"

REC=(agent claude worktree "$WT")
_record_agent_session mgr m
eq "with nothing published, the session store is scanned" scanned-id "${REC[agent_session_id]}"
_record_agent_session mgr m
eq "once" 1 "$(scans)"

# ─── which opencode conversation `recover` resumes ───────────────────

print "\n_agent_session_exists, opencode"
# The real ones: the stub above stands in for the lookup.
for f in _agent_session_for _agent_session_exists _opencode_too_old; do
	eval "$(sed -n "/^$f()/,/^}/p" "$SCRIPTS/tmux-apex.sh")"
done
# opencode answers $OC_SAYS and ends with $OC_RC.
mkdir -p "$TMPROOT/oc"
cat > "$TMPROOT/oc/opencode" <<'STUB'
#!/bin/sh
[ "$1" = --version ] && { echo "${OC_VERSION:-opencode v2.7.0}"; exit 0; }
echo "$*" >> "$OC_ASKED"
printf '%s\n' "$OC_SAYS"
exit "${OC_RC:-0}"
STUB
chmod +x "$TMPROOT/oc/opencode"
export OC_ASKED="$TMPROOT/oc/asked"
exists() { ( PATH="$TMPROOT/oc:$PATH"; _agent_session_exists opencode "$WT" ses_1 </dev/null && print yes || print no ) }
export OC_SAYS='{"data":{"id":"ses_1"}}' OC_RC=0
eq "one that opencode has can be resumed" yes "$(exists)"
eq "…which it was asked by id" "api get /api/session/ses_1" "$(<"$OC_ASKED")"
OC_SAYS='{"_tag":"SessionNotFoundError"}' OC_RC=1
eq "one that it does not have cannot" no "$(exists)"
# Taken for gone, the task would be started a second time.
OC_SAYS='' OC_RC=1
eq "one that it could not be asked about is not taken for gone" yes "$(exists)"
: > "$OC_ASKED"
eq "nor is one of opencode 1.x" yes "$(OC_VERSION=1.18.3 exists)"
eq "…which is not asked" "" "$(<"$OC_ASKED")"
eq "none is guessed, as a worker and its reviewer share the folder" "" "$(_agent_session_for opencode "$WT" 1 "" || true)"

print ""
print -- "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
