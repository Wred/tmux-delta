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
REAL_FZF=$(whence -p fzf)
REAL_GIT=$(whence -p git)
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
export GH_REFUSE=${SCRIPTS:h}/tests/lib/gh-refuse
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
"$GH_REFUSE" "$@" || exit 1
case "$*" in
	*"issue view"*) echo '{"title":"thing","url":"https://x/o/r/issues/7"}' ;;
	"api graphql"*) echo '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[]}}}}}' ;;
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
		"	$T/my repo-loose"$'\n'"feat	$T/my repo-feat"$'\n'"main	$T/my repo" \
		"$(lib delta_worktrees "$T/my repo" | LC_ALL=C sort)"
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

# A name that goes on like git's own next line, with and without `-z`.
mkrepo "$T/hd"
git -C "$T/hd" worktree add -q -b short "$T/hd-f"
git -C "$T/hd" worktree add -q -b long "$T/hd-f"$'\n''HEAD x'
git -C "$T/hd" worktree add -q -b bared "$T/hd-f"$'\n'bare
mkrepo "$T/hd"$'\n''HEAD x'
# git before 2.36.
mkdir -p "$T/oldgit"
cat >"$T/oldgit/git" <<EOF
#!/bin/sh
case "\$*" in *'--porcelain -z') exit 129 ;; esac
exec '$(whence -p git)' "\$@"
EOF
chmod +x "$T/oldgit/git"
for sh in zsh bash; do
	for old in '' "$T/oldgit:"; do
		how="$sh${old:+, old git}"
		eq "$how: one row for the folder, on its own branch" "main	$T/hd"$'\n'"short	$T/hd-f" \
			"$(PATH=$old$PATH $sh -c 'source "$1"; delta_worktrees "$2"' _ "$SCRIPTS/lib/worktree.sh" "$T/hd")"
		PATH=$old$PATH $sh -c 'source "$1"; delta_main_worktree "$2"' _ "$SCRIPTS/lib/worktree.sh" "$T/hd"$'\n''HEAD x' >/dev/null
		eq "$how: no main worktree is given for such a repo" 1 $?
		eq "$how: an ordinary one is read" "$T/hd" \
			"$(PATH=$old$PATH $sh -c 'source "$1"; delta_main_worktree "$2"' _ "$SCRIPTS/lib/worktree.sh" "$T/hd-f")"
	done
done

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

# `a##[b` too: tmux copies a whole run of `#` before a `[`.
for name in 'a##[b' 'a###[x]##'; do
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

# ─── a path that ends in a space ──────────────────────────────────────────────
print "\na path that ends in a space"
drop_sessions
mkrepo "$T/end"
cd "$T/end"
git worktree add -q -b spaced "$T/end-x "
git worktree add -q -b innocent "$T/end-x"
for pair in 'enter:  Sessions> ' 'enter:  Directories> ' 'enter:  Worktrees> ' \
	'ctrl-x:  Sessions> ' 'ctrl-x:  Worktrees> ' 'ctrl-e:  Sessions> ' \
	'ctrl-e:  Directories> ' 'ctrl-e:  Worktrees> ' 'ctrl-o:  Worktrees> '; do
	has "${pair%%:*} on ${(qqq)pair#*:} keeps the row whole" "{s1}" \
		"$(picker --on-${pair%%:*} "${pair#*:}")"
done
if [[ -n $REAL_FZF ]]; then
	# The real fzf, doing on load what ctrl-x on the Worktrees tab does.
	print -r -- "load:$(picker --on-ctrl-x "  Worktrees> ")" >"$T/bind"
	picker --list-worktrees | grep -F "wt:$T/end-x "$'\t' >"$T/row"
	cat >"$T/fzf-run" <<EOF
TMUX_DELTA_ASSUME_YES=1 '$REAL_FZF' --delimiter="\$(printf '\\t')" --with-nth=2 \\
	--bind "\$(cat '$T/bind')" <'$T/row'
EOF
	tmux new-window -d -t base: -c "$T/end" "sh '$T/fzf-run'"
	for i in {1..100}; do [[ -e "$T/end-x " ]] || break; sleep 0.1; done
	[[ ! -e "$T/end-x " && -d $T/end-x ]] && ok "ctrl-x removes the row's worktree, with the real fzf" \
		|| bad "ctrl-x removes the row's worktree, with the real fzf" "$(ls -Q "$T" | grep end)"
else
	print "  skip ctrl-x with the real fzf (there is none)"
fi

# ─── a rebase, a bisect, a detached HEAD ──────────────────────────────────────
print "\na worktree in the middle of a rebase or a bisect"
drop_sessions
mkrepo "$T/reb"
cd "$T/reb"
print base >f; git add f; git commit -q -m base
for b in a-b thing-issue-7; do
	git worktree add -q -b $b "$T/reb-$b"
	print $b >"$T/reb-$b/f"; git -C "$T/reb-$b" commit -qam $b
done
print main >f; git commit -qam main
for b in a-b thing-issue-7; do git -C "$T/reb-$b" rebase -q main >/dev/null 2>&1; done
git branch a/b
wt() { zsh -c 'source "$1"; delta_worktree_of_branch "$2"' _ "$SCRIPTS/lib/worktree.sh" "$1" }
gw() { zsh -c 'source "$1"; shift; "$@"' _ "$SCRIPTS/gwt.zsh" "$@" 2>&1 }
eq "the rebased branch's worktree is found" "$T/reb-a-b" "$(wt a-b)"
has "and listed under the branch" "a-b " "$(picker --list-worktrees | grep -F "reb-a-b"$'\t' | cut -f2)"
has "the picker reuses it" "Reusing existing worktree: $T/reb-thing-issue-7" \
	"$(picker --spawn-issue 7 autonomous no-switch)"
gw gwtrm -f a/b >/dev/null
[[ -d $T/reb-a-b ]] && ok "gwtrm a/b leaves a-b's rebase" || bad "gwtrm a/b leaves a-b's rebase" "removed"

git worktree add -q -b bis "$T/reb-bis"
git -C "$T/reb-bis" bisect start >/dev/null 2>&1
git -C "$T/reb-bis" checkout -q --detach HEAD~1
eq "a bisected branch's worktree is found" "$T/reb-bis" "$(wt bis)"

git worktree add -q -b loose "$T/reb-loose"
git -C "$T/reb-loose" checkout -q --detach
out=$(gw gwtrm -f loose)
has "a folder detached from no known branch: gwtrm stops" "Nothing removed" "$out"
[[ -d $T/reb-loose ]] && git show-ref -q refs/heads/loose && ok "folder and branch stay" \
	|| bad "folder and branch stay" "$out"
eq "a worktree without a branch matches no name" "" "$(wt '(detached)')"
gw gwtrm -f '(detached)' >/dev/null
[[ -d $T/reb-loose ]] && ok "nor does gwtrm remove it for that word" \
	|| bad "nor does gwtrm remove it for that word" "removed"
has "the list says (detached)" "(detached)" "$(picker --list-worktrees | grep -F "reb-loose"$'\t')"

# ─── gwtrm <branch> removes only gwta's folder ────────────────────────────────
print "\ngwtrm by branch name"
git worktree add -q -b away "$T/elsewhere"
out=$(gw gwtrm -f away)
has "a branch checked out elsewhere: the path is named" "checked out at $T/elsewhere" "$out"
[[ -d $T/elsewhere ]] && git show-ref -q refs/heads/away && ok "nothing is removed" \
	|| bad "nothing is removed" "$out"
git worktree add -q -b own "$T/reb-own"
has "the whole path is shown" "Worktree removed: $T/reb-own" "$(gw gwtrm -f own)"
git branch bare-branch
gw eval 'setopt err_exit; gwtrm -f bare-branch' >/dev/null
git show-ref -q refs/heads/bare-branch && bad "err_exit: a branch with no worktree is deleted" "still there" \
	|| ok "err_exit: a branch with no worktree is deleted"

# ─── a file system that ignores case ──────────────────────────────────────────
# `show-ref` there finds refs/heads/fix-login for refs/heads/Fix-Login.
print "\nnames that differ in case, where show-ref ignores it"
cat >"$T/bin/git" <<EOF
#!/usr/bin/env zsh
args=("\$@")
(( \${args[(I)show-ref]} )) && [[ \$args[-1] == refs/* ]] && args[-1]=\${args[-1]:l}
exec '$REAL_GIT' "\${args[@]}"
EOF
chmod +x "$T/bin/git"
rehash
drop_sessions
mkrepo "$T/cs"
cd "$T/cs"
print -r -- $'select\n\nFix-Login' >"$T/fzf-out"
picker >/dev/null
eq "a new name with a capital is created and opened" "cs-fix-login=$T/cs-fix-login" "$(sessions)"
gw gwtrm -f Fix-Login >/dev/null
eq "gwtrm takes the lowercase branch and its worktree" "main " "$(branches "$T/cs")"
[[ ! -e $T/cs-fix-login ]] && ok "the folder is gone" || bad "the folder is gone" "still there"
git worktree add -q -b kept "$T/cs-kept"
gw gwtrm -f Nope >/dev/null
eq "a name that is no ref deletes nothing" "kept main " "$(branches "$T/cs")"
rm -f "${T:?}/bin/git"
rehash

# ─── pipe_fail in the user's shell ────────────────────────────────────────────
print "\nwith pipe_fail set, where a reader that stops early would lose the answer"
mkrepo "$T/pf"
cd "$T/pf"
head=$(git rev-parse HEAD)
{
	print "create refs/heads/A-Upper $head"
	for i in {1..3000}; do print "create refs/heads/b-$i $head"; done
} | git update-ref --stdin
eq "an existing branch is found among thousands, every time" 0 \
	"$(zsh -c 'source "$1"; setopt pipe_fail; n=0
		for i in {1..40}; do [[ $(_gwt_branch A-Upper) == A-Upper ]] || (( ++n )); done
		print $n' _ "$SCRIPTS/gwt.zsh")"

# One branch in two worktrees, and a git whose list goes on long after the match.
git worktree add -q -b twice "$T/pf-one"
git worktree add -q -f "$T/pf-two" twice
cat >"$T/bin/git" <<EOF
#!/bin/sh
'$REAL_GIT' "\$@" || exit
case "\$*" in *'worktree list --porcelain -z') seq 200000 | tr '\\n' '\\0' ;; esac
EOF
chmod +x "$T/bin/git"
rehash
TMUX_DELTA_BRANCH_AT=$head zsh -c 'source "$1"; setopt pipe_fail; gwtrm -f "$2"' \
	_ "$SCRIPTS/gwt.zsh" "$T/pf-one" >/dev/null 2>&1
"$REAL_GIT" show-ref -q refs/heads/twice && ok "a branch another worktree has is kept" \
	|| bad "a branch another worktree has is kept" "deleted"
rm -f "${T:?}/bin/git"
rehash

# ─── labels and advice ────────────────────────────────────────────────────────
print "\na submodule, and a main worktree in a rebase"
mkrepo "$T/sub-src"
mkrepo "$T/super"
git -C "$T/super" -c protocol.file.allow=always submodule add -q "$T/sub-src" sub >/dev/null 2>&1
git -C "$T/super/sub" checkout -q --detach
cd "$T/super/sub"
has "a detached submodule is not called bare" "(detached)" "$(picker --list-worktrees)"

mkrepo "$T/mr"
cd "$T/mr"
print base >f; git add f; git commit -q -m base
git checkout -q -b topic; print topic >f; git commit -qam topic
git checkout -q main; print main >f; git commit -qam main
git checkout -q topic; git rebase -q main >/dev/null 2>&1
out=$(zsh -c 'source "$1"; gwtrm -f topic' _ "$SCRIPTS/gwt.zsh" 2>&1)
has "the main worktree is named as one that stays" "main worktree, which stays" "$out"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
