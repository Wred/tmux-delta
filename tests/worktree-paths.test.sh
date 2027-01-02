#!/usr/bin/env zsh
# Repos and worktrees with a space in their path, and names that are part of one
# another (`fix-1`, `fix-12`): the picker, gwt, the pills and apex must each act
# on the folder meant, above all where something is removed or switched to
# (issue #166).
#
# Runs the real scripts against real repos and a tmux server of its own, whose
# socket is in this suite's temp folder. fzf and gh are stubbed.
#
# Run: tests/worktree-paths.test.sh
source "${0:A:h}/lib/hermetic.zsh"

emulate -L zsh
setopt no_unset

ROOT_DIR=${0:A:h:h}
SCRIPTS=$ROOT_DIR/scripts

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { [[ $2 == "$3" ]] && ok "$1" || bad "$1" "expected: ${(qqq)2} got: ${(qqq)3}" }
has() { [[ $3 == *"$2"* ]] && ok "$1" || bad "$1" "no ${(qqq)2} in: ${(qqq)3}" }

T=$(mktemp -d "$TMPDIR/wt.XXXXXX") || exit 1
T=${T:A}
[[ $T == ${TMPDIR:A}/wt.?????? ]] || exit 1
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export XDG_CACHE_HOME=$T/cache

# ─── a tmux server of our own, fzf and gh ─────────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin"
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in
	send-keys | switch-client | attach-session) exit 0 ;;
	list-clients) echo '1 0 0 200 50 client'; exit 0 ;;
	display-popup) for last; do :; done; printf '%s' "\$last" >'$T/popup'; exit 0 ;;
esac
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
cat >"$T/bin/fzf" <<EOF
#!/bin/sh
cat >/dev/null
cat '$T/fzf-out'
EOF
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
case "$*" in
	*"issue view"*) echo '{"title":"thing"}' ;;
	*) exit 1 ;;
esac
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
tmux -f /dev/null new-session -d -s base -c "$T" /bin/sh || exit 1

mkrepo() { git init -q -b main "$1" && git -C "$1" commit -q --allow-empty -m i }
sessions() { tmux list-sessions -F '#{session_name}=#{session_path}' | grep -v '^base=' }
drop_sessions() {
	local s
	for s in ${(f)"$(tmux list-sessions -F '#{session_name}')"}; do
		[[ $s == base ]] || tmux kill-session -t "=$s"
	done
}
branches() { git -C "$1" branch --format='%(refname:short)' | sort | tr '\n' ' ' }
picker() { "$SCRIPTS/tmux-picker.sh" "$@" </dev/null 2>&1 }

# `my` is another repo, at the path that cutting `my repo` at its space gives.
mkrepo "$T/my"
mkrepo "$T/my repo"
git -C "$T/my repo" worktree add -q -b feat "$T/my repo-feat"

# ─── the shared functions ─────────────────────────────────────────────────────
print "lib/worktree.sh, in zsh and bash"
git -C "$T/my repo" worktree add -q --detach "$T/my repo-loose"
git -C "$T/my repo" worktree add -q -b gone "$T/my repo-gone"
rm -rf "${T:?}/my repo-gone"
for sh in zsh bash; do
	lib() { $sh -c 'source "$1"; shift; "$@"' _ "$SCRIPTS/lib/worktree.sh" "$@" }
	eq "$sh: the main worktree, from a linked one" "$T/my repo" "$(lib delta_main_worktree "$T/my repo-feat")"
	eq "$sh: every worktree that is there, whole" \
		"(detached)	$T/my repo-loose"$'\n'"feat	$T/my repo-feat"$'\n'"main	$T/my repo" \
		"$(lib delta_worktrees "$T/my repo" | sort)"
	eq "$sh: a branch's worktree" "$T/my repo-feat" "$(lib delta_worktree_of_branch feat "$T/my repo")"
	eq "$sh: no folder, no worktree" "" "$(lib delta_worktree_of_branch gone "$T/my repo")"
	eq "$sh: part of a name is not the name" "" "$(lib delta_worktree_of_branch fea "$T/my repo")"
	eq "$sh: outside a repo" "1" "$(lib delta_main_worktree "$T" >/dev/null; print $?)"
done

# ─── a path with a newline ────────────────────────────────────────────────────
print "\na newline in a path: left out, never cut to another folder"
mkrepo "$T/nl"
mkrepo "$T/nl"$'\n'"x"
zsh -c 'source "$1"; delta_main_worktree "$2"' _ "$SCRIPTS/lib/worktree.sh" "$T/nl"$'\n'"x" >/dev/null
eq "no main worktree is given" 1 $?
git -C "$T/nl" worktree add -q -b odd "$T/nl-odd"$'\n'"x"
eq "a linked one is not listed" "main	$T/nl" \
	"$(zsh -c 'source "$1"; delta_worktrees "$2"' _ "$SCRIPTS/lib/worktree.sh" "$T/nl")"
out=$(cd "$T/nl"$'\n'"x" && zsh -c 'source "$1"; gwtrm main' _ "$SCRIPTS/gwt.zsh" 2>&1)
has "gwtrm refuses to work from such a repo" "cannot read the main worktree" "$out"

# ─── the picker, gwt ──────────────────────────────────────────────────────────
print "\nthe Worktrees tab, and what is removed from it"
cd "$T/my repo"
rows=$(picker --list-worktrees)
eq "the rows hold whole paths" "wt:$T/my repo wt:$T/my repo-feat wt:$T/my repo-loose " \
	"$(print -r -- "$rows" | cut -f1 | sort | tr '\n' ' ')"
TMUX_DELTA_ASSUME_YES=1 picker --delete-wt "wt:$T/my repo-feat" >/dev/null
[[ ! -e "$T/my repo-feat" ]] && ok "removing a row removes that worktree" \
	|| bad "removing a row removes that worktree" "still there"
eq "and its branch" "gone main " "$(branches "$T/my repo")"
[[ -d $T/my ]] && ok "the other repo is not touched" || bad "the other repo is not touched" "gone"

print "\ngwta and gwtrm"
git -C "$T/my" branch new-one
zsh -c 'source "$1"; gwta new-one' _ "$SCRIPTS/gwt.zsh" >/dev/null 2>&1
[[ -d "$T/my repo-new-one" ]] && ok "a new worktree is named after the whole repo" \
	|| bad "a new worktree is named after the whole repo" "$(ls "$T")"
zsh -c 'source "$1"; gwtrm -f new-one' _ "$SCRIPTS/gwt.zsh" >/dev/null 2>&1
eq "gwtrm deletes this repo's branch" "gone main " "$(branches "$T/my repo")"
eq "not the other repo's branch of that name" "main new-one " "$(branches "$T/my")"

git worktree add -q -b a-b "$T/my repo-a-b"
git branch a/b
zsh -c 'source "$1"; gwtrm -f a/b' _ "$SCRIPTS/gwt.zsh" >/dev/null 2>&1
[[ -d "$T/my repo-a-b" ]] && ok "gwtrm a/b leaves the worktree of a-b" \
	|| bad "gwtrm a/b leaves the worktree of a-b" "removed"
eq "and deletes a/b only" "a-b gone main " "$(branches "$T/my repo")"

# ─── fix-1 and fix-12 ─────────────────────────────────────────────────────────
print "\nnames that are part of one another"
drop_sessions
mkrepo "$T/app"
cd "$T/app"
git worktree add -q -b fix-12 "$T/app-fix-12"
print -r -- $'select\n\nfix-1' >"$T/fzf-out"
picker >/dev/null
eq "typing fix-1 opens the new fix-1, not fix-12" "app-fix-1=$T/app-fix-1" "$(sessions)"

# The folder is taken, so no worktree is made.
mkdir "$T/app-fix"
: >"$T/app-fix/keep"
: >"$T/app/.envrc"
drop_sessions
print -r -- $'select\n\nfix' >"$T/fzf-out"
out=$(picker)
has "a failed add is an error" "Failed to find" "$out"
eq "and no other worktree is opened" "" "$(sessions)"
[[ ! -e $T/app-fix/.envrc ]] && ok "nor is the taken folder written to" \
	|| bad "nor is the taken folder written to" ".envrc copied"

print -r -- $'fix\n\n' >"$T/fzf-out"
out=$(TMUX=x "$SCRIPTS/tmux-worktree.sh" </dev/null 2>&1)
has "tmux-worktree.sh: a failed add is an error" "Failed to find" "$out"
eq "and no other worktree is opened" "" "$(sessions)"

# ─── by issue number, with a space ────────────────────────────────────────────
print "\nan issue's worktree is found again"
drop_sessions
cd "$T/my repo"
git worktree add -q -b thing-issue-17 "$T/my repo-thing-issue-17"
git worktree add -q -b thing-issue-7 "$T/my repo-thing-issue-7"
out=$(picker --spawn-issue 7 autonomous no-switch)
has "the picker reuses it" "Reusing existing worktree: $T/my repo-thing-issue-7" "$out"

# ─── the pills ────────────────────────────────────────────────────────────────
print "\nthe pills"
drop_sessions
tmux new-session -d -s "my repo" -c "$T/my repo" /bin/sh
tmux run-shell -t "my repo:" "bash '$SCRIPTS/tmux-git-status-refresh.sh'"
eq "the repo's name" "my repo" "$(tmux show-option -gqv @git_repo_cache)"
eq "and it is the main worktree" git-main "$(tmux show-option -t "my repo" -qv @session_type)"
tmux new-session -d -s "my repo-a-b" -c "$T/my repo-a-b" /bin/sh
zsh -c 'source "$1"; delta_session_label "my repo-a-b" "$2"' _ "$SCRIPTS/lib/session-label.sh" "$T/my repo-a-b"
eq "a session's label" a-b "$(tmux show-option -t "my repo-a-b" -qv @session_label)"

# ─── apex ─────────────────────────────────────────────────────────────────────
print "\napex"
key() { zsh -c 'source "$1"; apex_repo_key "$2"' _ "$SCRIPTS/lib/apex-authority.sh" "$1" }
eq "a repo with no origin is keyed by its whole path" "path:$T/my repo" "$(key "$T/my repo-a-b")"
out=$("$SCRIPTS/tmux-apex.sh" authority </dev/null 2>&1)
has "authority is read for this repo" "repo     : $T/my repo"$'\n' "$out"

# The popup's command goes through run-shell, which expands formats.
for name in 'a#b' 'a##b' 'a#[b' 'a #{b}'; do
	rm -f "${T:?}/popup"
	zsh -c '
		SELF=$1 APEX_ROOT=$3/apex APEX_CONFIRM_COLS=1 APEX_CONFIRM_ROWS=1
		source "$2"
		_apex_confirm_marker() { print -r -- "$APEX_ROOT.marker" }
		_apex_confirm_open() { return 1 }
		apex_confirm_popup k sess "$4" agent
	' _ "$SCRIPTS/tmux-apex.sh" "$SCRIPTS/lib/apex-confirm.sh" "$T" "$T/$name" >/dev/null 2>&1
	words=()
	[[ -f $T/popup ]] && words=("${(@Q)${(z)$(<$T/popup)}}")
	eq "the popup is given the repo ${(qqq)name}" "$T/$name" "${words[-2]:-}"
done

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
