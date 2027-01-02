#!/usr/bin/env zsh
# The question before a delete says when it could not check for uncommitted
# changes, and why, so that it never looks like the one for a clean worktree
# (issue #181): M-x, ctrl-x, M-d and gwtrm, and `reap`'s way in. With a broken
# index, a .git that cannot be read and no git at all.
#
# Run: tests/unchecked-delete.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

REPO="${0:A:h:h}"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }
has()    { if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi }
hasnt()  { if [[ $3 != *$2* ]]; then ok "$1"; else bad "$1" "expected not to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi }

REAL_TMUX=$(command -v tmux) || { bad "tmux is installed" "not on PATH"; exit 1 }

TMPROOT=$(mktemp -d "$TMPDIR/ud.XXXXXX") || exit 1
[[ $TMPROOT == "$TMPDIR"/ud.* ]] || exit 1
TMPROOT=${TMPROOT:A}
mkdir -p "$TMPROOT/bin" "$TMPROOT/nogit" || exit 1
SOCK="$TMPROOT/s" OUTER="$TMPROOT/o"

print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' \"\$@\"" > "$TMPROOT/bin/tmux"
chmod +x "$TMPROOT/bin/tmux"
export PATH="$TMPROOT/bin:$PATH" XDG_CACHE_HOME="$TMPROOT/cache"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# Everything the picker needs, but git.
for t in sh zsh awk sed cat rm mv mkdir rmdir basename dirname sleep tr grep head cut wc find date; do
	ln -s "$(whence -p $t)" "$TMPROOT/nogit/$t"
done
cp "$TMPROOT/bin/tmux" "$TMPROOT/nogit/tmux"

# chmod holds nobody back who is root.
typeset -a KINDS=(broken nogit)
(( UID == 0 )) || KINDS+=(unreadable)

cleanup() {
	"$REAL_TMUX" -S "$OUTER" kill-server 2>/dev/null
	tmux kill-server 2>/dev/null
	chmod -R u+rwX "${TMPROOT:?}" 2>/dev/null
	rm -rf "${TMPROOT:?}"
}
trap cleanup EXIT

mkrepo() { git init -q -b main "$1" && git -C "$1" commit -q --allow-empty -m i }
# make <name> — a repo with a linked worktree, <name>-wt.
make() { mkrepo "$TMPROOT/$1" && git -C "$TMPROOT/$1" worktree add -q -b "f-$1" "$TMPROOT/$1-wt" }
# spoil <kind> <worktree or repo>
spoil() {
	case $1 in
		broken) print junk > "$(git -C "$2" rev-parse --absolute-git-dir)/index" ;;
		unreadable) chmod 000 "$2/.git" ;;
	esac
}
# why <kind> — what the question then gives as the reason.
why() {
	case $1 in
		broken) print index ;;
		unreadable) print -n '' ;;
		nogit) print 'git was not found' ;;
	esac
}
UNSURE='Could not check for uncommitted changes'
# picker <kind> <args…> — from outside any terminal, so a question gets "no".
picker() {
	local kind=$1; shift
	if [[ $kind == nogit ]]; then
		PATH="$TMPROOT/nogit" "$REPO/scripts/tmux-picker.sh" "$@" 2>&1
	else
		"$REPO/scripts/tmux-picker.sh" "$@" 2>&1
	fi
}

tmux -f /dev/null new-session -d -s main -x 200 -y 40 'sleep 300'

# ── the picker: ctrl-x and M-x ───────────────────────────────────────
for kind in $KINDS; do
	print "a linked worktree, $kind"
	make $kind
	wt="$TMPROOT/$kind-wt"
	spoil $kind "$wt"
	for how in "--delete-wt wt:$wt" "--delete-session session:x:$wt" "--delete-here x $wt"; do
		out=$(picker $kind ${(z)how})
		has "${how%% *} says it could not check" "$UNSURE: " "$out"
		has "${how%% *} says why" "$(why $kind)" "$out"
		has "${how%% *} still asks, and no is the default" "[y/N] n" "$out"
		[[ -d $wt ]] && ok "${how%% *} removes nothing" || bad "${how%% *} removes nothing" "$out"
	done
	# reap answers yes by itself, with and without --force.
	for keep in 1 ''; do
		out=$(TMUX_DELTA_ASSUME_YES=1 TMUX_DELTA_KEEP_SESSION=1 TMUX_DELTA_KEEP_CHANGES=$keep picker $kind --delete-wt "wt:$wt")
		rc=$?
		has "reap (keep=${keep:-0}) is refused" "Not removing $wt" "$out"
		[[ -d $wt && $rc -ne 0 ]] && ok "and the worktree stays" || bad "and the worktree stays" "rc=$rc $out"
	done
done

print "a clean worktree and a dirty one"
make clean
out=$(picker clean --delete-wt "wt:$TMPROOT/clean-wt")
hasnt "clean: nothing about a check" "$UNSURE" "$out"
hasnt "clean: nothing about changes" "uncommitted" "$out"
: > "$TMPROOT/clean-wt/new"
out=$(picker dirty --delete-wt "wt:$TMPROOT/clean-wt")
has "dirty: the changes are listed" "worktree has uncommitted changes" "$out"
hasnt "dirty: nothing about a check" "$UNSURE" "$out"

print "a folder that is no repository"
mkdir "$TMPROOT/plain"
out=$(picker clean --delete-session "session:x:$TMPROOT/plain")
hasnt "nothing about a check" "$UNSURE" "$out"

if (( UID != 0 )); then
	print "a .git that cannot be read, inside another repository"
	mkrepo "$TMPROOT/around"; mkrepo "$TMPROOT/around/in"; chmod 000 "$TMPROOT/around/in/.git"
	out=$(picker clean --delete-session "session:x:$TMPROOT/around/in")
	has "is not taken for the clean one around it" "$UNSURE: cannot read $TMPROOT/around/in/.git" "$out"
	hasnt "which is not offered for delete" "Delete repo" "$out"
fi

# ── at a terminal: a root repo, and Enter ────────────────────────────
print "a root repo with a broken index, asked at a terminal"
mkrepo "$TMPROOT/root"; spoil broken "$TMPROOT/root"
tmux new-session -d -s ask -x 200 -y 40 "cd '$TMPROOT' && '$REPO/scripts/tmux-picker.sh' --delete-here ask '$TMPROOT/root'; : > '$TMPROOT/answered'; sleep 300"
screen() { tmux capture-pane -p -t ask: }
for i in {1..100}; do [[ $(screen) == *'[y/N]'* ]] && break; sleep 0.1; done
has "it says so above the question" "$UNSURE: " "$(screen)"
tmux send-keys -t ask: Enter
for i in {1..100}; do [[ -e $TMPROOT/answered ]] && break; sleep 0.1; done
[[ -e $TMPROOT/answered && -d $TMPROOT/root ]] && ok "Enter deletes nothing" || bad "Enter deletes nothing" "$(screen)"
tmux kill-session -t ask

# git status is clean here, and git log fails.
print "a root repo whose commits on no remote cannot be listed"
mkrepo "$TMPROOT/refs"; print 1111111111111111111111111111111111111111 > "$TMPROOT/refs/.git/refs/heads/gone"
rm -f "${TMPROOT:?}/answered"
tmux new-session -d -s ask -x 200 -y 40 "cd '$TMPROOT' && '$REPO/scripts/tmux-picker.sh' --delete-here ask '$TMPROOT/refs'; : > '$TMPROOT/answered'; sleep 300"
for i in {1..100}; do [[ $(screen) == *'[y/N]'* ]] && break; sleep 0.1; done
has "it says so above the question, and why" "Could not check for commits that are not on any remote: bad object" "$(screen)"
hasnt "and nothing about the changes, which it could check" "$UNSURE" "$(screen)"
tmux send-keys -t ask: Enter
for i in {1..100}; do [[ -e $TMPROOT/answered ]] && break; sleep 0.1; done
[[ -e $TMPROOT/answered && -d $TMPROOT/refs ]] && ok "Enter deletes nothing" || bad "Enter deletes nothing" "$(screen)"
tmux kill-session -t ask

# ── gwtrm ────────────────────────────────────────────────────────────
print "gwtrm at a terminal"
make typed; spoil broken "$TMPROOT/typed-wt"
rm -f "${TMPROOT:?}/answered"
tmux new-session -d -s ask -x 200 -y 40 "cd '$TMPROOT/typed' && zsh -fc 'source \"$REPO/scripts/gwt.zsh\"; gwtrm \"$TMPROOT/typed-wt\"'; : > '$TMPROOT/answered'; sleep 300"
for i in {1..100}; do [[ $(screen) == *'[y/N]'* ]] && break; sleep 0.1; done
has "it says so above the question" "$UNSURE: " "$(screen)"
tmux send-keys -t ask: Enter
for i in {1..100}; do [[ -e $TMPROOT/answered ]] && break; sleep 0.1; done
[[ -e $TMPROOT/answered && -d $TMPROOT/typed-wt ]] && ok "Enter removes nothing" || bad "Enter removes nothing" "$(screen)"
tmux kill-session -t ask

# ── M-d ──────────────────────────────────────────────────────────────
print "session_kill (M-d)"
# The plugin as it is, with scripts that do nothing but the one the key runs.
PLUGIN="$TMPROOT/plugin"
mkdir -p "$PLUGIN/scripts/lib"
cp "$REPO/tmux-delta.tmux" "$PLUGIN/"
cp "$REPO"/scripts/lib/*.sh "$PLUGIN/scripts/lib/"
for s in ${(u)${(f)"$(grep -o '[A-Za-z0-9_-]*\.sh' "$REPO/tmux-delta.tmux")"}}; do
	print '#!/bin/sh' > "$PLUGIN/scripts/$s"
	chmod +x "$PLUGIN/scripts/$s"
done
cp "$REPO/scripts/tmux-safe-to-kill.sh" "$PLUGIN/scripts/"
tmux set-option -g detach-on-destroy off
tmux set-option -g @tmux_delta_keys on
"$PLUGIN/tmux-delta.tmux" >/dev/null 2>&1
"$REAL_TMUX" -S "$OUTER" -f /dev/null new-session -d -x 250 -y 40 "env -u TMUX '$REAL_TMUX' -S '$SOCK' attach -t main"
for i in {1..50}; do [[ -n $(tmux list-clients) ]] && break; sleep 0.1; done
client=$(tmux list-clients -F '#{client_name}')
alive() { tmux has-session -t "=$1" 2>/dev/null }
# kill_key <session> <folder> — M-d there; prints the question, if one came.
kill_key() {
	local i screen
	tmux new-session -d -s $1 -c "$2" 'sleep 300'
	for i in {1..100}; do [[ $(tmux display-message -p -t $1: '#{pane_current_path}') == $2 ]] && break; sleep 0.05; done
	tmux switch-client -c "$client" -t "=$1"
	tmux send-keys -K -c "$client" M-d
	for i in {1..50}; do
		alive $1 || return 0
		screen=$("$REAL_TMUX" -S "$OUTER" capture-pane -p)
		[[ $screen != *'kill session? (y/n)'* ]] || { print -r -- ${(M)${(f)screen}:#*kill session*}; return 0 }
		sleep 0.1
	done
}
# keep <session> — answer with Enter, which must not kill.
keep() {
	tmux send-keys -K -c "$client" Enter
	sleep 0.5
	alive $1 && ok "$1: Enter kills nothing" || bad "$1: Enter kills nothing" "the session is gone"
}
for kind in ${KINDS:#nogit}; do
	make "key-$kind"; spoil $kind "$TMPROOT/key-$kind-wt"
	out=$(kill_key $kind "$TMPROOT/key-$kind-wt")
	has "$kind: says it could not check" "$UNSURE (" "$out"
	has "$kind: says why" "$(why $kind)" "$out"
	keep $kind
done
if (( UID != 0 )); then
	mkrepo "$TMPROOT/key-root"; chmod 000 "$TMPROOT/key-root/.git"
	out=$(kill_key rootdir "$TMPROOT/key-root")
	has "an unreadable .git directory is not a clean one" "$UNSURE (cannot read " "$out"
	keep rootdir
fi

make key-dirty; : > "$TMPROOT/key-dirty-wt/new"
out=$(kill_key dirty "$TMPROOT/key-dirty-wt")
has "dirty: says so" "Uncommitted changes, kill session?" "$out"
hasnt "dirty: nothing about a check" "$UNSURE" "$out"
keep dirty
make key-clean
kill_key clean "$TMPROOT/key-clean-wt" >/dev/null
alive clean && bad "clean: killed without a question" "still there" || ok "clean: killed without a question"

# The reason of the last time is not shown when the script cannot run.
mv "$PLUGIN/scripts/tmux-safe-to-kill.sh" "$TMPROOT/aside"
tmux switch-client -c "$client" -t "=dirty"
tmux send-keys -K -c "$client" M-d
sleep 1
out=$("$REAL_TMUX" -S "$OUTER" capture-pane -p)
has "no script: could not check" "$UNSURE, kill session?" "$out"
keep dirty
mv "$TMPROOT/aside" "$PLUGIN/scripts/tmux-safe-to-kill.sh"

tmux set-environment -g PATH "$TMPROOT/nogit"
out=$(kill_key without_git "$TMPROOT/key-clean-wt")
has "no git: says why" "$UNSURE (git was not found)" "$out"
keep without_git

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
