#!/usr/bin/env zsh

# reap must not trust the cached PR state it inherits from _member_facts
# (github issue #50). The cache is only refreshed by whatever happened to run
# tmux-pr-status-refresh.sh last, so a member whose PR just merged can sit
# there reporting pr_state=OPEN indefinitely, and reap answers "Nothing to
# reap" for the exact member it exists to clean up.
#
# _reap_live_pr_state is the fix: reap re-reads PR state live for any
# candidate with a known PR number, and marks the state unknown — not
# silently falls back to the stale cache — when that lookup fails.
#
# With no PR number cached, it looks the PR up by branch (issue #107). That part
# runs the real `reap` (dry run only) against a stubbed tmux and gh.

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}

eval "$(sed -n '/^_reap_live_pr_state()/,/^}/p' "$SCRIPTS/tmux-apex.sh")"
(( ${+functions[_reap_live_pr_state]} )) || {
	print -u2 "apex-reap-pr-state.test.sh: could not extract _reap_live_pr_state from tmux-apex.sh"
	exit 1
}

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-reap-pr-state-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

BIN="$TMPROOT/bin"; mkdir -p "$BIN"
WT="$TMPROOT/wt"; mkdir -p "$WT"

facts_for() {  # facts_for <pr-number> <cached-pr-state>
	jq -nc --arg wt "$WT" --arg pn "$1" --arg ps "$2" \
		'{worktree:$wt, pr_number:$pn, pr_state:$ps, alive:true, spawned_at:"1000"}'
}

print "\n_reap_live_pr_state"

# No PR number and no branch: nothing to look up, and no gh call should even happen —
# a stub that errors on any invocation proves that.
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
echo "gh should not have been called: $*" >&2
exit 1
EOF
chmod +x "$BIN/gh"
out=$(PATH="$BIN:$PATH" _reap_live_pr_state "$(facts_for "" OPEN)")
eq "a member with no PR number is returned unchanged" OPEN \
	"$(print -r -- "$out" | jq -r '.pr_state')"
eq "…and is never marked unknown" false \
	"$(print -r -- "$out" | jq -r '.pr_state_unknown // false')"

# The bug itself: cache says OPEN, gh (the source of truth) says MERGED.
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
case "$*" in
	*"pr view"*) echo '{"state":"MERGED","closedAt":"2026-01-01T00:00:00Z"}' ;;
	*) exit 1 ;;
esac
EOF
chmod +x "$BIN/gh"
out=$(PATH="$BIN:$PATH" _reap_live_pr_state "$(facts_for 46 OPEN)")
eq "a live MERGED overrides a stale cached OPEN" MERGED \
	"$(print -r -- "$out" | jq -r '.pr_state')"
eq "…and is not marked unknown" false \
	"$(print -r -- "$out" | jq -r '.pr_state_unknown // false')"

# gh is unreachable: must not silently fall back to the stale cached state —
# that is the same bug wearing a different cause. It must come back unknown.
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$BIN/gh"
out=$(PATH="$BIN:$PATH" _reap_live_pr_state "$(facts_for 46 OPEN)")
eq "an unreachable gh does not fall back to the cached state" OPEN \
	"$(print -r -- "$out" | jq -r '.pr_state')"
eq "…and is marked unknown instead" true \
	"$(print -r -- "$out" | jq -r '.pr_state_unknown // false')"

# ─── no cached PR number (issue #107) ────────────────────────────────

print "\nreap with no PR number cached"

has() {
	if [[ $3 == *$2* ]]; then ok "$1"
	else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}

# HOME holds the PR cache, XDG_CACHE_HOME the apex state; both are throwaway.
export HOME="$TMPROOT/home" XDG_CACHE_HOME="$TMPROOT/cache" TMUX=fake-socket
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
MEMBERS="$XDG_CACHE_HOME/tmux-delta/apex/manager/members"
mkdir -p "$HOME" "$MEMBERS"

cat > "$BIN/tmux" <<'EOF'
#!/bin/sh
case "$1" in
display-message) echo manager ;;
show-option) [ "$5" = @apex_role ] && echo manager ;;
list-panes) printf 'team:%%1\nteam:%%2\n' ;;
esac
exit 0
EOF
# GH_PRS is what `pr list` answers; empty means the call fails.
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
case "$*" in
	"pr list --head fix-107 --state all"*) [ -n "$GH_PRS" ] && printf '%s\n' "$GH_PRS" ;;
	"pr view 50 "*) [ -n "$GH_VIEW" ] && printf '%s\n' "$GH_VIEW" ;;
	*) exit 1 ;;
esac
EOF
chmod +x "$BIN/tmux" "$BIN/gh"

# A worker on a pushed branch, and a reviewer sharing its worktree.
REPO="$TMPROOT/repo"
git init -q --bare "$TMPROOT/remote.git"
git init -q "$REPO"
git -C "$REPO" config user.email t@t
git -C "$REPO" config user.name t
git -C "$REPO" checkout -qb fix-107
git -C "$REPO" commit -q --allow-empty -m work
git -C "$REPO" remote add origin "$TMPROOT/remote.git"
git -C "$REPO" push -q origin fix-107
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)

for pane role in %1 worker %2 reviewer; do
	# Spawned 2026-01-01T00:00:00Z.
	jq -n --arg wt "$REPO" --arg role "$role" '{role:$role, worktree:$wt, spawned_at:1767225600}' \
		> "$MEMBERS/team:${pane}.json"
done

# The entry written at session start, before the PR existed.
source "$SCRIPTS/lib/pr-cache.sh"
pr_cache_write "$REPO" fix-107 '{"pr_number":null,"icons":""}'

reap() { GH_PRS="$1" PATH="$BIN:$PATH" "$SCRIPTS/tmux-apex.sh" reap 2>&1 }
AFTER=2026-02-01T00:00:00Z BEFORE=2025-12-01T00:00:00Z
pr() { print -r -- "{\"number\":$1,\"state\":\"$2\",\"headRefOid\":\"$3\",\"closedAt\":\"${4-$AFTER}\"}" }

out=$(reap "[$(pr 108 MERGED "$HEAD_SHA")]")
has "a merged worker with no cached PR number is found" "team:%1  — " "$out"
has "…as is the reviewer sharing its worktree" "team:%2  — " "$out"
has "…with the PR number looked up" "pr=#108" "$out"
has "…and both are offered" "2 member(s) finished" "$out"

out=$(reap "")
has "a failed lookup is reported as unknown" \
	"could not reach \`gh\` to confirm PR" "$out"
has "…for worker and reviewer alike" "Could not determine PR state for 2 member(s)" "$out"

eq "a member with no PR is left alone" "Nothing to reap." "$(reap "[]")"
eq "so is one with an open PR" "Nothing to reap." \
	"$(reap "[$(pr 108 OPEN "$HEAD_SHA")]")"
eq "an earlier merged PR on the same branch name is not this member's" \
	"Nothing to reap." "$(reap "[$(pr 50 MERGED 0000000000000000000000000000000000000000)]")"

# A reused branch with no new commit yet: the head matches the old PR.
eq "a PR closed before the member was spawned is not its own" \
	"Nothing to reap." "$(reap "[$(pr 50 MERGED "$HEAD_SHA" "$BEFORE")]")"
has "an unreadable close time is unknown" "Could not determine PR state for 2" \
	"$(reap "[$(pr 108 MERGED "$HEAD_SHA" "")]")"

# The same checks with a number already cached.
pr_cache_write "$REPO" fix-107 '{"pr_number":50,"state":"MERGED","icons":""}'
view() { print -r -- "{\"state\":\"MERGED\",\"closedAt\":\"$1\"}" }
eq "a cached PR closed before the spawn is not offered" \
	"Nothing to reap." "$(GH_VIEW=$(view "$BEFORE") reap "[]")"
has "…and the member's own PR is still looked up" "pr=#108" \
	"$(GH_VIEW=$(view "$BEFORE") reap "[$(pr 108 MERGED "$HEAD_SHA")]")"
has "a cached PR closed after the spawn is offered" "2 member(s) finished" \
	"$(GH_VIEW=$(view "$AFTER") reap "[]")"
has "a cached MERGED that gh cannot confirm is unknown, not offered" \
	"Could not determine PR state for 2" "$(reap "[]")"
has "a cached PR with an unreadable close time is unknown" \
	"Could not determine PR state for 2" "$(GH_VIEW=$(view "") reap "[]")"

for pane in %1 %2; do
	jq -n --arg wt "$REPO" '{role:"worker", worktree:$wt}' > "$MEMBERS/team:${pane}.json"
done
has "a member with no spawn time is unknown" "Could not determine PR state for 2" \
	"$(GH_VIEW=$(view "$AFTER") reap "[]")"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
