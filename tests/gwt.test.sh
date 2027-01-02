set -u
source "${0:A:h}/lib/hermetic.zsh"

emulate -L zsh

source "${0:A:h:h}/scripts/gwt.zsh"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

# A remote with an uppercase PR branch, cloned so it shows up as origin/<branch>.
TMP=$(mktemp -d "$TMPDIR/gwt-test.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
git init -q -b main "$TMP/remote"
git -C "$TMP/remote" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$TMP/remote" branch scratch/STRY1-thing
git -C "$TMP/remote" -c user.name=t -c user.email=t@t commit -q --allow-empty -m pr-commit
git -C "$TMP/remote" branch -f scratch/STRY1-thing
git -C "$TMP/remote" reset -q --hard HEAD~1
git clone -q "$TMP/remote" "$TMP/repo"
cd "$TMP/repo"

print "gwta keeps the case of an existing branch"
gwta scratch/STRY1-thing >/dev/null 2>&1
wt="$TMP/repo-scratch-stry1-thing"
[[ $(git -C "$wt" branch --show-current 2>/dev/null) == scratch/STRY1-thing ]] \
	&& ok "checks out origin's scratch/STRY1-thing as-is" \
	|| bad "checks out origin's scratch/STRY1-thing as-is" "got: $(git -C "$wt" branch --show-current 2>&1)"
[[ $(git -C "$wt" log -1 --format=%s 2>/dev/null) == pr-commit ]] \
	&& ok "worktree is on the PR's commit, not the default branch" \
	|| bad "worktree is on the PR's commit, not the default branch" "got: $(git -C "$wt" log -1 --format=%s 2>&1)"

print "gwta lowercases a new branch"
gwta "New Feature" >/dev/null 2>&1
[[ $(git -C "$TMP/repo-new-feature" branch --show-current 2>/dev/null) == new-feature ]] \
	&& ok "new branch is lowercased" \
	|| bad "new branch is lowercased" "got: $(git -C "$TMP/repo-new-feature" branch --show-current 2>&1)"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
