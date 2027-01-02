#!/usr/bin/env zsh

# The PR cache must expire on GNU and BSD alike (github issue #107). `stat` and
# `gh` are stubbed, HOME is a temp dir, and nothing touches a real tmux server.
#
# Run: tests/pr-cache.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pr-cache-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}

export HOME="$TMPROOT/home"; mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
STATBIN="$TMPROOT/statbin"; mkdir -p "$STATBIN"
REPO="$TMPROOT/repo"
git init -q "$REPO"
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$REPO" checkout -qb topic

source "$SCRIPTS/lib/pr-cache.sh"
pr_cache_write "$REPO" topic '{"pr_number":null,"icons":"","title":""}'
ENTRY=$(pr_cache_file "$REPO" topic)

# The scripts run under bash with `set -u`, so the age is read the same way.
age() {
	PATH="$STATBIN:$PATH" bash -c 'set -u; source "$1"; pr_cache_age "$2" topic' \
		_ "$SCRIPTS/lib/pr-cache.sh" "$REPO" 2>&1
}
stub_stat() { print -r -- "#!/bin/sh"$'\n'"$1" > "$STATBIN/stat"; chmod +x "$STATBIN/stat" }
# An mtime 500s in the past; a few seconds of slack for a slow runner.
aged() {
	local got=$(age)
	if [[ $got == <500-560> ]]; then ok "$1"
	else bad "$1" "expected about 500, got ${(qqq)got}"; fi
}
THEN=$(( $(date +%s) - 500 ))

print "\npr_cache_age"

stub_stat 'case "$1" in
-c) echo '$THEN' ;;
-f) echo "  File: \"$3\""; echo "    ID: 0 Namelen: 255"; exit 1 ;;
esac'
aged "GNU stat"

stub_stat 'case "$1" in
-f) echo '$THEN' ;;
*) echo "stat: illegal option -- c" >&2; exit 1 ;;
esac'
aged "BSD stat"

stub_stat 'echo "  File: nonsense"; exit 1'
eq "an unreadable age is stale" 999999 "$(age)"
stub_stat 'echo "not a number"'
eq "so is one that is not a number" 999999 "$(age)"

print "\npr_cache_key"

long="$TMPROOT/${(l:150::d:):-}"
[[ $(pr_cache_key "$long" old-branch) != "$(pr_cache_key "$long" new-branch)" ]] && same=no || same=yes
eq "in a long path each branch has its own entry" no "$same"
eq "…and the key still fits a file name" 1 "$(( $(pr_cache_key "$long" old-branch | wc -c) <= 120 ))"
eq "a short key is as before" _a_b_topic "$(pr_cache_key /a/b topic)"
[[ $(pr_cache_key /a/b feat/x) != "$(pr_cache_key /a/b feat_x)" ]] && same=no || same=yes
eq "branches that differ in a replaced character have their own entries" no "$same"

print "\nrefresh"

cat > "$BIN/tmux" <<'EOF'
#!/bin/sh
case "$*" in
	list-sessions*) echo team ;;
	*pane_current_path*) echo "$STUB_REPO" ;;
esac
exit 0
EOF
export GH_REFUSE="${SCRIPTS:h}/tests/lib/gh-refuse"
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
"$GH_REFUSE" "$@" || exit 1
case "$*" in
	"pr view --json"*) echo '{"number":108,"state":"OPEN","isDraft":true,"title":"t"}' ;;
	*) exit 1 ;;
esac
EOF
chmod +x "$BIN/tmux" "$BIN/gh"
export STUB_REPO="$REPO"

# Real `stat` from here on: backdate the entry past the 60s TTL.
touch -t 202001010000 "$ENTRY"
before=$(<"$ENTRY")
PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-git-status-refresh.sh" >/dev/null 2>&1
eq "the git status script leaves an expired entry to the PR script" \
	"$before" "$(<"$ENTRY")"

PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-pr-status-refresh.sh" >/dev/null 2>&1
eq "an expired entry is fetched again" 108 "$(jq -r '.pr_number' "$ENTRY")"

# What tmux-git-status-refresh.sh writes on a miss: new, but with no icons.
pr_cache_write "$REPO" topic '{"pr_number":108,"title":"t"}'
PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-pr-status-refresh.sh" >/dev/null 2>&1
eq "a new entry without icons is replaced" true "$(jq 'has("icons")' "$ENTRY")"

# tmux now records what the pill is set to.
cat > "$BIN/tmux" <<'EOF'
#!/bin/sh
case "$*" in
	list-sessions*) echo team ;;
	*pane_current_path*) echo "$STUB_REPO" ;;
	"set-option -t team @pr_icons "*) printf '%s' "$5" > "$PILL" ;;
esac
exit 0
EOF
export PILL="$TMPROOT/pill"
stub_gh_fail() { print -r -- "#!/bin/sh"$'\n'"echo '$1' >&2"$'\n'"exit 1" > "$BIN/gh" }

touch -t 202001010000 "$ENTRY"
before=$(<"$ENTRY")
stub_gh_fail 'error connecting to api.github.com'
PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-pr-status-refresh.sh" >/dev/null 2>&1
eq "a failed gh call keeps an expired entry" "$before" "$(<"$ENTRY")"
eq "…and its pill" "$(jq -r '.icons' "$ENTRY")" "$(cat "$PILL" 2>/dev/null)"

stub_gh_fail 'no pull requests found for branch "topic"'
PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-pr-status-refresh.sh" >/dev/null 2>&1
eq "gh saying there is no PR does replace it" null "$(jq '.pr_number' "$ENTRY")"

print "\nCI status"

# run <name> <status> [conclusion] [startedAt] [workflow]
run() {
	jq -cn --arg n "$1" --arg s "$2" --arg c "${3:-}" --arg t "${4:-2026-01-01T00:00:00Z}" --arg w "${5:-w}" \
		'{__typename:"CheckRun", name:$n, status:$s, conclusion:$c, startedAt:$t, workflowName:$w}'
}
context() { jq -cn --arg s "$1" '{__typename:"StatusContext", context:"ci/x", state:$s}' }
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
"$GH_REFUSE" "$@" || exit 1
case "$*" in
	"pr view --json"*statusCheckRollup*)
		[ -z "$NO_CHECKS_ACCESS" ] || { echo 'GraphQL: Resource not accessible by personal access token' >&2; exit 1; }
		cat "$PR_JSON" ;;
	"pr view --json"*) echo '{"number":108,"state":"OPEN","isDraft":true,"title":"t"}' ;;
	*) exit 1 ;;
esac
EOF
export PR_JSON="$TMPROOT/pr.json"
refresh() {
	touch -t 202001010000 "$ENTRY"
	PATH="$BIN:$PATH" bash "$SCRIPTS/tmux-pr-status-refresh.sh" >/dev/null 2>&1
}
# ci <desc> <status> <entry of the rollup>...
ci() {
	local desc=$1 want=$2; shift 2
	print -r -- "{\"number\":108,\"state\":\"OPEN\",\"isDraft\":true,\"statusCheckRollup\":[${(j:,:)@}]}" >"$PR_JSON"
	refresh
	eq "$desc" "$want" "$(jq -r '.ci_status' "$ENTRY")"
}

ci "no checks" none
for c in SUCCESS NEUTRAL SKIPPED; do ci "a run that ended $c" passing "$(run a COMPLETED $c)"; done
for c in FAILURE CANCELLED TIMED_OUT ACTION_REQUIRED STARTUP_FAILURE; do
	ci "a run that ended $c" failing "$(run a COMPLETED $c)"
done
ci "a run that ended STALE" pending "$(run a COMPLETED STALE)"
for c in QUEUED IN_PROGRESS WAITING PENDING REQUESTED; do ci "a run that is $c" pending "$(run a $c)"; done
ci "a status SUCCESS" passing "$(context SUCCESS)"
for c in FAILURE ERROR; do ci "a status $c" failing "$(context $c)"; done
for c in PENDING EXPECTED; do ci "a status $c" pending "$(context $c)"; done
ci "one failure among others" failing "$(run a COMPLETED SUCCESS)" "$(run b IN_PROGRESS)" "$(context FAILURE)"
ci "one unfinished among passes" pending "$(run a COMPLETED SUCCESS)" "$(context PENDING)"
icons=$(jq -r '.icons' "$ENTRY")
[[ $icons == *$'\xef\x80\x97'* ]] && ok "the pill has the CI icon" || bad "the pill has the CI icon" "${(qqqq)icons}"
# Every run counts, as in GitHub's own state.
old=2026-01-01T00:00:00Z new=2026-01-02T00:00:00Z
for c in FAILURE CANCELLED; do
	ci "a run that ended $c, with a later one of its name that passed" failing \
		"$(run a COMPLETED $c $old)" "$(run a COMPLETED SUCCESS $new)"
done
ci "a failed run, with a later one of its name that was skipped" failing \
	"$(run a COMPLETED FAILURE $old)" "$(run a COMPLETED SKIPPED $new)"
ci "a failed run, with one of its name not started yet" failing \
	"$(run a COMPLETED FAILURE $old)" "$(run a QUEUED '' 0001-01-01T00:00:00Z)"

export NO_CHECKS_ACCESS=1
pr_cache_write "$REPO" topic '{"pr_number":null,"icons":"","title":""}'
refresh
eq "a token that may not read checks still gets the PR" "108 none" "$(jq -r '"\(.pr_number) \(.ci_status)"' "$ENTRY")"
unset NO_CHECKS_ACCESS

print "\nthe stub refuses what gh 2.46.0 refuses"
for call in "pr checks --json bucket" "issue view 1 --json linkedPullRequests" "pr view 1" "issue view 1 --comments"; do
	"$GH_REFUSE" ${=call} 2>/dev/null
	eq "$call" 1 $?
done

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
