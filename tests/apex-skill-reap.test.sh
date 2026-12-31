#!/usr/bin/env zsh
# The delta-apex skill tells apex to reap after it merges, unprompted, and never
# to reach for --force on its own. Pins the wording so a rewrite cannot quietly
# put the human's sign-off back in as a step.
#
# Run: tests/apex-skill-reap.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
ROOT="${0:A:h:h}"
SKILL="$ROOT/skills/delta-apex/SKILL.md"

typeset -i FAIL=0
check() { if eval "$2"; then print -- "  ok   $1"; else print -u2 -- "  FAIL $1"; FAIL=$(( FAIL + 1 )); fi }

check "skill reaps after a merge without being asked" 'grep -q "After you merge a PR, reap without being asked" "$SKILL"'
check "reap section no longer asks the human first" '! sed -n "/^## Cleaning up/,/^## If pings stop/p" "$SKILL" | grep -q "tell the human what it found"'
check "skill forbids --force on its own" 'grep -q "Never pass \`--force\` on your own" "$SKILL"'
check "both merge paths point at the reap step" '(( $(grep -c "\"Cleaning up\"" "$SKILL") >= 2 ))'
(( FAIL == 0 )) || exit 1
