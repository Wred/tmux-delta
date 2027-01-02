#!/usr/bin/env zsh
# A member whose PR was squash-merged stays reapable after other PRs land on the
# base (issue #127): its commits count as merged up to the PR's head. Anything
# after that head, anything uncommitted and anything unreadable still holds it.
# What a PR from a fork brought is on no branch of the remote, and is not held for
# that, merged or not (issue #173).
#
# Runs the real `reap` (dry run only) on real repositories, with a worker and a
# reviewer in one worktree, against a stubbed tmux and gh.

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-reap-merged-head-test.XXXXXX")
trap 'rm -rf "${TMPROOT:?}"' EXIT

# HOME holds the PR cache, XDG_CACHE_HOME the apex state; both are throwaway.
export HOME="$TMPROOT/home" XDG_CACHE_HOME="$TMPROOT/cache" TMUX=fake-socket
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
	GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
MEMBERS="$XDG_CACHE_HOME/tmux-delta/apex/manager/members"
BIN="$TMPROOT/bin"
mkdir -p "$HOME" "$MEMBERS" "$BIN"

cat > "$BIN/tmux" <<'EOF'
#!/bin/sh
case "$1" in
display-message) echo manager ;;
show-option) [ "$5" = @apex_role ] && echo manager ;;
list-panes) printf 'team:%%1\nteam:%%2\n' ;;
esac
exit 0
EOF
# `pr view 50` answers from $PR_JSON, through the query it was given as gh would.
# GH_NO_HEAD leaves the head out of the state read and makes the request for it
# alone fail. GH_HEAD_SAYS answers both with that head. Calls go to $GH_LOG.
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
[ "$1 $2 $3" = "pr view 50" ] || exit 1
echo "$*" >> "$GH_LOG"
q="" prev=""
for a in "$@"; do [ "$prev" = -q ] && q=$a; prev=$a; done
case "$*" in
	*headRefOid*)
		if [ -n "$q" ]; then
			[ -z "$GH_NO_HEAD" ] || exit 1
			[ -z "$GH_HEAD_SAYS" ] || { echo "$GH_HEAD_SAYS"; exit 0; }
		elif [ -n "$GH_NO_HEAD" ]; then
			exec jq -c 'del(.headRefOid)' "$PR_JSON"
		elif [ -n "$GH_HEAD_SAYS" ]; then
			exec jq -c --arg h "$GH_HEAD_SAYS" '.headRefOid = $h' "$PR_JSON"
		fi ;;
esac
jq -r "${q:-.}" "$PR_JSON"
EOF
chmod +x "$BIN/tmux" "$BIN/gh"
export PR_JSON="$TMPROOT/pr.json" GH_LOG="$TMPROOT/gh.log"

source "$SCRIPTS/lib/pr-cache.sh"

commit() {  # commit <repo> <file>
	print -r -- "$2" > "$1/$2"
	git -C "$1" add "$2"
	git -C "$1" commit -qm "$2"
}

# pr <state> <head>
pr() {
	jq -n --arg s "$1" --arg h "$2" \
		'{state:$s, headRefOid:$h, baseRefName:"main", closedAt:"2026-02-01T00:00:00Z"}' > "$PR_JSON"
}

# A worker's worktree with two pushed commits on `feature`, and the clone that
# plays GitHub. Sets REMOTE, WT, GITHUB and HEAD_SHA.
fixture() {
	local dir="$TMPROOT/$1"
	REMOTE="$dir/remote.git" WT="$dir/wt" GITHUB="$dir/github"
	git init -q --bare "$REMOTE"
	git -C "$REMOTE" symbolic-ref HEAD refs/heads/main
	git clone -q "$REMOTE" "$GITHUB" 2>/dev/null
	git -C "$GITHUB" checkout -qb main 2>/dev/null || true
	commit "$GITHUB" seed
	git -C "$GITHUB" push -q origin main
	git clone -q "$REMOTE" "$WT"
	git -C "$WT" checkout -qb feature
	commit "$WT" one
	commit "$WT" two
	git -C "$WT" push -q origin feature
	HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
	members feature
}

# members <branch> — a worker and a reviewer in $WT, whose PR is 50.
members() {
	command rm -f "$MEMBERS"/*.json(N)
	local pane role
	for pane role in %1 worker %2 reviewer; do
		# Spawned 2026-01-01T00:00:00Z.
		jq -n --arg wt "$WT" --arg role "$role" '{role:$role, worktree:$wt, spawned_at:1767225600}' \
			> "$MEMBERS/team:${pane}.json"
	done
	pr_cache_write "$WT" "$1" '{"pr_number":50,"state":"OPEN","icons":""}'
}

# Squash-merge `feature` the way GitHub does, delete the branch, and keep the
# PR's head under refs/pull.
squash_merge() {
	git -C "$GITHUB" fetch -q origin
	git -C "$GITHUB" merge -q --squash origin/feature >/dev/null
	git -C "$GITHUB" commit -qm "feature (#50)"
	git -C "$GITHUB" push -q origin main
	git -C "$REMOTE" update-ref refs/pull/50/head refs/heads/feature
	git -C "$GITHUB" push -q origin --delete feature
	pr MERGED "$(git -C "$REMOTE" rev-parse refs/pull/50/head)"
	git -C "$WT" fetch -q --prune origin
}

another_merge() {
	commit "$GITHUB" other
	git -C "$GITHUB" push -q origin main
	git -C "$WT" fetch -q origin
}

reap() { PATH="$BIN:$PATH" "$SCRIPTS/tmux-apex.sh" reap 2>&1 }

# offered <name> — worker and reviewer are both up for reaping.
offered() {
	local out=$(reap)
	if [[ $out == *"2 member(s) finished"* && $out != *HOLD* ]]; then ok "$1"
	else bad "$1" "expected both members to be offered, got: ${(qqq)out}"; fi
}
# held <name> <reason> — both are held for it.
held() {
	local out=$(reap)
	if [[ $out == *"team:%1  — HOLD: $2"* && $out == *"team:%2  — HOLD: $2"* ]]; then ok "$1"
	else bad "$1" "expected both members to be held for ${(qqq)2}, got: ${(qqq)out}"; fi
}

print "\nreap after a squash merge and another merge on top"

fixture merged
squash_merge
offered "a merged member is reapable"
another_merge
: > "$GH_LOG"
offered "…and still is once another PR has landed"
calls=$(wc -l < "$GH_LOG")
if (( calls == 2 )); then ok "with one gh call for each member"
else bad "with one gh call for each member" "made $calls"; fi

print uncommitted >> "$WT/one"
held "uncommitted changes hold it" "uncommitted changes"
git -C "$WT" checkout -q one

commit "$WT" three
held "one more commit after the PR's head holds it" "1 unpushed commit(s)"

fixture empty
squash_merge
git -C "$WT" commit -q --allow-empty -m later
held "…even one that changes nothing" "1 unpushed commit(s)"

# Nothing of the old branch is left: it starts again from the base.
fixture reused
squash_merge
another_merge
git -C "$WT" reset -q --hard origin/main
commit "$WT" again
held "a branch used again after its merge holds its new work" "1 unpushed commit(s)"

fixture behind
squash_merge
another_merge
git -C "$WT" reset -q --hard HEAD~1
offered "a worktree behind the PR's head is reapable"

print "\nthe PR's head is not in the local repository"

# Someone else adds to the PR before it merges, as "Update branch" does.
pushed_elsewhere() {
	git -C "$GITHUB" fetch -q origin
	git -C "$GITHUB" checkout -q -b feature origin/feature
	commit "$GITHUB" elsewhere
	git -C "$GITHUB" push -q origin feature
	git -C "$GITHUB" checkout -q main
	squash_merge
	another_merge
	! git -C "$WT" cat-file -e "$(jq -r .headRefOid "$PR_JSON")" 2>/dev/null ||
		bad "fixture" "the head is already local"
}

fixture elsewhere
pushed_elsewhere
offered "it is fetched"

fixture elsewhere-local
pushed_elsewhere
commit "$WT" mine
held "…and a commit it does not contain holds the member" "1 unpushed commit(s)"

fixture elsewhere-offline
pushed_elsewhere
git -C "$WT" remote set-url origin "$TMPROOT/gone.git"
held "a head that cannot be fetched holds the member" \
	"could not read the head of PR #50, so 2 commit(s) may or may not be merged"

print "\nthe PR's head cannot be read"

fixture unread
squash_merge
GH_NO_HEAD=1 offered "a member with nothing but the base's content is reapable"
another_merge
GH_NO_HEAD=1 held "…and held once the base has moved on" "could not read the head of PR #50"
# A name git would resolve is not a commit id.
GH_HEAD_SAYS=HEAD held "an answer that is no commit id is not used" "could not read the head of PR #50"

print "\nclosed without a merge"

fixture closed
git -C "$GITHUB" fetch -q origin
git -C "$GITHUB" push -q origin --delete feature
git -C "$WT" fetch -q --prune origin
pr CLOSED "$HEAD_SHA"
held "the PR's head does not count as merged" "2 unpushed commit(s)"

print "\na pull request from a fork"

# The same with PR 50 from a fork: $GITHUB, on `theirs`, plays the stranger, and $WT
# is the worktree that the picker makes.
fork_fixture() {
	local dir="$TMPROOT/$1"
	REMOTE="$dir/remote.git" GITHUB="$dir/github"
	git init -q --bare -b main "$REMOTE"
	git init -q -b main "$GITHUB"
	git -C "$GITHUB" remote add origin "$REMOTE"
	commit "$GITHUB" seed
	git -C "$GITHUB" push -q origin main
	git clone -q "$REMOTE" "$dir/repo"
	git -C "$GITHUB" checkout -qb theirs
	commit "$GITHUB" one
	commit "$GITHUB" two
	theirs_pushed CLOSED
	WT=$(cd "$dir/repo" && zsh -c 'source "$1/gwt.zsh"; source "$1/lib/fork-pr.sh"
		delta_fork_worktree 50 "$2" origin >&2; print -r -- "$delta_fork_wt"' _ "$SCRIPTS" "$HEAD_SHA")
	[[ -n $WT && $(git -C "$WT" rev-parse HEAD) == "$HEAD_SHA" ]] || bad "fixture" "no worktree at the PR's head"
	members fork-pr-50
}
# theirs_pushed <state> — the stranger pushes, and the PR is in that state then.
theirs_pushed() {
	git -C "$GITHUB" push -qf origin theirs:refs/pull/50/head
	HEAD_SHA=$(git -C "$GITHUB" rev-parse theirs)
	pr "$1" "$HEAD_SHA"
}

fork_fixture fork
offered "closed without a merge, its commits do not hold the worktree"
pr MERGED "$HEAD_SHA"
offered "nor after a merge"
print uncommitted >> "$WT/one"
held "uncommitted changes do" "uncommitted changes"
git -C "$WT" checkout -q one
commit "$WT" mine
held "and so does a commit of one's own" "1 unpushed commit(s)"
pr CLOSED "$HEAD_SHA"
held "also where the PR was closed" "1 unpushed commit(s)"
git -C "$WT" checkout -qb elsewhere
members elsewhere
held "and on another branch there" "1 unpushed commit(s)"

fork_fixture fork-moved
commit "$GITHUB" three
theirs_pushed CLOSED
offered "a PR that has moved on does not hold it"
git -C "$WT" pull -q --ff-only
commit "$GITHUB" four
theirs_pushed CLOSED
offered "nor do newer commits that were pulled"
git -C "$GITHUB" commit -q --amend -m rewritten
theirs_pushed CLOSED
offered "nor a PR whose newest commit was rewritten"

fork_fixture fork-rewritten
git -C "$GITHUB" reset -q --hard main
commit "$GITHUB" other
theirs_pushed CLOSED
offered "nor one that was rewritten as a whole"
commit "$WT" mine
held "but a commit of one's own on the old one does" "1 unpushed commit(s)"

fork_fixture fork-pruned
git -C "$WT" config -f "$(git -C "$WT" rev-parse --absolute-git-dir)/tmux-delta.config" \
	tmux-delta.forkHead 1234567890123456789012345678901234567890
offered "nor does a first head that git no longer has"

fork_fixture fork-offline
commit "$GITHUB" three
theirs_pushed CLOSED
git -C "$WT" pull -q --ff-only
git -C "$WT" remote set-url origin "$TMPROOT/gone.git"
held "what was pulled is held while the remote cannot be read" "1 unpushed commit(s)"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
