#!/usr/bin/env zsh
# Deleting the session you are in (the picker's ctrl-x and the M-x key, which
# share one path): a root repo is deleted with its folder once it has no linked
# worktrees; with worktrees it is refused; everything else goes the same way it
# always did.
#
# Only the root-delete block is sourced, with the prompts, tmux and the other
# delete paths stubbed; the real removal of worktrees is the picker's own.
#
# Run: tests/delete-here.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

PICKER="${0:A:h:h}/scripts/tmux-picker.sh"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

BLOCK=$(sed -n '/^_pause() {/,/^# ─── Worktree delete/p' "$PICKER" | sed '$d')
[[ $BLOCK == *_delete_root* && $BLOCK == *_delete_here* ]] && ok "extracted the root-delete block" \
	|| bad "extracted the root-delete block" "sed range did not reach both functions"

ROOT=$(mktemp -d "$TMPDIR/delete-here-test.XXXXXX"); trap 'rm -rf "$ROOT"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkrepo() { mkdir -p "$ROOT/$1" && git -C "$ROOT/$1" init -q -b main && git -C "$ROOT/$1" commit -q --allow-empty -m i }

# run <answer: y|n> <human: 1|0> <code> — the stubs print what they were asked.
run() {
	zsh -c '
		set -u
		emulate -L zsh
		HOME=/nonexistent
		source '"${(q)PICKER:h}"'/lib/git-changes.sh
		_HIST_FILE='"${(q)ROOT}"'/hist
		'"$BLOCK"'
		_has_human() { return $(( 1 - '"$2"' )) }
		_confirm() { print -r -- "CONFIRM: $1"; [[ '"$1"' == y ]] }
		_delete_session() { print -r -- "SESSION $1" }
		tmux() { case $1 in
			show-option) print -r -- "${OPT:-}" ;;
			has-session) return 1 ;;
			*) print -r -- "TMUX $*" ;; esac }
		'"$3"'
		print "rc=$?"
	' 2>&1 </dev/null
}

print "a root repo with no worktrees is deleted after a yes"
mkrepo solo; print -r -- $ROOT/solo > $ROOT/hist; print -r -- $ROOT/other >> $ROOT/hist
out=$(run n 1 "_delete_root $ROOT/solo")
[[ $out == *"CONFIRM: Delete repo 'solo' and everything in $ROOT/solo?"* ]] && ok "it asks, naming the folder" \
	|| bad "it asks, naming the folder" "got: $out"
[[ -d $ROOT/solo && $out == *Aborted* ]] && ok "a no deletes nothing" || bad "a no deletes nothing" "got: $out"
out=$(run y 1 "_delete_root $ROOT/solo solo")
[[ ! -e $ROOT/solo && $out == *"Repo deleted"* && $out == *"rc=0" ]] && ok "a yes removes the folder" \
	|| bad "a yes removes the folder" "got: $out"
[[ $(<$ROOT/hist) == $ROOT/other ]] && ok "and forgets it in the history" \
	|| bad "and forgets it in the history" "got: $(<$ROOT/hist)"

print "\nuncommitted changes and unpushed commits are shown first"
mkrepo dirty; touch $ROOT/dirty/new.txt
out=$(run n 1 "_delete_root $ROOT/dirty")
[[ $out == *"uncommitted changes"*"new.txt"* ]] && ok "uncommitted changes are listed" \
	|| bad "uncommitted changes are listed" "got: $out"
[[ $out == *"not on any remote"* ]] && ok "so are commits on no remote" \
	|| bad "so are commits on no remote" "got: $out"
[[ $out == *"CONFIRM"* ]] && ok "and it still asks" || bad "and it still asks" "got: $out"

print "\nlinked worktrees stop it"
mkrepo root
git -C $ROOT/root worktree add -q -b feat $ROOT/root-feat
git -C $ROOT/root worktree add -q -b feat2 $ROOT/root-feat2
out=$(run y 1 "_delete_root $ROOT/root")
[[ -d $ROOT/root && $out != *CONFIRM* ]] && ok "nothing is asked, nothing is deleted" \
	|| bad "nothing is asked, nothing is deleted" "got: $out"
[[ $out == *"Refusing to delete 'root'"*"2 worktree(s)"*"$ROOT/root-feat"*"$ROOT/root-feat2"*"rc=1" ]] \
	&& ok "it says why, lists them and fails" || bad "it says why, lists them and fails" "got: $out"
rm -rf $ROOT/root-feat $ROOT/root-feat2
out=$(run n 1 "_delete_root $ROOT/root")
[[ $out == *CONFIRM* ]] && ok "worktrees whose folder is gone do not count" \
	|| bad "worktrees whose folder is gone do not count" "got: $out"

print "\nit needs a human, and a plain repo checkout"
out=$(run y 0 "_delete_root $ROOT/root")
[[ -d $ROOT/root && $out == *"without a human"* && $out != *CONFIRM* ]] && ok "no tty or ASSUME_YES: refused" \
	|| bad "no tty or ASSUME_YES: refused" "got: $out"
mkdir -p $ROOT/nogit
out=$(run y 1 "_delete_root $ROOT/nogit")
[[ -d $ROOT/nogit && $out == *"not a plain repo"* ]] && ok "a folder that is not a repo root: refused" \
	|| bad "a folder that is not a repo root: refused" "got: $out"
out=$(run y 1 "_delete_root /nonexistent")
[[ $out == *"not a plain repo"* ]] && ok "so is a missing path" || bad "so is a missing path" "got: $out"

print "\nM-x goes through the same path as ctrl-x"
out=$(run y 1 "_delete_here mysess $ROOT/root")
[[ $out == *"SESSION session:mysess:$ROOT/root"* ]] && ok "it hands the session to _delete_session" \
	|| bad "it hands the session to _delete_session" "got: $out"
out=$(OPT=fromopt run y 1 "_delete_here")
[[ $out == *"SESSION session:fromopt:"* ]] && ok "reading session and path from the key's options" \
	|| bad "reading session and path from the key's options" "got: $out"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
