#!/usr/bin/env zsh
# scripts/tmux-delta-doctor.sh against stubbed tools and a stubbed tmux. PATH is
# only the stub directory, so "missing" is real: a tool is absent unless the
# case writes it.
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

DOCTOR="${0:A:h:h}/scripts/tmux-delta-doctor.sh"
ZSH=$(command -v zsh)

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

D=$(mktemp -d "$TMPDIR/doctor-test.XXXXXX"); trap 'rm -rf "$D"' EXIT
LOG="$D/tmux.log"

stub() { print -r -- "#!/bin/sh"$'\n'"$2" > "$D/bin/$1"; chmod +x "$D/bin/$1" }

# Every tool present, recent enough, and every setting right.
fresh() {
	rm -rf "$D/bin"; mkdir "$D/bin"; : > "$LOG"
	local t
	for t in zsh fzf git jq kubectl direnv nvim; do stub $t 'echo "$0"'; done
	stub gh 'exit ${GH_RC:-0}'
	stub node 'echo v22.3.0'
	for t in claude pi codex; do stub $t "echo $t-1.2.3"; done
	stub opencode 'echo "opencode v2.7.0"'
	stub tmux 'echo "$*" >> "$TLOG"
case "$1" in
	-V) echo "tmux ${TVER:-3.6a}" ;;
	display-message) echo "${TFMT-off|on|1|5|256,RGB,extkeys}" ;;
esac'
}

# run_doctor [VAR=value ...] — sets OUT and RC.
run_doctor() {
	OUT=$(env -i PATH="$D/bin" HOME="$D" TLOG="$LOG" "$@" "$ZSH" "$DOCTOR" 2>&1); RC=$?
}

# has <label> <text> — some line starts with <label> and contains <text>.
has() {
	local l
	for l in "${(@f)OUT}"; do [[ $l == "$1 "*"$2"* ]] && return 0; done
	return 1
}

# expect <desc> <rc> <label> <text> [VAR=value ...] — run, then check one line and the exit status.
expect() {
	local desc=$1 rc=$2 label=$3 text=$4; shift 4
	run_doctor "$@"
	if has "$label" "$text" && (( RC == rc )); then ok "$desc"
	else bad "$desc" "wanted '$label ... $text' and rc=$rc, got rc=$RC:"$'\n'"$OUT"; fi
}

# quiet <desc> <text> [VAR=value ...] — no warn/MISSING line mentions <text>.
quiet() {
	local desc=$1 text=$2; shift 2
	run_doctor "$@"
	if has warn "$text" || has MISSING "$text"; then bad "$desc" "$OUT"; else ok "$desc"; fi
}

print "everything present"
fresh
run_doctor TMUX=/x,1,0
if (( RC == 0 )) && ! has warn "" && ! has MISSING ""; then ok "all ok: no warn, no MISSING, exit 0"
else bad "all ok" "rc=$RC:"$'\n'"$OUT"; fi
has note "Nerd Font" && ok "Nerd Font hint is printed" || bad "Nerd Font hint" "$OUT"
has note "tmux-apex.sh doctor" && ok "points at the apex doctor" || bad "apex doctor pointer" "$OUT"

print "required tools: missing is MISSING and exits 1"
for t in tmux zsh fzf git jq; do
	fresh; rm "$D/bin/$t"
	expect "$t missing" 1 MISSING "$t not found" TMUX=/x,1,0
done

print "tmux version"
fresh
expect "3.4 is too old" 1 MISSING "too old" TVER=3.4
expect "3.5 is too old" 1 MISSING "too old" TVER=3.5
expect "3.6a passes" 0 ok "tmux 3.6a" TVER=3.6a
expect "a dev build passes" 0 ok "tmux master" TVER=master
expect "next-3.7 passes" 0 ok "tmux next-3.7" TVER=next-3.7
expect "4.0 passes" 0 ok "tmux 4.0" TVER=4.0

print "gh"
fresh
expect "logged in" 0 ok gh
expect "not logged in warns, exits 0" 0 warn "not logged in" GH_RC=1
stub gh 'case "$1" in --version) echo "gh version $GHVER (2025-01-01)"; echo "https://example.invalid" ;; esac'
expect "older than 2.46 warns, exits 0" 0 warn "gh version 2.45.0 (2025-01-01) is older than 2.46" GHVER=2.45.0
quiet "2.46 passes" "older than" GHVER=2.46.0
quiet "3.0 passes" "older than" GHVER=3.0.0
rm "$D/bin/gh"
expect "missing warns, exits 0" 0 warn "gh not found"

print "optional tools warn and say what they power"
fresh; rm "$D/bin/kubectl"; expect "kubectl" 0 warn "kube pill"
fresh; rm "$D/bin/direnv";  expect "direnv" 0 warn "KUBECONFIG"
fresh; rm "$D/bin/nvim";    expect "nvim" 0 warn "editor pane"
fresh
expect "DEV_EDITOR names the command checked" 0 warn "hx not found" DEV_EDITOR="hx --clean"
stub hx 'true'
quiet "DEV_EDITOR present is fine, nvim not needed" nvim DEV_EDITOR="hx --clean"

print "coding agents"
fresh
expect "version shown" 0 ok "claude claude-1.2.3"
rm "$D/bin/codex"
expect "an absent unselected agent is a note, not a warning" 0 note "codex not installed"
expect "the default agent (pi) is the one the dev layout uses" 0 ok "dev layout will launch pi"
rm "$D/bin/pi"
expect "default agent missing warns" 0 warn "dev layout will launch pi"
expect "CODING_AGENT=claude, installed" 0 ok "dev layout will launch claude" CODING_AGENT=claude
quiet "CODING_AGENT=claude does not need pi" "pi" CODING_AGENT=claude
rm "$D/bin/claude"
expect "CODING_AGENT=claude, missing" 0 warn "dev layout will launch claude" CODING_AGENT=claude
expect "CODING_AGENT with args checks the command" 0 warn "launch claude" CODING_AGENT="claude --foo"

print "opencode version"
fresh
expect "2.x is fine" 0 ok "opencode opencode v2.7.0"
stub opencode 'echo 1.18.3'
expect "1.x is not supported" 0 warn "opencode 1.18.3 is not supported (2.x is)"
stub opencode 'echo dev'
expect "an unreadable version says nothing" 0 ok "opencode dev"

print "node for pi"
fresh
expect "node 22 ok" 0 ok "node v22.3.0"
stub node 'echo v20.11.1'
expect "node 20 is too old for pi" 0 warn "needs Node ≥ 22"
rm "$D/bin/node"
expect "node missing warns when pi is installed" 0 warn "node not found"
rm "$D/bin/pi"
quiet "node is not checked without pi" node

print "tmux settings"
fresh
expect "detach-on-destroy on warns" 0 warn "detach-on-destroy = on" TMUX=/x,1,0 TFMT='on|on|1|5|256,RGB'
expect "no RGB warns" 0 warn "true colour = none" TMUX=/x,1,0 TFMT='off|on|1|5|256,extkeys'
expect "extended-keys off warns" 0 warn "extended-keys = off" TMUX=/x,1,0 TFMT='off|off|1|5|RGB'
expect "extended-keys always is fine" 0 ok "extended-keys = always" TMUX=/x,1,0 TFMT='off|always|1|5|RGB'
expect "mouse off warns" 0 warn "mouse = off" TMUX=/x,1,0 TFMT='off|on|0|5|RGB'
expect "status-interval 15 warns" 0 warn "status-interval = 15" TMUX=/x,1,0 TFMT='off|on|1|15|RGB'
expect "status-interval 0 warns" 0 warn "status-interval = 0" TMUX=/x,1,0 TFMT='off|on|1|0|RGB'
expect "status-interval 1 is fine" 0 ok "status-interval = 1" TMUX=/x,1,0 TFMT='off|on|1|1|RGB'
expect "no attached client skips the colour check" 0 note "true colour not checked" TMUX=/x,1,0 TFMT='off|on|1|5|'
fresh; stub tmux 'case "$1" in -V) echo "tmux 3.6a" ;; *) exit 1 ;; esac'
expect "an unreachable server skips the settings" 0 note "could not query" TMUX=/x,1,0

print "outside tmux"
fresh
expect "settings are skipped with a note" 0 note "not inside tmux"
grep -q display-message "$LOG" && bad "no tmux query outside tmux" "$(<$LOG)" || ok "no tmux query outside tmux"

print "read-only"
fresh
run_doctor TMUX=/x,1,0
extra=$(grep -vE '^(-V|display-message )' "$LOG") || :
[[ -z $extra ]] && ok "tmux is only asked its version and for formats" || bad "tmux was called to change something" "$extra"

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
