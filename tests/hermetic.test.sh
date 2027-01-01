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
ln -s "$(command -v zsh)" "$T/codex"

# What a suite sees. The trailing `:` keeps a named shell alive as a parent
# instead of exec'ing into its child.
cat > "$T/suite.zsh" <<EOF
source "$ROOT/tests/lib/hermetic.zsh"
source "$ROOT/scripts/lib/agent-session.sh"
# Every kind of subshell that calls exit. None may take the isolation with it.
x=\$(exit 0); (exit 0); exit 0 | :; { exit 0 } & wait
sleep 0.5
print -r -- "agent=\$(delta_agent_self || print none)"
print -r -- "session=\$(delta_agent_session_id || print none)"
print -r -- "below=\$("$T/claude" -f -c 'emulate zsh; source "$ROOT/scripts/lib/agent-session.sh"; delta_agent_self; :')"
# zsh run under a name that begins with c emulates csh, where that file does not
# parse: hence the emulate. "ran" tells a codex with nothing above it from a
# function that was never defined.
print -r -- "codex=\$("$T/codex" -f -c 'emulate zsh; source "$ROOT/scripts/lib/agent-session.sh"; delta_codex_caller && print -n ran; :')"
print -r -- "vars=\${TMUX-}\${TMUX_PANE-}\${APEX_ROOT-}\${XDG_CACHE_HOME-}"
print -r -- "home=\$HOME"
[[ -d \$HOME ]] && print "kept=yes"
print -r -- "stdin=\$(cat)"
# With the directory gone, tmux must still not fall back to the caller's server.
# The label is one nothing uses, so a fallback would find no server either.
[[ \$_hermetic == */dh.* ]] && rm -rf "\$_hermetic"
print -r -- "tmux=\$(tmux -L dh-probe-\$\$ list-sessions 2>&1)"
EOF

out=$(print leaked | HOME="$T/real" TMUX=sock TMUX_PANE=%9 APEX_ROOT=/real \
	XDG_CACHE_HOME=/real PI_SESSION_ID=leaked CLAUDE_CODE_SESSION_ID=leaked \
	"$T/pi" -f -c "zsh -f $T/suite.zsh; :")
got() { print -r -- "$out" | sed -n "s/^$1=//p" }

print "a suite run by an agent"
eq "the agent above it is not found"      none   "$(got agent)"
eq "nor its conversation"                 none   "$(got session)"
eq "an agent the suite starts still is"   claude "$(got below)"
eq "a codex it starts is not run by the one above" ran "$(got codex)"
eq "tmux and apex variables are cleared"  ""     "$(got vars)"
eq "stdin is closed"                      ""     "$(got stdin)"
[[ $(got home) != "$T/real" ]] && ok "HOME is replaced" || bad "HOME is replaced" "$(got home)"
eq "a subshell's exit leaves it in place"  yes    "$(got kept)"
[[ $(got tmux) == */dev/null/* ]] && ok "an unstubbed tmux fails, directory or not" \
	|| bad "an unstubbed tmux fails, directory or not" "$(got tmux)"

# The ways a suite ends that skip a zshexit hook. Each prints its directory.
print "\nthe directory is removed however the suite ends"
# removed <name> <suite body>
removed() {
	print -r -- "source \"$ROOT/tests/lib/hermetic.zsh\""$'\n''print -r -- ${HOME:h}'$'\n'"$2" > "$T/end.zsh"
	local dir i
	dir=$(zsh -f "$T/end.zsh" 2>/dev/null) || true
	for i in {1..50}; do [[ -e $dir ]] || break; sleep 0.1; done
	if [[ $dir == */dh.* && ! -e $dir ]]; then ok "$1"; else bad "$1" "left: $dir"; fi
}
removed "a passing suite"                  ':'
removed "err_return, failing last command" 'setopt err_return; (( 0 ))'
removed "err_return, aborting midway"      'setopt err_return; false; :'
removed "a failing command in its trap"    'setopt err_return; trap "false; :" EXIT'
removed "killed by TERM"                   'kill -TERM $$'

# The trap stops at its failing command, before the rm.
print -r -- "source \"$ROOT/tests/lib/hermetic.zsh\""'
setopt err_return
d=$(mktemp -d "$TMPDIR/made.XXXXXX"); print -r -- $d
trap "false; rm -rf ${(q)d}" EXIT' > "$T/made.zsh"
made=$(zsh -f "$T/made.zsh" 2>/dev/null) || true
for i in {1..50}; do [[ -e $made ]] || break; sleep 0.1; done
[[ $made == */dh.*/* && ! -e $made ]] && ok "and so is what it made, its own trap cut short" \
	|| bad "and so is what it made, its own trap cut short" "left: $made"

print "\nnothing is left running after a suite is killed"
# One process for each way of being found, and none of them by its name. The
# sleeps outlast the checks and end by themselves should one of those fail.
cat > "$T/running.zsh" <<EOF
source "$ROOT/tests/lib/hermetic.zsh"
cp "\$(whence -p perl)" "\$TMPDIR/prog"
# its command line, on a process that ignores TERM
perl -e '\$SIG{TERM} = "IGNORE"; sleep 60' "\$TMPDIR/arg" & print "arguments \$!" >> "$T/pids"
# its working directory, and what is below it
( cd "\$TMPDIR" && exec perl -e 'if (\$p = fork) { print "below \$p\n"; close STDOUT; sleep 60 } chdir "/"; sleep 60' >> "$T/pids" ) &
print "directory \$!" >> "$T/pids"
# its program
( cd / && exec -a prog "\$TMPDIR/prog" -e 'sleep 60' ) & print "program \$!" >> "$T/pids"
# a socket, bound by a path that no command line has
( cd / && SOCK="\$TMPDIR/s" exec perl -MIO::Socket::UNIX -e '\$s = IO::Socket::UNIX->new(Local => \$ENV{SOCK}, Listen => 1) or die; sleep 60' ) &
print "socket \$!" >> "$T/pids"
# One that only a name would tie to it, which must be left alone.
( cd / && exec perl -e 'sleep 60' hermetic-bystander ) & print "bystander \$!" >> "$T/pids"
for i in {1..50}; do [[ -S \$TMPDIR/s ]] && grep -q '^below' "$T/pids" && break; sleep 0.1; done
sleep 0.5
print -r -- \$_hermetic > "$T/dir"
kill -TERM \$\$
EOF
: > "$T/pids"
# Not through $(…), which would wait for the sleeps to end.
zsh -f "$T/running.zsh" >/dev/null 2>&1 || true
dir=$(<"$T/dir")
for i in {1..100}; do [[ -e $dir ]] || break; sleep 0.1; done
[[ $dir == */dh.* && ! -e $dir ]] && ok "the directory is removed" || bad "the directory is removed" "left: $dir"
typeset -A pid=($(<"$T/pids"))
# running <pid> — and not only waiting to be reaped.
running() { [[ $(ps -o stat= -p $1 2>/dev/null) == [^Z]* ]] }
# Only Linux tells what a process runs from and holds.
ways=(arguments)
[[ -r /proc/net/unix ]] && ways+=(directory below program socket)
for way in $ways; do
	if [[ -z ${pid[$way]-} ]]; then bad "found by its $way" "never started"
	elif running $pid[$way]; then bad "found by its $way" "still running: $pid[$way]"
	else ok "found by its $way"; fi
done
[[ -n ${pid[bystander]-} ]] && running $pid[bystander] && ok "another process is left alone" \
	|| bad "another process is left alone" "it was stopped"
for p in $pid; do kill -KILL $p 2>/dev/null || true; done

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
