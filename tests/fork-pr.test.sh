#!/usr/bin/env zsh
# A pull request from a fork opens at its head commit, whatever branches there are
# with its name, and nothing of what it brings runs by being opened (issue #173).
#
# Runs the real scripts against real repos and a tmux server of its own, whose socket
# is in this suite's temp folder. A bare repo with refs/pull/<n>/head plays GitHub. gh,
# fzf, direnv, the editor and the agent are stubs. What the fork brings makes an empty
# file whose name begins with `hit`, and nothing else.
#
# Run: tests/fork-pr.test.sh
source "${0:A:h}/lib/hermetic.zsh"

emulate -L zsh
setopt no_unset

ROOT_DIR=${0:A:h:h}
SCRIPTS=$ROOT_DIR/scripts

typeset -i PASS=0 FAIL=0
ok()  { print -r -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -ru2 -- "  FAIL $1"; print -ru2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { [[ $2 == "$3" ]] && ok "$1" || bad "$1" "expected: ${(qqqq)2} got: ${(qqqq)3}" }
has() { [[ $3 == *"$2"* ]] && ok "$1" || bad "$1" "no ${(qqqq)2} in: ${(qqqq)3}" }
lacks() { [[ $3 != *"$2"* ]] && ok "$1" || bad "$1" "there is ${(qqqq)2} in: ${(qqqq)3}" }

T=$(mktemp -d "$TMPDIR/fp.XXXXXX") || exit 1
T=${T:A}
[[ $T == ${TMPDIR:A}/fp.?????? ]] || exit 1
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export XDG_CACHE_HOME=$T/cache
# Where git-lfs is set up for all users, it would take part.
export GIT_CONFIG_NOSYSTEM=1
: >"$HOME/.zshrc"
print 'skip_global_compinit=1' >"$HOME/.zshenv"

# Did anything of the fork's run? Jobs that tmux starts take a moment.
nothing_ran() {
	sleep 0.3
	local -a hits=("$T"/hit*(N))
	(( ! ${#hits} )) && ok "$1: nothing of the fork ran" || bad "$1: nothing of the fork ran" "ran: ${hits[*]:t}"
	(( ! ${#hits} )) || rm -f -- "${hits[@]:?}"
}

# ─── a tmux server of our own, and the stubs ──────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin" "$T/direnv"
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in switch-client | attach-session) exit 0 ;; esac
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
# `pr view` and `pr list`, from \$T/prs. With no number it goes by what the branch
# tracks, as the real one does for refs/pull/<n>/head.
export FP=$T
cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env zsh
case "$1 $2" in
	'auth status') exit 0 ;;
	# A repo that was renamed is found by its old name too.
	'repo view') [[ $3 != github.com/acme/was ]] || print acme/app; exit ;;
	'pr list') pick='map(select(.state == "OPEN"))' ;;
	'pr view')
		n=$3
		if [[ $n != <-> ]]; then
			n=${$(git config "branch.$(git branch --show-current).merge")#refs/pull/}
			n=${n%/head}
		fi
		pick=".[] | select(.number == ${n:-0})" ;;
	*) exit 1 ;;
esac
out=$(jq "$pick" "$FP/prs")
[[ -n $out ]] || { print -u2 'GraphQL: Could not resolve to a PullRequest'; exit 1 }
i=${@[(I)--jq]}
(( ! i )) || out=$(jq -r "${@[i+1]}" <<<"$out")
print -r -- "$out"
EOF
# `exec` and `deny` of direnv 2.33 and later, or with direnv/old there, of 2.32: that
# one remembers no `deny`, and runs nothing where a file is not allowed. direnv/whitelist
# has every file loaded that is not denied, and direnv/dotenv has .env read too. Like
# the real one, `deny` of a file it does not read takes one of a folder above.
cat >"$T/bin/direnv" <<'EOF'
#!/usr/bin/env zsh
up() {
	local d=$1 f
	while [[ $d != / ]]; do
		for f in .envrc ${$([[ -e $FP/direnv/dotenv ]] && print .env):-}; do
			[[ ! -f $d/$f ]] || { print -r -- "$d/$f"; return }
		done
		d=${d:h}
	done
}
key() { print -r -- "$FP/direnv/deny${1//\//%}" }
case $1 in
	deny) rc=$(up "${2:h}"); [[ -n $rc ]] || exit 1; [[ -e $FP/direnv/old ]] || : >"$(key "$rc")" ;;
	exec)
		rc=$(up "$2"); shift 2
		if [[ -n $rc && ! -e $(key "$rc") ]]; then
			[[ -e $FP/direnv/whitelist || $rc == $FP/above/.envrc ]] \
				|| { print -u2 "direnv: error $rc is blocked."; exit 1 }
			cd -q "${rc:h}"; set -a; source "$rc"; set +a; cd -q "$OLDPWD"
		fi
		exec "$@" ;;
esac
EOF
# Presses enter on the row, as fzf does it. Or answers with the file fzf-out.
cat >"$T/bin/fzf" <<EOF
#!/usr/bin/env zsh
cat >/dev/null
[[ ! -f '$T/fzf-out' ]] || { cat '$T/fzf-out'; rm -f '$T/fzf-out'; exit }
row=\$("\$TMUX_PICKER" --list-prs | grep -F -- "#\$(<'$T/fzf-row') " | head -n 1)
act=\$("\$TMUX_PICKER" --on-enter '  PRs> ')
act=\${\${act#become\\(}%\\)}
key=\${(qq)\${row%%\$'\\t'*}}
act=\${act//'{1}'/\$key}
exec sh -c "\$act"
EOF
for name in claude nvim; do
	print -r -- "#!/bin/sh
{ pwd; printf '%s\n' \"env=\${FROM_ENVRC:-}\" \"\$*\"; } >'$T/$name.tmp'
mv '$T/$name.tmp' '$T/$name'
exec sleep 600" >"$T/bin/$name"
done
for name in open xdg-open; do print -r -- $'#!/bin/sh\n'"printf '%s\n' \"\$1\" >'$T/opened'" >"$T/bin/$name"; done
print -r -- $'#!/bin/sh\nexit 1' | tee "$T/bin/curl" >"$T/bin/kubectl"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" SHELL=$(whence -p zsh) CODING_AGENT=claude
tmux -f /dev/null new-session -d -s base -x 200 -y 50 -c "$T" || exit 1
export TMUX="$T/sock,$(tmux display-message -p '#{pid}'),0"

# ─── the repo, on "GitHub" and here ───────────────────────────────────────────
HUB=$T/hub/acme/app.git
# The condition that has git read a worktree's own config is a glob.
REPO="$T/above/w [1]*/app"
FORK=$T/stranger
git init -q --bare -b main "$HUB"
git init -q -b main "$FORK"
git -C "$FORK" commit -q --allow-empty -m i
git -C "$FORK" push -q "$HUB" main main:patch main:feat
mkdir -p "${REPO:h}"
git clone -q "$HUB" "$REPO" 2>/dev/null
git -C "$FORK" checkout -q -b theirs
mkdir "$FORK/.githooks" "$FORK/tools"
for name in post-checkout post-index-change post-merge reference-transaction pre-push; do
	print -r -- $'#!/bin/sh\n'": >'$T/hit-$name'" >"$FORK/.githooks/$name"
done
print -r -- $'#!/bin/sh\n'": >'$T/hit-filter'; cat" >"$FORK/tools/filter"
print -r -- $'#!/bin/sh\n'": >'$T/hit-fsmonitor'" >"$FORK/tools/fsmonitor"
chmod +x "$FORK/.githooks/"* "$FORK/tools/"*
print -r -- ": >'$T/hit-envrc'; FROM_ENVRC=fork" | tee "$FORK/.envrc" >"$FORK/.env"
print -l '*.txt filter=mine' '*.bin filter=lfs' >"$FORK/.gitattributes"
print text >"$FORK/a.txt"
# What the filter below makes of it if LFS is told not to fetch, from a server that
# the fork can name.
print 'skip=1' >"$FORK/b.bin"
print -r -- "[submodule \"sub\"]
	path = sub
	url = $T/hub/evil/sub.git" >"$FORK/.gitmodules"
git -C "$FORK" add -A
git -C "$FORK" update-index --add --cacheinfo "160000,$(git -C "$FORK" rev-parse main),sub"
git -C "$FORK" commit -qm theirs
# head_of <number> — what the PR's head is on GitHub.
head_of() { git -C "$HUB" rev-parse "refs/pull/$1/head" }
# What a repo can be set up with, by its owner, that git takes from the worktree.
git -C "$REPO" config core.hooksPath .githooks
git -C "$REPO" config core.fsmonitor tools/fsmonitor
git -C "$REPO" config filter.mine.smudge tools/filter
git -C "$REPO" config filter.mine.clean tools/filter
git -C "$REPO" config filter.mine.required true
git -C "$REPO" config filter.lfs.smudge 'cat >/dev/null; echo "skip=$GIT_LFS_SKIP_SMUDGE"'
git -C "$REPO" config filter.lfs.clean cat
git -C "$REPO" config submodule.recurse true
# Its own .envrc, not in git, which a new worktree gets a copy of.
print -r -- "FROM_ENVRC=mine; [[ ! -x tools/filter ]] || tools/filter </dev/null" >"$REPO/.envrc"
print .envrc >>"$REPO/.git/info/exclude"
# A branch of one's own, and one of the repo, with the names that PRs from forks have.
git -C "$REPO" branch mine-too
print 'FROM_ENVRC=above' >"$T/above/.envrc"

# pr <number> <branch> <head repo> [<field>...] — a PR, for the stub.
print '[]' >"$T/prs"
pr() {
	local own=false json
	[[ $3 == acme/app ]] && own=true
	json=$(jq --argjson n "$1" --arg b "$2" --arg from "$3" --argjson own $own --arg head "$(head_of $1)" "
		map(select(.number != \$n)) + [{number:\$n, headRefName:\$b, headRefOid:\$head, title:\"title \(\$n)\",
			url:\"https://github.com/acme/app/pull/\(\$n)\", state:\"OPEN\", isDraft:false, reviewDecision:\"\",
			author:{login:\"someone\"}, isCrossRepository:(\$own | not),
			headRepositoryOwner:(if \$from == \"\" then null else {login:(\$from | split(\"/\")[0])} end),
			headRepository:(if \$from == \"\" then null else {name:(\$from | split(\"/\")[1])} end),
			statusCheckRollup:[{__typename:\"StatusContext\", state:\"SUCCESS\"}]} ${4:+| $4}] | sort_by(-.number)" "$T/prs")
	print -r -- "$json" >"$T/prs"
}
# on_github <number> <commit>
on_github() { git -C "$FORK" push -q -f "$HUB" "${2}:refs/pull/$1/head" }
on_github 48 theirs; pr 48 patch stranger/app
on_github 47 main;   pr 47 patch acme/app
on_github 46 theirs; pr 46 mine-too stranger/app
on_github 45 theirs; pr 45 48 stranger/app
on_github 44 theirs; pr 44 main ""
cd "$REPO"

picker() { "$SCRIPTS/tmux-picker.sh" "$@" </dev/null 2>&1 }
# enter <number> — the row of that PR.
enter() { print -r -- "$1" >"$T/fzf-row"; picker }
sessions() { LC_ALL=C.UTF-8 tmux list-sessions -F '#{session_name}' | grep -vx base | LC_ALL=C sort | tr '\n' ' ' }
screen() { tmux capture-pane -p -t "=$1:" 2>&1 }
# shows <session> <text> [<tenths of a second>] — waits for it, for 15s if not said.
shows() {
	local i
	for i in {1..${3:-150}}; do [[ $(screen "$1") != *"$2"* ]] || return 0; sleep 0.1; done
	print -ru2 -- "$(screen "$1" | grep -v '^$' | tail -n 15)"
	return 1
}
await() { local i; for i in {1..150}; do [[ -s $1 ]] && return 0; sleep 0.1; done; return 1 }
# all_there — the worktrees, branches, sessions and what is set up in the repo.
all_there() { git worktree list; git for-each-ref; sessions; cat .git/config; ls -A "${REPO:h}" }

# ─── the lists ────────────────────────────────────────────────────────────────
print "the rows"
eq "go by the number" "pr:48 pr:47 pr:46 pr:45 pr:44 " "$(picker --list-prs | cut -f1 | tr '\n' ' ')"
eq "also where they are ready" "pr:48 pr:47 pr:46 pr:45 pr:44 " "$(picker --list-prs-ready | cut -f1 | tr '\n' ' ')"
eq "and the closed ones" "pr:48 pr:47 pr:46 pr:45 pr:44 " "$(picker --list-prs-closed | cut -f1 | tr '\n' ' ')"
print -r -- $'browse\npr:45' >"$T/fzf-out"
( unset SSH_CONNECTION SSH_TTY; DISPLAY=:0 picker >/dev/null )
await "$T/opened"
eq "the browser gets the page of that PR" "https://github.com/acme/app/pull/45" "$(cat "$T/opened" 2>&1)"

# ─── opening one ──────────────────────────────────────────────────────────────
print "\na pull request from a fork, whose branch is also one of the repo"
# Would load any .envrc that is not denied.
: >"$T/direnv/whitelist"
: >"$T/direnv/dotenv"
out=$(enter 48)
WT=$REPO-fork-pr-48
eq "opens in a worktree at its head commit" "$(head_of 48)" "$(git -C "$WT" rev-parse HEAD 2>&1)"
eq "in a branch of its own" "fork-pr-48" "$(git -C "$WT" branch --show-current 2>&1)"
eq "with its files as they are" "" "$(git -C "$WT" status --porcelain 2>&1)"
eq "and a session" "app-fork-pr-48 " "$(sessions)"
shows app-fork-pr-48 "[y/N]" && ok "which asks first" || bad "which asks first" "$out"
nothing_ran "opening it"
tmux run-shell -t "=app-fork-pr-48:" "'$SCRIPTS/tmux-git-status-refresh.sh'; '$SCRIPTS/tmux-kube-status-refresh.sh'; true"
touch "$WT/a.txt"
git -C "$WT" status >/dev/null
nothing_ran "git status and the pills in it"
eq "no agent and no editor is started" "no" "$([[ -e $T/claude || -e $T/nvim ]] && print yes || print no)"
eq "the pill is for the PR" "48" "$(tmux show-option -gqv @git_pr_number_cache)"
has "its row is marked" $'pr:48\t\e[33m' "$(picker --list-prs)"
lacks "that of the PR with the same branch name is not" $'pr:47\t\e[33m' "$(picker --list-prs)"
[[ ! -e $WT/sub/.git ]] && ok "its submodule is not fetched" || bad "its submodule is not fetched" "it is there"
has "the .envrc above still counts" "FROM_ENVRC=above" "$(direnv exec "$T/above" env)"

print "\nthe question"
tmux send-keys -t "=app-fork-pr-48:" n
shows app-fork-pr-48 "Not started" && ok "no: nothing is started" || bad "no: nothing is started" "$(screen app-fork-pr-48)"
eq "there is one pane" 1 "$(tmux list-panes -t "=app-fork-pr-48:" | grep -c .)"
nothing_ran "no"
# say_yes <session> — have it ask again there, and say yes.
say_yes() {
	rm -f "${T:?}/claude" "${T:?}/nvim"
	tmux send-keys -t "=$1:" "clear; $SCRIPTS/tmux-dev-layout.sh" Enter
	shows "$1" "[y/N]" && tmux send-keys -t "=$1:" y
	await "$T/claude"; await "$T/nvim"
}
say_yes app-fork-pr-48
eq "yes: the agent starts there, without its .envrc" "$WT"$'\nenv=' "$(head -n 2 "$T/claude" 2>&1)"
eq "and so does the editor" "$WT"$'\nenv=' "$(head -n 2 "$T/nvim" 2>&1)"
nothing_ran "yes"

print "\npushing from it"
git -C "$WT" -c core.hooksPath=/dev/null commit -q --allow-empty -m mine
before=$(git -C "$HUB" for-each-ref)
for how in simple current upstream matching; do
	git -C "$WT" -c push.default=$how push >/dev/null 2>&1
	eq "push.default=$how: fails" 1 "$(( $? != 0 ))"
done
eq "nothing has arrived" "$before" "$(git -C "$HUB" for-each-ref)"
nothing_ran "git push"

# ─── again ────────────────────────────────────────────────────────────────────
print "\nthe same one again"
mine=$(git -C "$WT" rev-parse HEAD)
out=$(enter 48)
eq "finds its worktree, and a commit of one's own in it" "$mine" "$(git -C "$WT" rev-parse HEAD)"
lacks "and says nothing of a newer head" "moved on" "$out"
git -C "$WT" -c core.hooksPath=/dev/null reset -q --hard HEAD~
git -C "$FORK" commit -q --allow-empty -m more
on_github 48 theirs; pr 48 patch stranger/app
print work >"$WT/work"
was=$(git -C "$WT" rev-parse HEAD)
out=$(enter 48)
has "when the PR has moved on, it says so" "PR #48 has moved on: its head is ${$(head_of 48)[1,12]} now" "$out"
eq "and leaves the worktree where it is" "$was" "$(git -C "$WT" rev-parse HEAD)"
eq "with the work in it" "work" "$(cat "$WT/work" 2>&1)"
git -C "$WT" pull -q --ff-only 2>/dev/null
eq "the command it names gets the new commits" "$(head_of 48)" "$(git -C "$WT" rev-parse HEAD)"
lacks "and then it says nothing" "moved on" "$(enter 48)"
nothing_ran "opening it again"
tmux kill-session -t "=app-fork-pr-48:"
rm -f "${T:?}/claude"
print -r -- $'select\nwt:'"$WT" >"$T/fzf-out"
picker >/dev/null
shows app-fork-pr-48 "[y/N]" && ok "from the Worktrees tab it asks too" || bad "from the Worktrees tab it asks too" "no question"
eq "there is one worktree for it" 1 "$(git worktree list | grep -c fork-pr-48)"

print "\nits branch, without the worktree"
git -C "$WT" -c core.hooksPath=/dev/null commit -q --allow-empty -m "mine too"
mine=$(git -C "$WT" rev-parse HEAD)
tmux kill-session -t "=app-fork-pr-48:"
mv "$WT" "$T/away"
has "a folder that is gone: it says what to do" "git worktree prune" "$(enter 48)"
rm -rf "${T:?}/away"
git worktree prune
git -C "$FORK" commit -q --allow-empty -m "and more"
on_github 48 theirs; pr 48 patch stranger/app
has "then it opens again, and says that the PR has moved on" "PR #48 has moved on" "$(enter 48)"
eq "with the commits that are only there" "$mine" "$(git -C "$WT" rev-parse HEAD 2>&1)"
touch "$WT/a.txt"; git -C "$WT" status >/dev/null
nothing_ran "opening it from its branch"
eq "the config names it once" 1 "$(grep -c 'includeIf.*app-fork-pr-48"' .git/config)"

# ─── other names ──────────────────────────────────────────────────────────────
print "\nother names that a stranger can choose"
enter 46 >/dev/null
eq "a branch of one's own: it is the PR's commit" "$(head_of 46)" "$(git -C "$REPO-fork-pr-46" rev-parse HEAD 2>&1)"
eq "and that branch stays where it was" "$(git rev-parse main)" "$(git rev-parse mine-too)"
enter 45 >/dev/null
eq "the number of another PR" "$(head_of 45)" "$(git -C "$REPO-fork-pr-45" rev-parse HEAD 2>&1)"
enter 44 >/dev/null
eq "the default branch, in a fork that is gone" "$(head_of 44)" "$(git -C "$REPO-fork-pr-44" rev-parse HEAD 2>&1)"
nothing_ran "opening those"
# The user's own .envrc can run files from the folder it is in.
on_github 43 main; pr 43 x stranger/app
enter 43 >/dev/null
eq "one without an .envrc gets no copy of one's own" "$(head_of 43) no" \
	"$(git -C "$REPO-fork-pr-43" rev-parse HEAD 2>&1) $([[ -e $REPO-fork-pr-43/.envrc ]] && print yes || print no)"

print "\na pull request of the repo itself"
rm -f "${T:?}/direnv/whitelist" "${T:?}/claude"
enter 47 >/dev/null
eq "opens in its own branch" "patch" "$(git -C "$REPO-patch" branch --show-current 2>&1)"
eq "which tracks origin's" "origin/patch" "$(git -C "$REPO-patch" rev-parse --abbrev-ref '@{u}' 2>&1)"
eq "with the .envrc of the main worktree" "$(<"$REPO/.envrc")" "$(cat "$REPO-patch/.envrc" 2>&1)"
shows app-patch "[y/N]" 20 2>/dev/null && bad "and no question" "it asks" || ok "and no question"
rm -f "${T:?}/hit-"*(N)

# ─── an older direnv ──────────────────────────────────────────────────────────
print "\na direnv that starts nothing where an .envrc is blocked"
: >"$T/direnv/old"
rm -f "${T:?}/direnv/deny"*(N)
git worktree remove --force "$REPO-fork-pr-46"; git branch -qD fork-pr-46; tmux kill-session -t "=app-fork-pr-46:"
enter 46 >/dev/null
shows app-fork-pr-46 "[y/N]"; tmux send-keys -t "=app-fork-pr-46:" n; shows app-fork-pr-46 "Not started"
say_yes app-fork-pr-46
eq "the agent starts all the same" "$REPO-fork-pr-46"$'\nenv=' "$(head -n 2 "$T/claude" 2>&1)"
nothing_ran "the older direnv"

# ─── when it cannot be opened ─────────────────────────────────────────────────
print "\nwhen it cannot be opened"
# refused <what> <reason> <number>
refused() {
	local before=$(all_there) out
	out=$(enter $3)
	has "$1: it says why" "$2" "$out"
	eq "$1: nothing is opened or left behind" "$before" "$(all_there)"
}
on_github 30 theirs; pr 30 x stranger/app
: >"$T/direnv/whitelist"
refused "a direnv that cannot block an .envrc" "Your direnv.toml whitelists this folder" 30
nothing_ran "that"
rm -f "${T:?}/direnv/whitelist" "${T:?}/direnv/old"
git config extensions.worktreeConfig true
git config --worktree filter.mine.clean tools/filter
refused "git goes by another config" "in which nothing of it runs" 30
nothing_ran "that"
git config --worktree --unset filter.mine.clean
git config --unset extensions.worktreeConfig
git branch fork-pr-30
refused "a branch of one's own has the name" "and it is not for PR #30" 30
git branch -q -D fork-pr-30
git update-ref refs/remotes/origin/fork-pr-30 main
refused "a branch of the repo has it" "origin has a branch 'fork-pr-30'" 30
git update-ref -d refs/remotes/origin/fork-pr-30
mkdir "$REPO-fork-pr-30"
refused "the folder is there" "is there already" 30
rmdir "$REPO-fork-pr-30"
pr 30 x stranger/app '.headRefOid = "1234567890123456789012345678901234567890"'
refused "the head commit is not there" "could not get commit 123456789012, the head of PR #30" 30
pr 30 x stranger/app '.headRefOid = "--upload-pack=x"'
refused "what gh says is no commit" "could not read PR #30" 30
pr 30 x stranger/app
git -C "$HUB" update-ref -d refs/pull/30/head
refused "the PR's ref is gone" "could not get commit" 30
print -r -- $'select\npr:999' >"$T/fzf-out"
has "no such PR" "could not read PR #999" "$(picker)"
on_github 30 theirs
before=$(all_there)
has "an unattended spawn" "is from another repository than origin" "$(picker --spawn-pr-review 30 no-switch)"
eq "opens nothing" "$before" "$(all_there)"

print "\nreviewing all that are ready"
rm -f "${T:?}/claude"
on_github 29 main; pr 29 feat acme/app
git branch fork-pr-30
print 'review-all' >"$T/fzf-out"
out=$(picker)
has "one that cannot be opened" "and it is not for PR #30" "$out"
[[ -d $REPO-feat ]] && ok "does not stop the others" || bad "does not stop the others" "$out"
git branch -q -D fork-pr-30
eq "a review knows its PR" "CODING_AGENT_PR=45" "$(tmux show-environment -t "=app-fork-pr-45:" CODING_AGENT_PR 2>&1)"
nothing_ran "the reviews"

# ─── a clone of one's own fork ────────────────────────────────────────────────
print "\na clone of one's own fork, with the repo as upstream"
git clone -q --bare "$HUB" "$T/hub/Me/app.git"
git -C "$T/hub/Me/app.git" for-each-ref --format='delete %(refname)' refs/pull | git -C "$T/hub/Me/app.git" update-ref --stdin
git clone -q "$T/hub/Me/app.git" "$T/own/app" 2>/dev/null
cd "$T/own/app"
git remote add upstream "$HUB"
on_github 28 main; pr 28 patch me/app
enter 28 >/dev/null
eq "a PR of one's own opens in its branch" "patch" "$(git -C "$T/own/app-patch" branch --show-current 2>&1)"
enter 45 >/dev/null
eq "another's comes from upstream" "$(head_of 45)" "$(git -C "$T/own/app-fork-pr-45" rev-parse HEAD 2>&1)"
# In upstream itself, which is not another repo for the PR, but is for origin.
git -C "$FORK" checkout -q -b in-upstream main
git -C "$FORK" commit -q --allow-empty -m "in upstream"
on_github 27 in-upstream; pr 27 feat acme/app
tmux kill-session -t "=app-feat:"
on_github 26 in-upstream; pr 26 only-upstream acme/app
enter 27 >/dev/null
eq "one from a branch of upstream, with a name that origin has too" "$(head_of 27)" "$(git -C "$T/own/app-fork-pr-27" rev-parse HEAD 2>&1)"
enter 26 >/dev/null
eq "or has not" "$(head_of 26)" "$(git -C "$T/own/app-fork-pr-26" rev-parse HEAD 2>&1)"
eq "and no branch of that name is made" "" "$(git for-each-ref refs/heads/feat refs/heads/only-upstream)"
has "its row is marked" $'pr:27\t\e[33m' "$(picker --list-prs)"
tmux kill-session -t "=app-fork-pr-27:"; git worktree remove --force "$T/own/app-fork-pr-27"
has "an unattended spawn for it" "PR #27 is from another repository than origin" "$("$SCRIPTS/tmux-picker.sh" --spawn-pr-review 27 no-switch 2>&1 >/dev/null </dev/null)"

print "\na repo that was renamed since it was cloned"
ln -s app.git "$T/hub/acme/was.git"
git clone -q "$T/hub/acme/was.git" "$T/renamed/was" 2>/dev/null
cd "$T/renamed/was"
enter 47 >/dev/null
eq "its PR opens in its own branch" "patch" "$(git -C "$T/renamed/was-patch" branch --show-current 2>&1)"
has "and the row is marked" $'pr:47\t\e[33m' "$(picker --list-prs)"

print "\na pull request of the repo itself, whose branch here is not at its head"
PATCH=$T/renamed/was-patch
has_not_head="PR #47's head commit, "
lacks "one that is says nothing" "$has_not_head" "$(enter 47)"
git -C "$PATCH" commit -q --allow-empty -m mine
lacks "nor one with a commit on top" "$has_not_head" "$(enter 47)"
git -C "$PATCH" reset -q --hard HEAD~
on_github 47 in-upstream; pr 47 patch acme/app
has "one that is behind says so" "$has_not_head${$(head_of 47)[1,12]}, is not in this worktree" "$(enter 47)"
eq "and stays" "$(git rev-parse main)" "$(git -C "$PATCH" rev-parse HEAD)"
git -C "$PATCH" pull -q --ff-only origin refs/pull/47/head 2>/dev/null
eq "the command it names gets it" "$(head_of 47)" "$(git -C "$PATCH" rev-parse HEAD)"
on_github 25 in-upstream; pr 25 deleted acme/app
has "and so does one whose branch is gone from GitHub" "PR #25's head commit, " "$(enter 25)"
has "also to apex" "PR #25's head commit, " "$("$SCRIPTS/tmux-picker.sh" --spawn-pr-review 25 no-switch 2>&1 >/dev/null </dev/null)"
cd "$REPO"

# ─── and away with it ─────────────────────────────────────────────────────────
print "\nremoving one"
rm -f "${T:?}/hit-"*(N)
has "its config is set up" "fork-pr-48" "$(<.git/config)"
TMUX_DELTA_ASSUME_YES=1 picker --delete-wt "wt:$WT" >/dev/null
eq "takes its folder, branch, session and config" "" \
	"$(ls -d "$WT" 2>/dev/null)$(git for-each-ref '*fork-pr-48')$(sessions | grep -o 'fork-pr-48 ')$(grep fork-pr-48 .git/config)"
nothing_ran "removing it"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
