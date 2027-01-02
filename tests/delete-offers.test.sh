#!/usr/bin/env zsh
# M-x, ctrl-x and gwtrm offer no delete that cannot work: a folder that git has
# no work tree for (issue #200), and a locked worktree (issue #201). Every
# question is answered with yes, so that whatever were still offered would go.
#
# The real picker on real repositories, with a tmux server of its own.
#
# Run: tests/delete-offers.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

REPO="${0:A:h:h}"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
has()    { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }
hasnt()  { if [[ $3 != *$2* ]]; then ok "$1"; else bad "$1" "expected not to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi }
there() { [[ -e $2 ]] && ok "$1" || bad "$1" "gone: $2" }

REAL_TMUX=$(command -v tmux) || { bad "tmux is installed" "not on PATH"; exit 1 }

TMPROOT=$(mktemp -d "$TMPDIR/do.XXXXXX") || exit 1
[[ $TMPROOT == "$TMPDIR"/do.* ]] || exit 1
TMPROOT=${TMPROOT:A}
mkdir -p "$TMPROOT/bin" || exit 1
SOCK="$TMPROOT/s"
print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$TMPROOT/bin/tmux"
chmod +x "$TMPROOT/bin/tmux"
export PATH="$TMPROOT/bin:$PATH" XDG_CACHE_HOME="$TMPROOT/cache"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# By pid: the server on our own socket, and no other.
cleanup() {
	local pid=$(tmux display-message -p '#{pid}' 2>/dev/null)
	[[ $pid != <-> ]] || kill $pid
	rm -rf "${TMPROOT:?}"
}
trap cleanup EXIT
cd "$TMPROOT" || exit 1

tmux new-session -d -s main -x 200 -y 40 'sleep 300'
# yes <args…> — the picker, with a yes to all it asks.
yes_to() { TMUX_DELTA_ASSUME_YES=1 "$REPO/scripts/tmux-picker.sh" "$@" 2>&1 }
session() { tmux has-session -t '=x' 2>/dev/null || tmux new-session -d -s x 'sleep 300' }
alive() { tmux has-session -t '=x' 2>/dev/null }

# ── folders git has no work tree for ─────────────────────────────────
git init -q -b main origin-repo && git -C origin-repo commit -q --allow-empty -m i || exit 1
# The layout with the repository in .bare, and a worktree beside it.
mkdir proj && git clone -q --bare origin-repo proj/.bare || exit 1
print 'gitdir: ./.bare' > proj/.git
git -C proj/.bare worktree add -q -b w "$TMPROOT/proj/w" main || exit 1
mkdir proj/docs proj/.bare/mine
print work > proj/notes; print work > proj/docs/notes; print work > proj/.bare/mine/notes
# A checkout that has core.bare=true beside its files.
git init -q -b main cb && git -C cb commit -q --allow-empty -m i || exit 1
mkdir cb/sub; print work > cb/sub/notes; git -C cb config core.bare true
mkdir origin-repo/.git/mine; print work > origin-repo/.git/mine/notes

# offers_kill <folder> <what it is said to be> <a file that must stay>
offers_kill() {
	local dir="$TMPROOT/$1" out how
	local -a args
	for how in --delete-here --delete-session; do
		session
		case $how in
			--delete-here) args=($how x "$dir") ;;
			*) args=($how "session:x:$dir") ;;
		esac
		# Unanswered: what it asks. Then with a yes: what that does.
		out=$("$REPO/scripts/tmux-picker.sh" "${args[@]}" 2>&1)
		has "$1, $how: asks about the session" "Kill session 'x'? [y/N]" "$out"
		hasnt "$1, $how: offers no worktree" "Remove worktree" "$out"
		hasnt "$1, $how: nor a repo" "Delete repo" "$out"
		out=$(yes_to "${args[@]}")
		has "$1, $how: says what it is" "'$dir' is $2, not a worktree. Only its session can be closed from here." "$out"
		alive && bad "$1, $how: the session goes" "$out" || ok "$1, $how: the session goes"
		there "$1, $how: the file stays" "$TMPROOT/$3"
	done
}
print "a .bare layout"
offers_kill proj "the project folder of a bare repository" proj/notes
offers_kill proj/docs "in the project folder of a bare repository" proj/docs/notes
offers_kill proj/.bare "a git directory or in one" proj/.bare/HEAD
offers_kill proj/.bare/mine "a git directory or in one" proj/.bare/mine/notes
there "the worktree beside them stays" "$TMPROOT/proj/w/.git"

print "\ncore.bare=true beside files"
offers_kill cb "in a checkout that git takes for bare (core.bare=true)" cb/sub/notes
offers_kill cb/sub "in a checkout that git takes for bare (core.bare=true)" cb/sub/notes
there "the repository stays" "$TMPROOT/cb/.git/HEAD"

print "\ninside the .git of a checkout"
offers_kill origin-repo/.git/mine "a git directory or in one" origin-repo/.git/mine/notes

print "\na worktree in a .bare layout still goes"
session
out=$("$REPO/scripts/tmux-picker.sh" --delete-here x "$TMPROOT/proj/w" 2>&1)
has "it is offered" "Remove worktree 'w'" "$out"
# From the folder, as the popup of M-x is.
out=$(cd "$TMPROOT/proj/w" && yes_to --delete-here x "$TMPROOT/proj/w")
[[ ! -e $TMPROOT/proj/w ]] && ok "and removed" || bad "and removed" "$out"

# ── a locked worktree ────────────────────────────────────────────────
print "\na locked worktree"
git init -q -b main repo && git -C repo commit -q --allow-empty -m i || exit 1
wt="$TMPROOT/a locked one"
git -C repo worktree add -q -b held "$wt" || exit 1
git -C repo worktree lock --reason 'on a disk' "$wt"
admin=$(git -C "$wt" rev-parse --absolute-git-dir)
said="Not removing $wt: the worktree is locked (on a disk)."
unlock="unlock it with: git -C ${(q)wt} worktree unlock ${(q)wt}"
# locked <what> <out>
locked() {
	has "$1: says why" "$said" "$2"
	has "$1: and how to unlock it" "$unlock" "$2"
	hasnt "$1: asks nothing" "[y/N]" "$2"
	hasnt "$1: offers no removal" "Remove worktree" "$2"
	there "$1: the worktree stays" "$wt/.git"
	there "$1: still locked" "$admin/locked"
	has "$1: the branch stays" held "$(git -C repo branch --list held)"
}
session
for how in --delete-wt --delete-session --delete-here; do
	case $how in
		--delete-wt) args=($how "wt:$wt") ;;
		--delete-session) args=($how "session:x:$wt") ;;
		--delete-here) args=($how x "$wt") ;;
	esac
	out=$(yes_to "${args[@]}")
	locked "$how" "$out"
	# As ctrl-x runs it, from a terminal or not, and with no yes given.
	out=$("$REPO/scripts/tmux-picker.sh" "${args[@]}" 2>&1)
	locked "$how, unanswered" "$out"
done
alive && ok "the session stays" || bad "the session stays" "gone"
for flag in '' -f -y; do
	out=$(cd repo && zsh -fc 'source "$1/scripts/gwt.zsh"; shift; gwtrm "$@"' x "$REPO" ${=flag} "$wt" 2>&1)
	rc=$?
	locked "gwtrm $flag" "$out"
	(( rc )) && ok "gwtrm $flag: fails" || bad "gwtrm $flag: fails" "rc=$rc"
done

# What was printed is what unlocks it.
eval "${out##*unlock it with: }"
[[ ! -e $admin/locked ]] && ok "the command given unlocks it" || bad "the command given unlocks it" "$out"
out=$(cd repo && yes_to --delete-wt "wt:$wt")
[[ ! -e $wt ]] && ok "and then it goes" || bad "and then it goes" "$out"

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
