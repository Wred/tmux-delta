#!/usr/bin/env zsh
# Tests for tests/lib/hermetic.zsh: the caller's agent, tmux and home must not
# reach a suite, and every suite must source it.
#
# The caller is simulated: a zsh run through a symlink named `pi` is what the
# agent ancestry walk takes for pi, so this holds in CI, where no agent runs.
#
# Run: tests/hermetic.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
T=$(mktemp -d "${TMPDIR:-/tmp}/hermetic-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }

ln -s "$(command -v zsh)" "$T/pi"
ln -s "$(command -v zsh)" "$T/claude"

# What a suite sees. The trailing `:` keeps a named shell alive as a parent
# instead of exec'ing into its child.
cat > "$T/suite.zsh" <<EOF
source "$ROOT/tests/lib/hermetic.zsh"
source "$ROOT/scripts/lib/agent-session.sh"
print -r -- "agent=\$(delta_agent_self || print none)"
print -r -- "session=\$(delta_agent_session_id || print none)"
print -r -- "below=\$("$T/claude" -f -c 'source "$ROOT/scripts/lib/agent-session.sh"; delta_agent_self; :')"
print -r -- "vars=\${TMUX-}\${TMUX_PANE-}\${APEX_ROOT-}\${XDG_CACHE_HOME-}"
print -r -- "home=\$HOME"
print -r -- "stdin=\$(cat)"
EOF

out=$(print leaked | HOME="$T/real" TMUX=sock TMUX_PANE=%9 APEX_ROOT=/real \
	XDG_CACHE_HOME=/real PI_SESSION_ID=leaked CLAUDE_CODE_SESSION_ID=leaked \
	"$T/pi" -f -c "zsh -f $T/suite.zsh; :")
got() { print -r -- "$out" | sed -n "s/^$1=//p" }

print "a suite run by an agent"
eq "the agent above it is not found"      none   "$(got agent)"
eq "nor its conversation"                 none   "$(got session)"
eq "an agent the suite starts still is"   claude "$(got below)"
eq "tmux and apex variables are cleared"  ""     "$(got vars)"
eq "stdin is closed"                      ""     "$(got stdin)"
[[ $(got home) != "$T/real" ]] && ok "HOME is replaced" || bad "HOME is replaced" "$(got home)"
[[ ! -e $(got home) ]] && ok "…and removed on exit" || bad "…and removed on exit" "$(got home)"

print "\nevery suite"
line='source "${0:A:h}/lib/hermetic.zsh"'
missing=()
for f in "$ROOT"/tests/*.test.sh; do
	grep -qxF "$line" "$f" || missing+=(tests/${f:t})
done
if (( ! $#missing )); then ok "sources the preamble"
else bad "sources the preamble" "add this line, on its own, below the header comment of $missing:
       $line"; fi

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
