#!/usr/bin/env zsh
# Only what was named is removed, killed or switched to (issue #172): sessions
# of folders with one name, a folder with the name of a branch, a tag with the
# name of a branch, the default branch, and a backslash in a path. Each case has
# a neighbour that must be left as it is.
#
# Runs the real scripts against real repos and a tmux server of its own, whose
# socket is in this suite's temp folder. fzf is stubbed.
#
# Run: tests/worktree-targets.test.sh
source "${0:A:h}/lib/hermetic.zsh"

emulate -L zsh
setopt no_unset

ROOT_DIR=${0:A:h:h}
SCRIPTS=$ROOT_DIR/scripts

typeset -i PASS=0 FAIL=0
ok()  { print -r -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -ru2 -- "  FAIL $1"; print -ru2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { [[ $2 == "$3" ]] && ok "$1" || bad "$1" "expected: ${(qqq)2} got: ${(qqq)3}" }
has() { [[ $3 == *"$2"* ]] && ok "$1" || bad "$1" "no ${(qqq)2} in: ${(qqq)3}" }
there() { [[ -e $2 ]] && ok "$1" || bad "$1" "gone: $2" }
gone()  { [[ ! -e $2 ]] && ok "$1" || bad "$1" "still there: $2" }

T=$(mktemp -d "$TMPDIR/tg.XXXXXX") || exit 1
T=${T:A}
[[ $T == ${TMPDIR:A}/tg.?????? ]] || exit 1
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export XDG_CACHE_HOME=$T/cache

# ─── a tmux server of our own, and fzf ────────────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin"
# What would need a client is written down instead.
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in
	switch-client | attach-session) printf '%s\n' "\$3" >>'$T/switched'; exit 0 ;;
	send-keys) exit 0 ;;
esac
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
# The first call answers with \$T/fzf-out, a later one ends the caller's loop.
cat >"$T/bin/fzf" <<EOF
#!/bin/sh
cat >/dev/null
[ -e '$T/fzf-out' ] || exit 1
cat '$T/fzf-out'
rm -f '$T/fzf-out'
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
tmux -f /dev/null new-session -d -s base -c "$T" /bin/sh || exit 1

mkrepo() { git init -q -b main "$1" && git -C "$1" commit -q --allow-empty -m i }
new() { tmux new-session -d -s "$1" -c "$2" /bin/sh }
names() {
	LC_ALL=C.UTF-8 tmux list-sessions -F '#{session_name}' | grep -vx base | LC_ALL=C sort | tr '\n' ' '
}
# The folders of the sessions switched to since the last call.
switched() {
	local id out=""
	[[ -f $T/switched ]] || return 0
	for id in ${(f)"$(<$T/switched)"}; do
		out+="$(LC_ALL=C.UTF-8 tmux display-message -p -t "$id:" '#{session_path}') "
	done
	rm -f "${T:?}/switched"
	print -r -- "${out% }"
}
drop_sessions() {
	local s
	for s in ${(f)"$(tmux list-sessions -F '#{session_id} #{session_name}')"}; do
		[[ ${s#* } == base ]] || tmux kill-session -t "${s%% *}"
	done
	rm -f "${T:?}/switched"
}
branches() { git -C "$1" for-each-ref --format='%(refname:lstrip=2)' refs/heads | tr '\n' ' ' }
picker() { TMUX=x "$SCRIPTS/tmux-picker.sh" "$@" </dev/null 2>&1 }
remove() { TMUX_DELTA_ASSUME_YES=1 picker --delete-wt "wt:$1" }
gw() { zsh -c 'source "$1"; shift; gwtrm "$@"' _ "$SCRIPTS/gwt.zsh" "$@" </dev/null 2>&1 }
# The picker, with this row of this tab chosen.
choose() {
	print -r -- $'select\n'"$1" >"$T/fzf-out"
	picker
}

# ─── two folders with one name ────────────────────────────────────────────────
print "removing a worktree and another folder's session of the same name"
mkdir p q
mkrepo p/rep
mkrepo q/rep
git -C p/rep worktree add -q -b feat "$T/p/rep-feat"
git -C q/rep worktree add -q -b feat "$T/q/rep-feat"
new rep-feat "$T/p/rep-feat"
cd "$T/q/rep"
out=$(remove "$T/q/rep-feat")
gone "the worktree named is removed" "$T/q/rep-feat"
there "the other one stays" "$T/p/rep-feat"
eq "and so does its session" "rep-feat " "$(names)"
has "which is said" "stays open: it is for $T/p/rep-feat" "$out"

git worktree add -q -b feat "$T/q/rep-feat"
out=$(choose "wt:$T/q/rep-feat")
has "opening the other one is refused" "Not switching" "$out"
eq "nothing is switched to" "" "$(switched)"
out=$(choose "dir:$T/q/rep-feat")
has "also as a directory" "Not switching" "$out"
print -r -- $'\n\n'"$T/q/rep-feat"$'\t'"feat" >"$T/fzf-out"
out=$(TMUX=x "$SCRIPTS/tmux-worktree.sh" </dev/null 2>&1)
has "and from tmux-worktree.sh" "Not switching" "$out"
eq "still nothing" "" "$(switched)"

# An apex spawn would put an agent into that session.
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
case "$*" in *"pr view"*) echo 7 ;; *) exit 1 ;; esac
EOF
chmod +x "$T/bin/gh"
out=$(picker --spawn-pr-review feat no-switch CODING_AGENT_APEX_SESSION=m)
rc=$?
eq "a spawn fails" 1 $rc
eq "and adds no pane there" 1 "$(tmux list-panes -s -t "=rep-feat:" | wc -l | tr -d ' ')"
eq "nor sets its environment" "" "$(tmux show-environment -t "=rep-feat" 2>/dev/null | grep '^CODING_AGENT')"

drop_sessions
new rep-feat "$T/q/rep-feat"
choose "wt:$T/q/rep-feat" >/dev/null
eq "its own session is switched to" "$T/q/rep-feat" "$(switched)"
remove "$T/q/rep-feat" >/dev/null
eq "and goes with the worktree" "" "$(names)"

# ─── a folder with a colon or a dot ───────────────────────────────────────────
print "\na folder called app:0, beside the repo app"
drop_sessions
mkrepo "$T/app"
cd "$T/app"
git worktree add -q -b colon "$T/app:0"
new app "$T/app"
remove "$T/app:0" >/dev/null
gone "the worktree is removed" "$T/app:0"
eq "app's session stays" "app " "$(names)"

git worktree add -q -b colon2 "$T/app:0"
choose "wt:$T/app:0" >/dev/null
eq "app:0 gets a session of its own" "app app_0 " "$(names)"
eq "and it is switched to" "$T/app:0" "$(switched)"
remove "$T/app:0" >/dev/null
eq "only that one goes" "app " "$(names)"

drop_sessions
git worktree add -q -b dot "$T/w.x"
new w_x "$T/app"
remove "$T/w.x" >/dev/null
eq "a.b does not take the session of a_b" "w_x " "$(names)"

# ─── sessions that are not plainly the worktree's ─────────────────────────────
print "\nsessions in a folder inside, moved with attach -c, made before the mark"
drop_sessions
git worktree add -q -b sub "$T/app-sub"
mkdir "$T/app-sub/inner"
new app-sub "$T/app-sub/inner"
out=$(choose "wt:$T/app-sub")
has "a session of a folder inside is not switched to" "Not switching" "$out"
out=$(remove "$T/app-sub")
eq "nor killed by a removal that did not name it" "app-sub " "$(names)"
has "which is said" "stays open" "$out"

drop_sessions
git worktree add -q -b sub2 "$T/app-sub"
mkdir "$T/app-sub/inner"
new app-sub "$T/app-sub/inner"
TMUX_DELTA_ASSUME_YES=1 picker --delete-session "session:app-sub:$T/app-sub/inner" >/dev/null
eq "named in the Sessions tab, it goes with its worktree" "" "$(names)"

git worktree add -q -b moved "$T/app-moved"
new app-moved "$T/app-moved"
tmux set-option -t "=app-moved:" @delta_session_dir "$T/app"
out=$(remove "$T/app-moved")
eq "one made for another folder stays, whatever its path" "app-moved " "$(names)"

drop_sessions
git worktree add -q -b old "$T/app-old"
ln -s "$T/app-old" "$T/link"
new app-old "$T/link"
remove "$T/app-old" >/dev/null
eq "one without a mark goes by its path, also through a symlink" "" "$(names)"

drop_sessions
git worktree add -q -b renamed "$T/app-renamed"
new mine "$T/app-renamed"
remove "$T/app-renamed" >/dev/null
eq "one with another name is not looked for" "mine " "$(names)"

# ─── M-x from a session of another folder ─────────────────────────────────────
print "\nM-x in a pane that has gone into another worktree"
drop_sessions
git worktree add -q -b here "$T/app-here"
new app "$T/app"
out=$(TMUX_DELTA_ASSUME_YES=1 picker --delete-here app "$T/app-here")
gone "the pane's worktree is removed" "$T/app-here"
eq "the session of the other folder stays" "app " "$(names)"
has "which is said" "stays open: it is for $T/app" "$out"

git worktree add -q -b own "$T/app-own"
new mine "$T/app-own"
TMUX_DELTA_ASSUME_YES=1 picker --delete-here mine "$T/app-own" >/dev/null
eq "the worktree's own session goes, whatever its name" "app " "$(names)"

# ─── names tmux writes otherwise ──────────────────────────────────────────────
print "\na backslash and a letter that is not ASCII, in a C locale"
drop_sessions
for name in 'app-x\tz' 'app-café'; do
	git worktree add -q -b "b${#name}" "$T/$name"
	LC_ALL=C choose "wt:$T/$name" >/dev/null
	eq "${name}: a session is made and switched to" "$T/$name" "$(switched)"
	LC_ALL=C choose "wt:$T/$name" >/dev/null
	eq "${name}: and found again" "$T/$name" "$(switched)"
	LC_ALL=C remove "$T/$name" >/dev/null
	eq "${name}: and goes with its worktree" "" "$(names)"
done

# ─── a folder and a branch with one name ──────────────────────────────────────
print "\ngwtrm docs, where there is also a folder docs"
drop_sessions
mkrepo "$T/two"
cd "$T/two"
git worktree add -q -b docs "$T/two-docs"
git worktree add -q -b other "$T/x/docs"
mkdir docs
gw -f docs >/dev/null
there "x/docs stays" "$T/x/docs"
gone "the worktree of the branch docs is removed" "$T/two-docs"
eq "with that branch only" "main other " "$(branches "$T/two")"

mkdir build
out=$(gw -f build)
has "a folder that is no worktree and no branch: nothing" "Nothing removed" "$out"
git worktree add -q -b away "$T/x/build"
gw -f build >/dev/null
there "nor is a worktree taken by the end of its path" "$T/x/build"

git branch two-named
cd "$T/two"
git worktree add -q -b inside "$T/two/both"
git branch both
out=$(gw -f both)
has "a worktree here and another branch of that name: it asks for one" "both a folder here and a branch" "$out"
there "and removes nothing" "$T/two/both"
gw -f ./both >/dev/null
gone "./both is the folder" "$T/two/both"
eq "and its branch alone goes" "away both main other two-named " "$(branches "$T/two")"

# ─── a tag with the name of the branch ────────────────────────────────────────
print "\na tag and a branch called v1, beside a branch called heads/v1"
mkrepo "$T/three"
cd "$T/three"
git branch heads/v1
git tag v1
git worktree add -q -b v1 "$T/three-v1" 2>/dev/null
gw -f "$T/three-v1" >/dev/null
eq "v1 is deleted, heads/v1 is not" "heads/v1 main " "$(branches "$T/three")"

# ─── the default branch ───────────────────────────────────────────────────────
print "\nthe default branch, with the main worktree on another"
mkrepo "$T/four"
cd "$T/four"
git checkout -q -b topic
out=$(gw -f main)
has "gwtrm main is refused, and says how" "git -C $T/four branch -D main" "$out"
eq "main stays" "main topic " "$(branches "$T/four")"

git worktree add -q "$T/four-main" main
out=$(gw -f "$T/four-main")
gone "a worktree on it is removed" "$T/four-main"
has "and it is said to stay" "Branch kept: main is the default branch" "$out"
eq "main stays" "main topic " "$(branches "$T/four")"
git worktree add -q "$T/four-main" main
TMUX_DELTA_BRANCH_AT=$(git rev-parse HEAD) remove "$T/four-main" >/dev/null
eq "also for reap" "main topic " "$(branches "$T/four")"

# origin/HEAD says which it is.
mkrepo "$T/src"
git -C "$T/src" branch -m develop
git -C "$T/src" branch main
git clone -q "$T/src" "$T/five"
cd "$T/five"
git checkout -q -b topic
git branch -q main origin/main
out=$(gw -f develop)
has "develop is refused where origin/HEAD names it" "default branch" "$out"
gw -f main >/dev/null
eq "and main is then a branch like any" "develop topic " "$(branches "$T/five")"

# ─── a backslash ──────────────────────────────────────────────────────────────
print "\na backslash in a path, beside the folder that echo would make of it"
mkrepo "$T/six"
cd "$T/six"
git worktree add -q -b bs "$T/app-x\\tz"
git worktree add -q -b in "$T/app-x"
print -r -- $'\nctrl-x\n'"$T/app-x\\tz"$'\t'"bs" >"$T/fzf-out"
out=$(TMUX=x "$SCRIPTS/tmux-worktree.sh" </dev/null 2>&1)
has "ctrl-x asks about the row's folder" "remove worktree '$T/app-x\\tz' and delete branch 'bs'" "$out"

new 'back\slash' "$T/six"
rows=$(picker --list-sessions)
has "the Sessions list has the name tmux has" 'session:back\\slash:' "$rows"

# ─── deleting a repo ──────────────────────────────────────────────────────────
print "\ndeleting a repo, beside a session of another folder of its name"
drop_sessions
cd "$T"
mkdir r s
mkrepo r/solo
mkrepo s/solo
new solo "$T/r/solo"
cd "$T/s/solo"
# The picker's own functions, without its dispatch and main part.
sed -n '/^_pause() {/,/^# ─── Worktree delete/p' "$SCRIPTS/tmux-picker.sh" >"$T/block"
out=$(zsh -c 'source "$1/gwt.zsh"; source "$1/lib/session-mark.sh"; source "$2"
	_has_human() { true }; _confirm() { true }; _delete_root "$3"' _ "$SCRIPTS" "$T/block" "$T/s/solo" </dev/null 2>&1)
has "it ran" "Repo deleted: $T/s/solo" "$out"
gone "the repo named is deleted" "$T/s/solo"
cd "$T"
eq "the other one's session stays" "solo " "$(names)"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
