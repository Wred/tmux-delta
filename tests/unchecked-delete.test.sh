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

# A .git that git passes over: it says there is no repository, or, inside one,
# answers for the one around it.
print "a damaged .git"
mkrepo "$TMPROOT/hurt"; : > "$TMPROOT/hurt/.git/HEAD"; : > "$TMPROOT/hurt/new"
out=$(picker clean --delete-session "session:x:$TMPROOT/hurt")
has "is not taken for no repository" "$UNSURE: not a git repository" "$out"
mkrepo "$TMPROOT/holds"; print 'in/' > "$TMPROOT/holds/.git/info/exclude"
mkrepo "$TMPROOT/holds/in"; : > "$TMPROOT/holds/in/.git/HEAD"; : > "$TMPROOT/holds/in/new"
out=$(picker clean --delete-session "session:x:$TMPROOT/holds/in")
has "nor for the clean one around it" "$UNSURE: git does not answer for $TMPROOT/holds/in/.git" "$out"
hasnt "which is not offered for delete" "Delete repo" "$out"
git -C "$TMPROOT/holds" checkout -q -b around-branch
out=$(picker clean --delete-session "session:x:$TMPROOT/holds/in")
has "only the session is" "Kill session 'x'?" "$out"
hasnt "not as a worktree of the one around it" "Remove worktree" "$out"

# result <dir> — what delta_git_changes says, and why.
source "$REPO/scripts/lib/git-changes.sh"
result() { delta_git_changes "$1"; print -r -- "$? $DELTA_GIT_WHY" }

print "a bare repository has nothing to check"
git init -q --bare "$TMPROOT/bare.git"
eq "a bare repository" "2 " "$(result "$TMPROOT/bare.git")"
mkdir "$TMPROOT/proj"; git clone -q --bare "$TMPROOT/clean" "$TMPROOT/proj/.bare" 2>/dev/null
print 'gitdir: ./.bare' > "$TMPROOT/proj/.git"
eq "a project folder around .bare" "2 " "$(result "$TMPROOT/proj")"
out=$(picker clean --delete-here x "$TMPROOT/proj")
hasnt "M-x says nothing about a check there" "$UNSURE" "$out"
has "inside a .git directory is not bare" "3 " "$(result "$TMPROOT/clean/.git")"
git init -q --bare "$TMPROOT/clean/inner.git"
eq "a bare repository inside another" "2 " "$(result "$TMPROOT/clean/inner.git")"
rm -rf "${TMPROOT:?}/clean/inner.git"
mkrepo "$TMPROOT/setbare"; : > "$TMPROOT/setbare/new"; git -C "$TMPROOT/setbare" config core.bare true
has "core.bare=true beside files is not bare" "3 " "$(result "$TMPROOT/setbare")"

print "a warning that says nothing about the files"
make warned
print '[core]\n\tfsyncObjectFiles = true' > "$HOME/.gitconfig"
has "git does warn" "warning:" "$(git -C "$TMPROOT/warned-wt" status --porcelain 2>&1)"
eq "a clean worktree stays clean" "0 " "$(result "$TMPROOT/warned-wt")"
: > "$TMPROOT/warned-wt/new"
eq "and a dirty one dirty" "1 " "$(result "$TMPROOT/warned-wt")"
rm -f "${TMPROOT:?}/warned-wt/new"
# In the repository, as the popup of a pane there is.
out=$(cd "$TMPROOT/warned" && TMUX_DELTA_ASSUME_YES=1 TMUX_DELTA_KEEP_SESSION=1 TMUX_DELTA_KEEP_CHANGES=1 picker clean --delete-wt "wt:$TMPROOT/warned-wt")
[[ ! -d $TMPROOT/warned-wt ]] && ok "and reap removes it" || bad "and reap removes it" "$out"
rm -f "${HOME:?}/.gitconfig"
if (( UID != 0 )); then
	make shut; mkdir "$TMPROOT/shut-wt/d"; : > "$TMPROOT/shut-wt/d/f"; chmod 000 "$TMPROOT/shut-wt/d"
	has "a folder git cannot open is not clean" "3 warning: could not open directory" "$(result "$TMPROOT/shut-wt")"
	chmod 755 "$TMPROOT/shut-wt/d"
fi

print "status.showUntrackedFiles=no"
make hidden; : > "$TMPROOT/hidden-wt/new"
git -C "$TMPROOT/hidden" config status.showUntrackedFiles no
eq "new files only are changes" "1 " "$(result "$TMPROOT/hidden-wt")"
out=$(picker clean --delete-wt "wt:$TMPROOT/hidden-wt")
has "and they are listed" "?? new" "$out"

# ── the user's own shell ─────────────────────────────────────────────
print "in a shell with hooks, functions and options of its own"
make own
cat > "$TMPROOT/own.zsh" <<'ZSH'
chpwd() { print NOISE }
cd() { builtin cd "$@" && print NOISE }
git() { print NOISE >&2; command git "$@" }
tr() { print NOISE }
printf() { print NOISE }
alias tr='print NOISE' printf='print NOISE'
source "$1/scripts/gwt.zsh"
setopt ksh_arrays sh_word_split
delta_git_changes "$2"; print -r -- "clean $?"
delta_git_changes "$3"; print -r -- "unsure $? $DELTA_GIT_WHY"
ZSH
# What gwtrm runs besides the check has always gone through the user's functions.
cat > "$TMPROOT/hooks.zsh" <<'ZSH'
chpwd() { print NOISE }
cd() { builtin cd "$@" && print NOISE }
source "$1/scripts/gwt.zsh"
cd "$3" >/dev/null && gwtrm "$2"
ZSH
mkrepo "$TMPROOT/own broken"; spoil broken "$TMPROOT/own broken"
out=$(timeout 20 zsh -f "$TMPROOT/own.zsh" "$REPO" "$TMPROOT/own-wt" "$TMPROOT/own broken" 2>&1)
rc=$?
(( rc != 124 )) && ok "nothing loops" || bad "nothing loops" "$out"
has "a clean worktree is clean" "clean 0" "$out"
has "a broken one says why" "unsure 3 .git/index: index file smaller than expected" "$out"
out=$(timeout 20 zsh -f "$TMPROOT/hooks.zsh" "$REPO" "$TMPROOT/own-wt" "$TMPROOT/own" 2>&1)
rc=$?
# With no terminal, read takes that for a no.
(( rc != 124 )) && has "gwtrm gets to its question and an answer" "Aborted." "$out" || bad "gwtrm does not loop" "$out"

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

print "a root repo with everything pushed, and a git that warns"
mkrepo "$TMPROOT/pushed"; git clone -q --bare "$TMPROOT/pushed" "$TMPROOT/pushed.git"
git -C "$TMPROOT/pushed" remote add origin "$TMPROOT/pushed.git"; git -C "$TMPROOT/pushed" fetch -q origin
print '[core]\n\tfsyncObjectFiles = true' > "$HOME/.gitconfig"
rm -f "${TMPROOT:?}/answered"
tmux new-session -d -s ask -x 200 -y 40 "cd '$TMPROOT' && HOME='$HOME' '$REPO/scripts/tmux-picker.sh' --delete-here ask '$TMPROOT/pushed'; : > '$TMPROOT/answered'; sleep 300"
for i in {1..100}; do [[ $(screen) == *'[y/N]'* ]] && break; sleep 0.1; done
has "it asks" "Delete repo 'pushed'" "$(screen)"
hasnt "with nothing about a check" "Could not check" "$(screen)"
hasnt "and the warning is not listed as a commit" "not on any remote" "$(screen)"
tmux send-keys -t ask: Enter
for i in {1..100}; do [[ -e $TMPROOT/answered ]] && break; sleep 0.1; done
tmux kill-session -t ask
rm -f "${HOME:?}/.gitconfig"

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
start_server() {
	tmux has-session -t '=main' 2>/dev/null || tmux -f /dev/null new-session -d -s main -x 200 -y 40 'sleep 300'
	server=$(tmux display-message -p '#{pid}')
	tmux set-option -g detach-on-destroy off
	tmux set-option -g @tmux_delta_keys on
	"$PLUGIN/tmux-delta.tmux" >/dev/null 2>&1
	"$REAL_TMUX" -S "$OUTER" kill-server 2>/dev/null
	sleep 0.5
	"$REAL_TMUX" -S "$OUTER" -f /dev/null new-session -d -x 80 -y 40 "env -u TMUX '$REAL_TMUX' -S '$SOCK' attach -t main"
	for i in {1..50}; do [[ -n $(tmux list-clients) ]] && break; sleep 0.1; done
	client=$(tmux list-clients -F '#{client_name}')
}
start_server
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
		[[ $screen != *'kill session?'* ]] || { print -r -- ${(M)${(f)screen}:#*kill session*}; return 0 }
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
	has "$kind: says it could not check, all of it in 80 columns" "$UNSURE, kill session? (y/n)" "$out"
	keep $kind
done
if (( UID != 0 )); then
	mkrepo "$TMPROOT/key-root"; chmod 000 "$TMPROOT/key-root/.git"
	out=$(kill_key rootdir "$TMPROOT/key-root")
	has "an unreadable .git directory is not a clean one" "$UNSURE, kill session?" "$out"
	keep rootdir
fi

mkrepo "$TMPROOT/key-hurt"; : > "$TMPROOT/key-hurt/.git/HEAD"
has "a damaged .git asks" "$UNSURE, kill session?" "$(kill_key hurt "$TMPROOT/key-hurt")"
keep hurt
kill_key bare "$TMPROOT/bare.git" >/dev/null
alive bare && bad "bare: killed without a question" "still there" || ok "bare: killed without a question"

# tmux 3.4 and 3.6 never answer again once a prompt holds half a character, so
# no path may get into one. By the time limit, if one did.
print "session_kill with bytes that are not whole UTF-8 in the path"
# An unreadable .git, whose reason would name the folder. One Latin-1 byte, and
# two long names whose 160th byte in "cannot read <path>" is inside a character,
# however long the path before them is. For a root user, a broken index.
typeset -a odd=($'caf\351')
integer into=$(( 160 - $(print -rn -- "cannot read $TMPROOT/" | wc -c) ))
(( into > 0 && into < 170 )) || bad "the paths of this test are short enough" "$TMPROOT"
for ch in ü €; do
	integer width=$(print -rn -- $ch | wc -c)
	# After the padding, one byte into a character.
	odd+=("${(l:$(( (into - 1) % width ))::x:)}${(pl:$(( 180 / width ))::$ch:)}")
done
n=0
for name in $odd; do
	(( n++ ))
	mkrepo "$TMPROOT/$name"; spoil ${${(M)KINDS:#unreadable}:-broken} "$TMPROOT/$name"
	tmux new-session -d -s odd$n -c "$TMPROOT/$name" 'sleep 300'
	tmux switch-client -c "$client" -t "=odd$n"
	sleep 0.5
	timeout 5 "$REAL_TMUX" -S "$SOCK" send-keys -K -c "$client" M-d
	sleep 1
	if timeout 5 "$REAL_TMUX" -S "$SOCK" display-message -p alive >/dev/null; then
		ok "path $n: the server still answers"
		has "path $n: and asks" "$UNSURE, kill session?" "$(timeout 5 "$REAL_TMUX" -S "$OUTER" capture-pane -p)"
		tmux send-keys -K -c "$client" Enter
		sleep 0.3
	else
		bad "path $n: the server still answers" "it hangs"
		# On to the next, on a new server.
		kill -9 "$server"
		start_server
	fi
done

make key-dirty; : > "$TMPROOT/key-dirty-wt/new"
out=$(kill_key dirty "$TMPROOT/key-dirty-wt")
has "dirty: says so" "Uncommitted changes, kill session?" "$out"
hasnt "dirty: nothing about a check" "$UNSURE" "$out"
keep dirty
# Nothing is deleted there, so what the user leaves out of `git status` is left out.
make key-quiet; : > "$TMPROOT/key-quiet-wt/new"
git -C "$TMPROOT/key-quiet" config status.showUntrackedFiles no
kill_key quiet "$TMPROOT/key-quiet-wt" >/dev/null
alive quiet && bad "showUntrackedFiles=no: M-d goes by it" "still there" || ok "showUntrackedFiles=no: M-d goes by it"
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
has "no git: says it could not check" "$UNSURE, kill session?" "$out"
keep without_git

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
