#!/usr/bin/env zsh
# Tests for scripts/lib/agent-adapter.sh — delta_agent_exec's refusal to launch
# an agent that has nothing to do (#68).
#
# The real function ends in `exec`, so every case runs in a subshell with a stub
# agent on PATH that records its argv to $STUB_LOG and exits 0 (or non-zero, to
# simulate "nothing to resume" and arm the fresh-session fallback).
#
# Run: tests/agent-adapter.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

LIB="${0:A:h:h}/scripts/lib/agent-adapter.sh"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-adapter-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
# The expected value is the RIGHT operand of [[ == ]], which is a glob pattern
# there — so it is quoted in every helper below. Unquoted, a stray `*` in agent
# output would make an assertion pass that should fail.
eq() {
	if [[ $3 == "$2" ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}
contains() {
	if [[ $3 == *"$2"* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}

BIN="$TMPROOT/bin"
mkdir -p "$BIN"
STUB_LOG="$TMPROOT/argv.log"

# pi: fails when asked to resume (nothing to resume here), succeeds otherwise —
# which is exactly the shape that arms the fresh-session fallback.
cat > "$BIN/pi" <<'STUB'
#!/usr/bin/env zsh
argv_str="${(j: :)@}"
print -r -- "${0:t}${argv_str:+ $argv_str}" >> "$STUB_LOG"
[[ ${1:-} == --continue ]] && exit 1
exit 0
STUB
chmod +x "$BIN/pi"
cp "$BIN/pi" "$BIN/claude"
cp "$BIN/pi" "$BIN/codex"
# opencode: `api` and `models` are asked before the TUI is started.
OC_LOG="$TMPROOT/opencode.log"
cat > "$BIN/opencode" <<'STUB'
#!/usr/bin/env zsh
case "${1:-}" in
	--version) print -r -- "${OC_VERSION:-opencode v2.7.0}"; exit 0 ;;
	models)    print -r -- "models in $PWD" >> "$OC_LOG"; print -l -- other/model prov/big prov/big/sub; exit 0 ;;
	api)
		print -r -- "$*" >> "$OC_LOG"
		[[ $2 != ${OC_FAIL:-none} ]] || { print -u2 -- "HTTP 500 oops"; exit 1 }
		[[ $2 != post ]] || print -r -- '{"data":{"id":"ses_new"}}'
		exit 0 ;;
esac
argv_str="${(j: :)@}"
print -r -- "${0:t}${argv_str:+ $argv_str}" >> "$STUB_LOG"
[[ ${1:-} == --continue ]] && exit 1
exit 0
STUB
chmod +x "$BIN/opencode"

# A refusal ends the pane's only command, so it pins the pane before printing.
# The stub records those writes; nothing else here talks to tmux.
TMUX_LOG="$TMPROOT/tmux.log"
cat > "$BIN/tmux" <<'STUB'
#!/usr/bin/env zsh
print -r -- "${(j: :)@}" >> "$TMUX_LOG"
exit 0
STUB
chmod +x "$BIN/tmux"
PATH="$BIN:$PATH"

# run [-a <agent>] <name>=<value>... — call delta_agent_exec with the given
# environment (every DELTA_AGENT_* var defaults to empty), printing
# "<status>|<stderr>".
run() {
	: > "$STUB_LOG"
	: > "$TMUX_LOG"
	: > "$OC_LOG"
	local agent=pi
	if [[ ${1:-} == -a ]]; then agent="$2"; shift 2; fi
	(
		export STUB_LOG TMUX_LOG OC_LOG
		export TMUX="/tmp/fake-tmux,1,0" TMUX_PANE="%7"
		export DELTA_AGENT_MODEL="" DELTA_AGENT_FLAGS="" DELTA_AGENT_SYSTEM=""
		export DELTA_AGENT_PROMPT="" DELTA_AGENT_DIR="$TMPROOT"
		export DELTA_AGENT_RESUME="" DELTA_AGENT_MANAGED=""
		local kv
		for kv in "$@"; do export "$kv"; done
		local st=0 err
		# ADAPTER_DIR swaps in a test-only adapter set after the library has
		# set its own.
		err=$( { source "$LIB"; DELTA_AGENT_LIBDIR="${ADAPTER_DIR:-$DELTA_AGENT_LIBDIR}"
			delta_agent_exec "$agent" } 2>&1 >/dev/null ) || st=$?
		print -r -- "$st|$err"
	)
}

print "delta_agent_exec: managed launch with no task"

out=$(run DELTA_AGENT_MANAGED=1)
eq   "refuses (exit 78)"            "78" "${out%%|*}"
contains "names both empty task inputs" "DELTA_AGENT_PROMPT and DELTA_AGENT_RESUME are both empty" "$out"
contains "points at the session env the task comes from" "CODING_AGENT_ISSUE / CODING_AGENT_PR" "$out"
contains "names the agent"               "managed agent 'pi'" "$out"
eq   "never invokes the agent"      "" "$(cat "$STUB_LOG")"
contains "pins the pane so the message can be read" \
	"set-option -p -t %7 remain-on-exit on" "$(cat "$TMUX_LOG")"
contains "flags the pane for a human" \
	"set-option -p -t %7 @agent_needs_attention 1" "$(cat "$TMUX_LOG")"
# The pane-scoped write above is the one `tmux-apex.sh status --json` reads back
# (_sopt resolves pane options for a member id); this one covers a bare-session
# target. Both are written, so both are asserted.
contains "flags the session too, for a bare-session target" \
	"set-option -t %7 @agent_needs_attention 1" "$(cat "$TMUX_LOG")"

out=$(run DELTA_AGENT_MANAGED=1 DELTA_AGENT_SYSTEM='you are managed')
eq   "a system prompt alone is still no task" "78" "${out%%|*}"
eq   "still never invokes the agent"          "" "$(cat "$STUB_LOG")"

print ""
print "delta_agent_exec: launches that do carry a task"

out=$(run DELTA_AGENT_MANAGED=1 DELTA_AGENT_PROMPT='GitHub issue #68.')
contains "a task prompt launches"       "pi GitHub issue #68." "$(cat "$STUB_LOG")"

out=$(run -a claude DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123)
contains "a resume id launches on an adapter that reads it" "--resume abc123" "$(cat "$STUB_LOG")"

# Every shipped adapter resumes one specific conversation, each in its own
# spelling, and never falls back to "whatever ran last here" — in a worktree a
# worker shares with its reviewer, that is a coin flip between the two.
typeset -A RESUME_ARGV=(
	pi       "pi --session abc123"
	codex    "codex resume abc123"
	opencode "opencode --session abc123"
)
for a in pi codex opencode; do
	out=$(run -a $a DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123)
	eq       "$a: launches a resume id"     "0|" "$out"
	contains "$a: with its own spelling"    "${RESUME_ARGV[$a]}" "$(cat "$STUB_LOG")"
done
out=$(run -a pi DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123 DELTA_AGENT_PROMPT='GitHub issue #68.')
eq "a resume id beats the task prompt" "pi --session abc123" "$(cat "$STUB_LOG")"

print ""
print "opencode: the conversation is made first, as the TUI takes no model and no instructions (#104)"

out=$(run -a opencode DELTA_AGENT_MANAGED=1 DELTA_AGENT_PROMPT='GitHub issue #68.' DELTA_AGENT_SYSTEM='you are "managed"' \
	DELTA_AGENT_MODEL='prov/big#high' DELTA_AGENT_FLAGS=--auto)
eq "it starts"                        "0|" "$out"
eq "opened with the prompt"           "opencode --auto --session ses_new --prompt GitHub issue #68." "$(cat "$STUB_LOG")"
eq "after waiting for the models, in the project" "models in ${TMPROOT:A}" "$(head -n 1 "$OC_LOG")"
body() { sed -n "s|^api $1 [^ ]* -d ||p" "$OC_LOG" }
eq "made in the project, with the model and its variant" \
	"$(jq -Sc . <<< '{"location":{"directory":"'$TMPROOT'"},"model":{"providerID":"prov","id":"big","variant":"high"}}')" \
	"$(body post | jq -Sc .)"
eq "with the instructions as instructions" 'you are "managed"' "$(body put | jq -r .value)"
contains "…of that conversation"      "/session/ses_new/instructions/" "$(cat "$OC_LOG")"

out=$(run -a opencode DELTA_AGENT_PROMPT=hi DELTA_AGENT_MODEL=prov/big/sub)
eq "a model id may have a slash, and none of the rest is sent" '{"providerID":"prov","id":"big/sub"}' "$(body post | jq -c .model)"
eq "without instructions none are put" "" "$(body put)"
out=$(run -a opencode DELTA_AGENT_PROMPT=hi)
eq "without either, opencode makes it itself" "opencode --prompt hi" "$(cat "$STUB_LOG")"

out=$(run -a opencode DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123 DELTA_AGENT_SYSTEM=sys DELTA_AGENT_MODEL=prov/big)
eq "a resumed one is not made anew"   "opencode --session abc123" "$(cat "$STUB_LOG")"
eq "…and gets the instructions again" sys "$(body put | jq -r .value)"

out=$(run -a opencode DELTA_AGENT_PROMPT=task DELTA_AGENT_SYSTEM=sys OC_FAIL=put)
eq "instructions that cannot be put go into the prompt" "opencode --session ses_new --prompt sys

task" "$(cat "$STUB_LOG")"

# What cannot be done is not left out in silence: the pane says so and is flagged.
refused() { # <name> <text> <name=value>...
	local name="$1" text="$2"; shift 2
	out=$(run -a opencode DELTA_AGENT_MANAGED=1 DELTA_AGENT_PROMPT=task DELTA_AGENT_SYSTEM=sys "$@")
	eq "$name: refuses"               "78" "${out%%|*}"
	contains "$name: says why"        "$text" "$out"
	eq "$name: does not start it"     "" "$(cat "$STUB_LOG")"
	contains "$name: flags the pane"  "@agent_needs_attention 1" "$(cat "$TMUX_LOG")"
}
refused "a model it does not have" "has no model 'prov/bi' here" DELTA_AGENT_MODEL=prov/bi
refused "a model without provider" "provider/model" DELTA_AGENT_MODEL=big
refused "a failed api call" "could not create a conversation: HTTP 500 oops" OC_FAIL=post
refused "a server of its own" "--standalone" DELTA_AGENT_FLAGS=--standalone
refused "opencode 1.x" "opencode 1.18.3 is too old: tmux-delta needs opencode 2.x" OC_VERSION=1.18.3

print ""
print "codex: a member has no part in the server that all codexes share (#125)"

# What `codex --help` lists: this one has the option, the stub above does not.
NEWER="$TMPROOT/newer"; mkdir -p "$NEWER"
cat > "$NEWER/codex" <<'STUB'
#!/usr/bin/env zsh
[[ ${1:-} == --help ]] && { print "      --no-daemon"; exit 0 }
print -r -- "codex ${(j: :)@}" >> "$STUB_LOG"
STUB
chmod +x "$NEWER/codex"
newer() { PATH="$NEWER:$PATH" run -a codex "$@" >/dev/null; cat "$STUB_LOG" }
eq "it is started with --no-daemon" "codex --model m --no-daemon GitHub issue #68." \
	"$(newer DELTA_AGENT_MANAGED=1 DELTA_AGENT_MODEL=m DELTA_AGENT_PROMPT='GitHub issue #68.')"
eq "and so it is resumed" "codex resume abc123 --no-daemon" "$(newer DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123)"
eq "not twice" "codex --no-daemon task" "$(newer DELTA_AGENT_MANAGED=1 DELTA_AGENT_FLAGS=--no-daemon DELTA_AGENT_PROMPT=task)"
eq "nor with --remote, which codex refuses" "codex --remote ws://h task" \
	"$(newer DELTA_AGENT_MANAGED=1 DELTA_AGENT_FLAGS='--remote ws://h' DELTA_AGENT_PROMPT=task)"
eq "a codex that a human opens is left alone" "codex task" "$(newer DELTA_AGENT_PROMPT=task)"
run -a codex DELTA_AGENT_MANAGED=1 DELTA_AGENT_PROMPT=task >/dev/null
eq "an older codex is not given an option it does not know" "codex task" "$(tail -n 1 "$STUB_LOG")"

print ""
print "delta_agent_exec: resume by id needs an adapter that reads it"

# The guard stays for the next adapter: one that ignores DELTA_AGENT_RESUME
# would attach to whatever conversation ran last in this directory instead.
ADAPTERS="$TMPROOT/adapters"; mkdir -p "$ADAPTERS/agents"
print -r -- 'delta_agent_argv() { agent_argv=("${DELTA_AGENT_PROMPT:---continue}") }' > "$ADAPTERS/agents/pi.sh"
out=$(ADAPTER_DIR="$ADAPTERS" run -a pi DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123)
eq       "refuses a resume id the adapter cannot honour" "78" "${out%%|*}"
contains "names the id that would be dropped" "DELTA_AGENT_RESUME=abc123" "$out"
eq       "never invokes the agent"            "" "$(cat "$STUB_LOG")"

# ...and a task prompt is the documented way out.
out=$(ADAPTER_DIR="$ADAPTERS" run -a pi DELTA_AGENT_MANAGED=1 DELTA_AGENT_RESUME=abc123 DELTA_AGENT_PROMPT='GitHub issue #68.')
eq "a task prompt makes the launch legal again" "0" "${out%%|*}"

print ""
print "delta_agent_exec: unmanaged human open"

# `o` on a plain session: nothing configured, resume fails, and a bare
# interactive agent in this directory is the intended result — not an error.
out=$(run)
eq   "resume is attempted then falls back" "pi --continue
pi" "$(cat "$STUB_LOG")"
eq   "no refusal"                          "0" "${out%%|*}"

# But dropping configuration that WAS supplied is an adapter bug, not a
# fallback: the fresh argv would strip the model the caller asked for.
print ""
print "delta_agent_exec: adapter drops configured inputs"

cat > "$TMPROOT/agents-empty.sh" <<'ADAPTER'
delta_agent_argv() {
	agent_argv=(--continue)
	agent_argv_fresh=()
	agent_argv_fresh_set=1
}
ADAPTER
out=$(
	: > "$STUB_LOG"
	(
		export STUB_LOG
		export DELTA_AGENT_MODEL="opus" DELTA_AGENT_FLAGS="" DELTA_AGENT_SYSTEM=""
		export DELTA_AGENT_PROMPT="" DELTA_AGENT_DIR="$TMPROOT"
		export DELTA_AGENT_RESUME="" DELTA_AGENT_MANAGED=""
		source "$LIB"
		DELTA_AGENT_LIBDIR="$TMPROOT/nonexistent"
		# Point the loader at the stub adapter by name.
		mkdir -p "$TMPROOT/lib/agents"
		cp "$TMPROOT/agents-empty.sh" "$TMPROOT/lib/agents/pi.sh"
		DELTA_AGENT_LIBDIR="$TMPROOT/lib"
		local st=0 err
		err=$( { delta_agent_exec pi } 2>&1 >/dev/null ) || st=$?
		print -r -- "$st|$err"
	)
)
eq   "refuses (exit 78)"                 "78" "${out%%|*}"
contains "says no configuration survived" "no configuration survived into pi.sh's fresh-session argv" "$out"
eq   "the resume attempt is all it ran"  "pi --continue" "$(cat "$STUB_LOG")"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
