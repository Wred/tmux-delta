#!/usr/bin/env zsh
# Names and titles that somebody else can choose: branches, folders, titles of
# issues and pull requests, labels, logins. Each has to arrive as it is, or fit to
# print, wherever it goes: sh, tmux commands and formats, the status line, jq, the
# terminal. None of it may run (issue #175).
#
# All the payloads here do is make an empty file whose name begins with `hit`.
#
# Runs the real scripts against a real repo and a tmux server of its own, whose
# socket is in this suite's temp folder. gh, fzf, direnv and the agent are stubs.
#
# Run: tests/outside-names.test.sh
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
# Waits up to 15s for a file with something in it. Shows the panes if none comes.
await() {
	local i pane
	for i in {1..150}; do [[ -s $1 ]] && return 0; sleep 0.1; done
	for pane in ${(f)"$(tmux list-panes -a -F '#{pane_id}')"}; do
		print -ru2 -- "       pane $pane:"$'\n'"$(tmux capture-pane -p -t "$pane" | grep -v '^$' | tail -n 8)"
	done
	return 1
}
# Did anything run? Jobs that tmux starts for a `#( )` take a moment.
nothing_ran() {
	sleep 0.3
	local -a hits=("$_hermetic"/**/hit*(ND))
	(( ! ${#hits} )) && ok "$1: nothing was run" || bad "$1: nothing was run" "made: ${(j:, :)${(qqqq)hits:t}}"
	(( ! ${#hits} )) || rm -f -- "${hits[@]:?}"
}

T=$(mktemp -d "$TMPDIR/on.XXXXXX") || exit 1
T=${T:A}
[[ $T == ${TMPDIR:A}/on.?????? ]] || exit 1
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export XDG_CACHE_HOME=$T/cache LC_ALL=C.UTF-8
# Without these zsh -i can wait for an answer in a pane: it asks a new user
# questions, and Ubuntu's /etc/zsh/zshrc asks about folders others can write to.
: >"$HOME/.zshrc"
print 'skip_global_compinit=1' >"$HOME/.zshenv"

# What git takes in a branch name, and what a folder can be called as well.
RUNS='$(>hit-a)`>hit-b`&>hit-c&;>hit-d;|'
# What tmux replaces or runs in an argument that it expands. In lower case, as
# `gwta` makes a branch that way.
FORMATS='#(>hit-f)#h#{pid}'
BRANCH="feat/-x'\"${RUNS}{}${FORMATS}#1"
REPO="$T/r e'p\"o ${RUNS}${FORMATS}"
# U+009B, which a terminal can take for ESC [. git and tmux let it through.
ESC=$'\e' C1=$'\302\233'
AUTHOR="me#[reverse]${C1}31m;"
# A title with all of that, control sequences, and lines that look like rows.
TITLE="Fix \"it\" \\ and \\\" \\n \\\\ 'so' ${RUNS} #[fg=red]#(>hit-e)#{pid} ${ESC}[31mred${C1}31m${ESC}]0;t"$'\a'"	wt:/	x"$'\n'"issue:999	#999  more;"

# ─── a tmux server of our own, and the stubs ──────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin" "$T/gh"
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in switch-client | attach-session) exit 0 ;; esac
[ "\$1" != set-option ] || [ ! -f '$T/set-log' ] || printf '%s\n' "\$*" >>'$T/set-log'
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
# Answers with a file from gh/, and puts what it was asked in gh.log. One pull
# request is found as the real gh does it: `pr view` takes digits for a number, and
# leaves out forks when it goes by a branch.
export ON_GH=$T/gh GH_REFUSE=${SCRIPTS:h}/tests/lib/gh-refuse
cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env zsh
print -r -- "${(qq)@}" >>"$ON_GH.log"
"$GH_REFUSE" "$@" || exit 1
pick=.
case "$*" in
	'auth status'*) exit 0 ;;
	'api graphql'*)
		[[ ! -f $ON_GH/linked-fails ]] || { print -u2 'gh: something went wrong'; exit 1 }
		f=linked ;;
	'issue list'*) f=issues ;;
	'issue view'*) f=issue ;;
	'pr list'*) f=prs ;;
	'pr view'*)
		f=pr sel=
		a=("${@[3,-1]}")
		while (( $#a )); do
			case $a[1] in
				--json | --jq) shift 2 a ;;
				--) sel=$a[2]; break ;;
				*) sel=$a[1]; shift a ;;
			esac
		done
		[[ $sel != <-> ]] || f=all pick='.[] | select(.number == ($sel | tonumber))'
		[[ -z $sel || $sel == <-> ]] \
			|| f=all pick='map(select(.headRefName == $sel and (.isCrossRepository | not)))[0] // empty' ;;
	*) exit 1 ;;
esac
i=${@[(I)--jq]}
out=$(jq -r --arg sel "${sel:-}" "$pick" "$ON_GH/$f")
[[ -n $out ]] || { print -u2 'no pull requests found'; exit 1 }
(( ! i )) || out=$(jq -r "${@[i+1]}" <<<"$out")
print -r -- "$out"
EOF
# Answers with the file fzf-out, if there is one. Else presses enter on a row, as
# fzf does it: the key, quoted for sh, goes into the command that the picker's
# binding for enter gives.
cat >"$T/bin/fzf" <<EOF
#!/usr/bin/env zsh
cat >'$T/fzf-in'
[[ ! -f '$T/fzf-out' ]] || exec cat '$T/fzf-out'
row=\$("\$TMUX_PICKER" "\$(<'$T/fzf-list')" | grep -F -- "\$(<'$T/fzf-row')" | head -n 1)
act=\$("\$TMUX_PICKER" --on-enter "\$(<'$T/fzf-prompt')")
act=\${\${act#become\\(}%\\)}
key=\${(qq)\${row%%\$'\\t'*}}
act=\${act//'{1}'/\$key}
exec sh -c "\$act"
EOF
cat >"$T/bin/direnv" <<EOF
#!/usr/bin/env zsh
[[ \$1 == exec && -d \$2 ]] || { print -r -- "\${(qqqq)@}" >>'$T/direnv-wrong'; exit 1 }
shift 2
exec "\$@"
EOF
# The agent: writes down where and with what it was started, and is then a process
# called claude.
mkdir "$T/agentbin"
cp "$(whence -p perl)" "$T/agentbin/claude"
cat >"$T/bin/claude" <<EOF
#!/usr/bin/env zsh
{ print -r -- "\$PWD"; print -rl -- "\$@" } >'$T/agent.tmp'
mv '$T/agent.tmp' '$T/agent'
exec '$T/agentbin/claude' -e 'sleep 600'
EOF
print -r -- $'#!/bin/sh\nexec sleep 600' >"$T/bin/nvim"
# tmux's default-shell, which is given each command that is one line.
print -r -- "#!/bin/sh
[ \"\$1\" != -c ] || printf '%s\n' \"\$2\" >>'$T/shell-log'
exec /bin/sh \"\$@\"" >"$T/bin/plainsh"
# What these open or fetch stays here.
for name in open xdg-open; do print -r -- "#!/bin/sh"$'\n'"printf '%s\n' \"\$1\" >'$T/opened'" >"$T/bin/$name"; done
print -r -- $'#!/bin/sh\nexit 1' >"$T/bin/curl"
print -r -- "#!/bin/sh
case \"\$*\" in *current-context) echo 'ctx#[reverse]1;' ;; *) printf '%s' 'ns#[reverse]##2;' ;; esac" >"$T/bin/kubectl"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" SHELL=$(whence -p zsh) CODING_AGENT=claude
tmux -f /dev/null new-session -d -s mgr -x 200 -y 50 -c "$T" || exit 1
export TMUX="$T/sock,$(tmux display-message -p '#{pid}'),0"
export TMUX_PANE=$(tmux display-message -p -t mgr: '#{pane_id}')

picker() { "$SCRIPTS/tmux-picker.sh" "$@" </dev/null 2>&1 }
apex() { APEX_ASSUME_NONINTERACTIVE=1 "$SCRIPTS/tmux-apex.sh" "$@" </dev/null 2>&1 }
# enter <list option> <prompt> <part of the row>
enter() {
	print -r -- "$1" >"$T/fzf-list"; print -rn -- "$2" >"$T/fzf-prompt"; print -r -- "$3" >"$T/fzf-row"
	picker
}
# The control characters in a text that is printed, but for the colours the
# scripts put there themselves, and the ends of lines and keys.
controls() {
	setopt localoptions extendedglob
	local text=${1//$ESC\[[0-9;]#m/}
	print -rn -- "${(qqqq)${text//[^[:cntrl:]]/}//[$'\t\n']/}"
}
mkrepo() { git init -q -b main "$1" && git -C "$1" commit -q --allow-empty -m i }
mkrepo "$REPO"
# The head of each PR there is the one commit that there is.
git clone -q --bare "$REPO" "$T/o/r" 2>/dev/null
git -C "$REPO" remote add origin "$T/o/r"
HEAD_SHA=$(git -C "$REPO" rev-parse main)
for n in {41..53} 171; do git -C "$T/o/r" update-ref "refs/pull/$n/head" main; done
git check-ref-format "refs/heads/$BRANCH" && ok "git takes the branch name used here" \
	|| bad "git takes the branch name used here" "$BRANCH"

jq -n --arg t "$TITLE" --arg b "$BRANCH" '
	[{number:7, title:$t, labels:[{name:$t}], assignees:[{login:"me"}]},
	 {number:8, title:"plain", labels:[], assignees:[]}]' >"$T/gh/issues"
jq -n --arg t "$TITLE" --arg b "$BRANCH" --arg a "$AUTHOR" '
	[{number:41, title:$t, headRefName:$b, headRepository:{name:"r"}, headRepositoryOwner:{login:"o"}, author:{login:$a}, isDraft:false, reviewDecision:"",
	  statusCheckRollup:[{__typename:"StatusContext", state:"SUCCESS"}], mergedAt:null},
	 {number:42, title:"plain", headRefName:"plain", headRepository:{name:"r"}, headRepositoryOwner:{login:"o"}, author:{login:"me"}, isDraft:false, reviewDecision:"",
	  statusCheckRollup:[{__typename:"StatusContext", state:"SUCCESS"}], mergedAt:null}]' >"$T/gh/prs"
jq '.[0] + {url:"https://x/o/r/issues/7"}' "$T/gh/issues" >"$T/gh/issue"
jq '.[0] + {url:"https://x/41", state:"OPEN"}' "$T/gh/prs" >"$T/gh/pr"
C1_BRANCH="seq${C1}31m"
jq --arg c1 "$C1_BRANCH" --arg head "$HEAD_SHA" '
	def rest: {url:"https://x/o/r/pull/\(.number)", isCrossRepository:false, state:"OPEN", headRefOid:$head};
	def pr(n; b): {number:n, headRefName:b, title:"t", headRepository:{name:"r"}, headRepositoryOwner:{login:"o"}} | . + rest;
	map(. + rest)
	+ [pr(43; $c1), pr(44; "-x"), pr(45; "171"), pr(171; "other"), pr(46; "twice"), pr(47; "twice"), pr(49; "semi;"),
	   (pr(48; "forked"), pr(52; "twice"), pr(53; "main") | .isCrossRepository = true | .headRepositoryOwner.login = "stranger")]
	' "$T/gh/prs" >"$T/gh/all"
# linked <jq list of the PRs that close the issue>
linked() {
	jq -n --arg t "$TITLE" --arg b "$BRANCH" '
		def pr(n; b): {number:n, title:$t, headRefName:b, state:"OPEN", isCrossRepository:false,
			repository:{nameWithOwner:"o/r"}};
		{data:{repository:{issue:{closedByPullRequestsReferences:{nodes:('"$1"')}}}}}' >"$T/gh/linked"
}
linked '[]'

# ─── the lists ────────────────────────────────────────────────────────────────
print "a title in the picker's lists"
cd "$REPO"
for list keys in --list-issues $'issue:7\nissue:8' --list-prs $'pr:41\npr:42' --list-prs-ready $'pr:41\npr:42' --list-prs-closed $'pr:41\npr:42'; do
	out=$(picker $list)
	eq "$list: a row for each, and the key of each" "$keys" "$(print -r -- "$out" | cut -f1)"
	has "$list: the title is as it was written" "Fix \"it\" \\ and \\\" \\n \\\\ 'so' $RUNS" "$out"
	eq "$list: without control characters" "$'" "${$(controls "$out")%\'}"
done

print "\nan issue's own pull request is offered"
linked '[pr(48; "forked") + {isCrossRepository:true},
	pr(44; "elsewhere") + {repository:{nameWithOwner:"o/other"}},
	pr(50; "old") + {state:"MERGED"},
	pr(41; $b)]'
: >"$T/gh.log"
out=$("$SCRIPTS/tmux-picker.sh" --spawn-issue 7 autonomous no-switch "X_OUTSIDE=a;" </dev/null 2>"$T/err")
err=$(<"$T/err")
has "a spawn says so on stderr" "already has an open PR: #41" "$err"
has "and names its branch" "not opening that one ($BRANCH)" "$err"
has "it goes on to its own" "apex-session" "$out"
eq "its title is fit to print" "$'" "${$(controls "$err")%\'}"
ISSUE_S=${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-issue-7}
has "its own branch is named after its title" "-fix-it-and-n-so-hit-a" "$ISSUE_S"
eq "what a spawn sets is set whole" "X_OUTSIDE=a;" "$(tmux show-environment -t "=$ISSUE_S:" X_OUTSIDE 2>&1)"
has "asked of the host and repo that gh named" "'--hostname' 'x' '-f' 'owner=o' '-f' 'name=r' '-F' 'number=7'" "$(<"$T/gh.log")"
tmux kill-session -t "=$ISSUE_S"

print "\nwhen gh cannot say whether there is one"
: >"$T/gh/linked-fails"
out=$(picker --spawn-issue 8 autonomous no-switch)
has "its reason is shown" "gh: something went wrong" "$out"
has "and what could not be done" "Could not check issue #8 for an open PR" "$out"
rm -f "${T:?}/gh/linked-fails"
tmux kill-session -t "=${ISSUE_S%-7}-8"
linked '[]'

print "\ntmux-issue.sh"
: >"$T/fzf-out"
"$SCRIPTS/tmux-issue.sh" </dev/null >/dev/null 2>&1
out=$(<"$T/fzf-in")
eq "a row for each issue" $'7\n8' "$(print -r -- "$out" | cut -f1)"
has "the title is as it was written" "Fix \"it\" \\ and \\\" \\n \\\\ 'so' $RUNS" "$out"
eq "without control characters" "$'" "${$(controls "$out")%\'}"
print -r -- $'\n9\tx' >"$T/fzf-out"
"$SCRIPTS/tmux-issue.sh" </dev/null >/dev/null 2>&1
out=${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-issue-9}
has "the branch of one is named after its title" "-fix-it-and-n-so-hit-a" "$out"
[[ -z $out ]] || tmux kill-session -t "=$out:"
rm -f "${T:?}/fzf-out"

print "\na branch that begins with a dash"
has "is refused" "a branch name cannot begin with '-': -x" "$(picker --spawn-pr-review 44 no-switch)"

print "\na pull request goes by its number"
# reviewed <number> <branch> — the PR that the session of this branch is for, after
# a review was started.
reviewed() {
	local s="=${REPO:t}-$2:"
	picker --spawn-pr-review "$1" no-switch >/dev/null
	tmux show-environment -t "$s" CODING_AGENT_PR 2>&1
	tmux kill-session -t "$s" 2>/dev/null
}
eq "with a branch named like another's number" "CODING_AGENT_PR=45" "$(reviewed 45 171)"
eq "and that other one" "CODING_AGENT_PR=171" "$(reviewed 171 other)"
eq "one of two with the same branch" "CODING_AGENT_PR=46" "$(reviewed 46 twice)"
eq "and the other of them" "CODING_AGENT_PR=47" "$(reviewed 47 twice)"
has "no branch is taken for one" "could not read PR #twice" "$(picker --spawn-pr-review twice no-switch)"
print -r -- $'browse\npr:45' >"$T/fzf-out"
( unset SSH_CONNECTION SSH_TTY; DISPLAY=:0 picker >/dev/null )
await "$T/opened"
eq "opened in the browser" "https://x/o/r/pull/45" "$(cat "$T/opened" 2>&1)"
rm -f "${T:?}/fzf-out"
nothing_ran "the lists"

# ─── all the way: a pull request from the list to its agent ──────────────────
print "\na pull request, opened from the list"
rm -f "${T:?}/agent"
out=$(enter --list-prs "  PRs> " "#41 ")
WT="$REPO-${${BRANCH//\//-}:l}"
[[ -d $WT ]] && ok "its worktree is made" || bad "its worktree is made" "$out"
S=${WT:t}
eq "its session is there, in that folder" "$WT" "$(tmux display-message -p -t "=$S:" '#{session_path}' 2>&1)"
await "$T/agent"
eq "its agent runs there" "$WT" "$(head -n 1 "$T/agent" 2>/dev/null)"
[[ ! -e $T/direnv-wrong ]] && ok "direnv is given the folder whole" || bad "direnv is given the folder whole" "$(<"$T/direnv-wrong")"
nothing_ran "opening it"

print "\nits pills"
tmux run-shell -t "=$S:" "'$SCRIPTS/tmux-git-status-refresh.sh'"
tmux run-shell -t "=$S:" "'$SCRIPTS/tmux-pr-status-refresh.sh' --current"
# What the status line draws: `##` is a `#`, and a `#[` that is left is a style.
drawn() {
	[[ ${1//\#\#/} != *'#['* ]] && print -r -- "${1//\#\#/#}" || print -r -- "with a style: $1"
}
value=$(tmux show-option -gqv @git_pr_title_cache)
has "the title is drawn as it was written" "$RUNS #[fg=red]#(>hit-e)#{pid} " "$(drawn "$value")"
[[ $value == *'more;' ]] && ok "up to its last character" || bad "up to its last character" "$value"
eq "the author, without control characters" "${AUTHOR//$C1/ }" "$(drawn "$(tmux show-option -gqv @git_pr_author_cache)")"
eq "the title has none either" "$'" "${$(controls "$value")%\'}"
eq "the branch" "$BRANCH" "$(drawn "$(tmux show-option -gqv @git_branch_cache)")"
eq "the repo" "${REPO:t}" "$(drawn "$(tmux show-option -gqv @git_repo_cache)")"
label="41: ${S#${REPO:t}-}"
eq "the session's label" "${label[1,24]}…" "$(drawn "$(tmux show-option -t "=$S:" -qv @session_label)")"
: >"$T/set-log"
tmux run-shell -t "=$S:" "'$SCRIPTS/tmux-git-status-refresh.sh'"
tmux run-shell -t "=$S:" "'$SCRIPTS/tmux-pr-status-refresh.sh' --current"
eq "the same again sets nothing" "" "$(<"$T/set-log")"
rm -f "${T:?}/set-log"
nothing_ran "the pills"

print "\na folder and a context with a style in them"
# No branch can hold a `[`.
mkrepo "$T/app"
S2='app-a#[reverse]b#1#2#3#4#5'
tmux new-session -d -s "$S2" -c "$T/app" /bin/sh
zsh -c 'source "$1"; delta_session_label "$2" "$3"' _ "$SCRIPTS/lib/session-label.sh" "$S2" "$T/app"
label() { drawn "$(tmux show-option -t "=$S2:" -qv @session_label)" }
eq "the label" "${S2#app-}" "$(label)"
tmux run-shell -t "=$S2:" "'$SCRIPTS/tmux-pr-status-refresh.sh' --current"
eq "cut to 20 characters behind a PR's number" "41: a#[reverse]b#1#2#3#4…" "$(label)"
tmux run-shell -t "=$S2:" "'$SCRIPTS/tmux-kube-status-refresh.sh'"
eq "the kube context" 'ctx#[reverse]1;' "$(drawn "$(tmux show-option -gqv @kube_context_cache)")"
eq "the kube namespace" 'ns#[reverse]##2;' "$(drawn "$(tmux show-option -gqv @kube_namespace_cache)")"
git -C "$T/app" remote add origin 'git@../../outside:x/y'
tmux run-shell -t "=$S2:" "'$SCRIPTS/tmux-git-status-refresh.sh'"
eq "a host's name makes no path" "no" "$([[ -e $HOME/outside ]] && print yes || print no)"
# Also where the locale is not UTF-8.
git -C "$T/app" checkout -q -b "$C1_BRANCH"
git -C "$T/app" remote set-url origin 'https://someone:s3cret@git.example:8443/x/y'
tmux run-shell -t "=$S2:" "LC_ALL=C '$SCRIPTS/tmux-git-status-refresh.sh'"
eq "a control character in a branch becomes a space" "seq 31m" "$(tmux show-option -gqv @git_branch_cache)"
eq "no password gets into the name of a file" ".._.._outside git.example_8443" "$(cd "$HOME/.cache/tmux-git-service" && print -r -- *(D))"
LC_ALL=C zsh -c 'source "$1"; delta_session_label "$2" "$3"' _ "$SCRIPTS/lib/session-label.sh" "$S2" "$T/app"
tmux rename-session -t "=$S2:" "app-$C1_BRANCH"
S2="app-$C1_BRANCH"
LC_ALL=C zsh -c 'source "$1"; delta_session_label "$2" "$3"' _ "$SCRIPTS/lib/session-label.sh" "$S2" "$T/app"
eq "and one in a label" "seq 31m" "$(label)"
tmux kill-session -t "=$S2:"

print "\nan agent's pane"
# Where the shell is dash, which does not know zsh's quotes for an ESC.
d="$T/d${ESC}[31m \$(>hit-g)'\""
mkdir "$d"
tmux set-option -g default-shell /bin/sh
rm -f "${T:?}/agent"
tmux new-session -d -s odd -c "$d" "$SCRIPTS/tmux-dev-layout.sh"
await "$T/agent"
eq "is in its session's folder" "$d" "$(head -n 1 "$T/agent" 2>/dev/null)"
[[ ! -e $T/direnv-wrong ]] && ok "and so is its .envrc" || bad "and so is its .envrc" "$(<"$T/direnv-wrong")"
rm -f "${T:?}/direnv-wrong"
tmux kill-session -t "=odd"
tmux set-option -g default-shell "$SHELL"
print -r -- "$(sed -n '/^_copy_to_clipboard()/,/^}/p' "$SCRIPTS/tmux-picker.sh")"$'\n'"source '$SCRIPTS/lib/tmux-literal.sh'; _copy_to_clipboard 'https://x/a;'" >"$T/copy"
tmux run-shell "zsh '$T/copy' || true"
eq "a URL is copied whole" 'https://x/a;' "$(tmux show-buffer 2>&1)"
nothing_ran "the panes"

# ─── apex ─────────────────────────────────────────────────────────────────────
print "\napex"
cd "$REPO"
# tmux ends a command at an argument that ends in `;`.
MGR='mgr;'
tmux rename-session -t mgr: 'mgr\;'
# As `init` leaves it, without its watcher.
tmux set-option -t "$MGR:" @apex_role manager
tmux set-option -t "$MGR:" @apex_repo "$REPO"
mkdir -p "$XDG_CACHE_HOME/tmux-delta/apex/$MGR/members"
tmux set-option -g default-shell "$T/bin/plainsh"
rm -f "${T:?}/agent"
out=$(apex spawn --issue 7 --agent claude --agent-flags bypassPermissions)
await "$T/agent"
has "a worker for the issue is spawned" "Spawned worker: $ISSUE_S" "$out"
eq "its agent runs in its worktree" "$T/$ISSUE_S" "$(head -n 1 "$T/agent" 2>/dev/null)"
rm -f "${T:?}/agent"
out=$(apex spawn --review-pr 41 --role monitor --agent claude --agent-flags bypassPermissions)
await "$T/agent"
has "a reviewer for the PR gets a pane in its session" "Spawned monitor: $S:%" "$out"
eq "its agent runs in its worktree" "$WT" "$(head -n 1 "$T/agent" 2>/dev/null)"
KEY=${${(M)${(f)out}:#Spawned*}#Spawned monitor: }
# Also where two have the same branch.
apex spawn --review-pr 47 --role monitor --agent claude --agent-flags bypassPermissions >/dev/null
eq "a review is for the PR that was named" "CODING_AGENT_PR=47" "$(tmux show-environment -t "=${REPO:t}-twice:" CODING_AGENT_PR 2>&1)"
tmux kill-session -t "=${REPO:t}-twice:"
# The commands a manager is given have to name the member when they are run.
# named <text before the command> <text behind the member's name> <output>
named() {
	local -a w=("${(@Q)${(z)${3#*$1}%%$2*}}")
	print -r -- "${w[-1]:-}"
}
# record <json> — put this in its record.
record() {
	zsh -c 'source "$1"; apex_member_merge "$2" "$3" "$4"' _ "$SCRIPTS/lib/apex-state.sh" "$MGR" "$KEY" "$1"
}
out=$(APEX_STARTING_STALE=0 apex pending)
eq "the manager is told how to write to it" "$KEY" "$(named "either '" " <continue" "$out")"
tmux set-option -p -t "${KEY##*:}" @agent_needs_attention 1
record '{"status":"attention","seq":5,"pinged_seq":4}'
eq "how to look at it" "$KEY" "$(named "look at it with '" "' before" "$(apex pending)")"
print 'API Error: 500' >"$(tmux display-message -p -t "${KEY##*:}" '#{pane_tty}')"
record '{"status":"attention","seq":6,"pinged_seq":5}'
eq "how to have it go on" "$KEY" "$(named "carry on with '" " <continue" "$(apex pending)")"
record '{"pair":"x:%99","pair_role":"reviewer","pair_round":3,"pair_max_rounds":3}'
eq "how to resume its reviews" "$KEY" "$(named "Raise it: " " --max-rounds" "$(apex pair-resume "$KEY")")"
record '{"pair":null,"pair_role":null}'
# With no id it would be the manager's.
tmux kill-pane -t "${${KEY##*:}:?no reviewer}"
record '{"gone":1}'
eq "how to bring it back" "$KEY" "$(named "may not have finished. '" "' shows" "$(apex pending)")"
out=$(apex recover)
has "a dead one is listed" "  $KEY  — role=monitor" "$out"
rm -f "${T:?}/agent"
out=$(APEX_RECOVER_NUDGE=0 apex recover --yes)
await "$T/agent"
has "and brought back" "Recovered $S:%" "$out"
eq "in its worktree" "$WT" "$(head -n 1 "$T/agent" 2>/dev/null)"
[[ ! -e $T/direnv-wrong ]] && ok "direnv is given the folder whole" || bad "direnv is given the folder whole" "$(<"$T/direnv-wrong")"
has "status names them" "$S" "$(apex status)"

print "\na pull request from a fork"
# all_there — the worktrees, branches, panes and members.
all_there() {
	git worktree list
	git for-each-ref
	tmux list-panes -a -F '#{session_name} #{pane_id}'
	ls "$XDG_CACHE_HOME/tmux-delta/apex/$MGR/members"
}
before=$(all_there)
for pr branch in 48 "a new name" 52 "the name of a branch here" 53 "main"; do
	has "$branch: the picker starts none for apex" "PR #$pr is from another repository than origin" "$(picker --spawn-pr-review $pr no-switch)"
	out=$(apex spawn --review-pr $pr --role monitor --agent claude --agent-flags bypassPermissions)
	eq "$branch: no review is started" 1 $?
	has "$branch: and it says why" "PR #$pr is from a fork" "$out"
done
eq "nothing is made for them" "$before" "$(all_there)"

print "\na reviewer beside what is open already"
for pr branch what in 43 "$C1_BRANCH" "a control character" 49 "semi;" "a semicolon at the end"; do
	rm -f "${T:?}/agent"
	picker --spawn-pr-review $pr no-switch >/dev/null
	await "$T/agent"
	rm -f "${T:?}/agent"
	apex spawn --review-pr $pr --role monitor --agent claude --agent-flags bypassPermissions >/dev/null
	await "$T/agent"
	eq "with $what in the branch: it is in its worktree" "$REPO-$branch" "$(head -n 1 "$T/agent" 2>/dev/null)"
	tmux kill-session -t "=${REPO:t}-$branch:"
done

print "\na name that ends in a semicolon"
# Without, and with another session that has the name without it.
semi="${REPO:t}-semi;"
for other in "" "${REPO:t}-semi"; do
	if [[ -n $other ]]; then
		tmux kill-session -t "=$semi:"
		tmux new-session -d -s "${other//\#/##}" -c "$T" /bin/sh
	fi
	beside=${other:+, beside another,}
	rm -f "${T:?}/agent"
	out=$(apex spawn --review-pr 49 --role monitor --agent claude --agent-flags bypassPermissions 2>&1)
	await "$T/agent"
	eq "a spawn there$beside starts the agent" "$REPO-semi;" "$(head -n 1 "$T/agent" 2>/dev/null)"
	has "and$beside says in which session" "Spawned monitor: $semi"$'\n' "$out"
	eq "which$beside is marked as that folder's" "${REPO:A}-semi;" "$(tmux show-option -t "=$semi:" -qv @delta_session_dir)"
	again=$(apex spawn --review-pr 49 --role monitor --agent claude --agent-flags bypassPermissions 2>&1)
	has "and$beside is found again" "Spawned monitor: $semi:%" "$again"
	eq "the other has no pane more" "${other:+1}" "${other:+$(tmux list-panes -s -t "=$other:" | grep -c .)}"
done
mkrepo "$T/tail;"
pane=$(tmux new-session -dP -F '#{pane_id}' -s 'tail\;' -c "$T/tail\;" "$T/agentbin/claude" -e 'sleep 600')
TMUX_PANE=${pane:?no pane} "$SCRIPTS/agent-tmux-status.sh" set
eq "its session shows that an agent is working" "1" "$(tmux show-option -t 'tail;:' -qv @agent_working)"
has "with an icon" "#[fg=" "$(tmux show-option -t 'tail;:' -qv @agent_icons)"
apex _register-member "${pane:?no pane}" "$MGR" worker issue:7 "$T/tail;" "" bypassPermissions autonomous claude "" 7 "" conv >/dev/null
# A conversation to resume, after which recover says how to write to the member.
slug=${${:-$T/tail;}//[^a-zA-Z0-9]/-}
mkdir -p "$HOME/.claude/projects/$slug"
jq -nc --arg d "$T/tail;" '{type:"user", cwd:$d, sessionId:"conv", message:{role:"user", content:"x"}}' \
	>"$HOME/.claude/projects/$slug/conv.jsonl"
eq "a member knows its manager" "$MGR" "$(tmux show-option -p -t "$pane" -qv @apex_session)"
tmux kill-session -t 'tail;:'
rm -f "${T:?}/agent"
out=$(APEX_RECOVER_NUDGE=0 apex recover --yes "tail;:$pane")
await "$T/agent"
has "a dead one is brought back" "Recovered tail;:%" "$out"
new=${${${(M)${(f)out}:#Recovered*}#Recovered }% \(*}
eq "and the manager is told how to write to it" "$new" "$(named "yourself: " " <continue" "$out")"
eq "in its folder" "$T/tail;" "$(head -n 1 "$T/agent" 2>/dev/null)"
eq "with its label" "tail;" "$(tmux show-option -t 'tail;:' -qv @session_label)"
eq "no agent's command went through tmux's default-shell" "" "$(grep direnv "$T/shell-log" 2>/dev/null)"
nothing_ran "apex"
tmux set-option -g default-shell "$SHELL"

# ─── what a terminal gets to see ──────────────────────────────────────────────
print "\nthe status line of an attached client"
# The plugin as it is, with scripts that do nothing: the pills are set already.
mkdir -p "$T/plugin/scripts"
cp "$ROOT_DIR/tmux-delta.tmux" "$T/plugin/"
cp -R "$SCRIPTS/lib" "$T/plugin/scripts/lib"
for name in ${(u)${(f)"$(grep -o '[A-Za-z0-9_-]*\.sh' "$ROOT_DIR/tmux-delta.tmux")"}}; do
	[[ -e $T/plugin/scripts/$name ]] || print '#!/bin/sh' >"$T/plugin/scripts/$name"
	chmod +x "$T/plugin/scripts/$name"
done
tmux new-session -d -s 'raw#[reverse]x' -c "$HOME" /bin/sh
tmux new-session -d -s "app-$C1_BRANCH" -c "$T/app" /bin/sh
zsh -c 'source "$1"; delta_session_label "$2" "$3"' _ "$SCRIPTS/lib/session-label.sh" "app-$C1_BRANCH" "$T/app"
# Of the sessions, tmux takes the one used last for the current one.
tmux run-shell "TMUX_PANE='$(tmux display-message -p -t "=$S:" '#{pane_id}')' '$SCRIPTS/tmux-git-status-refresh.sh'"
"$T/plugin/tmux-delta.tmux" >/dev/null 2>&1
outer() { "$REAL_TMUX" -S "$T/outer" "$@" }
outer -f /dev/null new-session -d -s o -x 3000 -y 12 \
	"sleep 1; exec env -u TMUX -u TMUX_PANE '$REAL_TMUX' -S '$T/sock' attach -t '$(tmux display-message -p -t "=$S:" '#{session_id}')'"
outer pipe-pane -t o "cat >'$T/sent'"
for i in {1..50}; do
	lines=("${(@f)$(outer capture-pane -p -t o)}")
	[[ ${lines[2]:-} != *more\;* ]] || break
	sleep 0.1
done
has "a session's name, as it is" "raw#[reverse]x" "${lines[1]}"
has "a label" "${label[1,24]}…" "${lines[1]}"
has "the repo" "${REPO:t}" "${lines[2]}"
has "the author" "${AUTHOR//$C1/ }" "${lines[2]}"
has "the title" "$RUNS #[fg=red]#(>hit-e)#{pid} " "${lines[2]}"
eq "no control sequence of theirs is sent" "0" "$(LC_ALL=C grep -c "$C1" "$T/sent")"
outer kill-server
nothing_ran "the status line"

mkrepo "$T/b\\e[31mc\\n"
cd "$T/b\\e[31mc\\n"
has "a backslash in a folder is printed as one" "repo     : $T/b\\e[31mc\\n"$'\n' "$(apex authority)"

# Last, as the sessions made here start agents of their own.
# in_terminal <picker arguments> — in a pane, so that stdin is a terminal.
in_terminal() {
	rm -f "${T:?}/status" "${T:?}/out" "${T:?}/err"
	# Not with -c, which would expand what is in the path.
	tmux new-window -d -t mgr: -n asked \
		"cd ${(qq)REPO} && ${(qq)SCRIPTS}/tmux-picker.sh ${(j: :)${(qq)@}} >${(qq)T}/out 2>${(qq)T}/err; echo \$? >${(qq)T}/status"
}
await() { local i; for i in {1..$1}; do [[ -s $T/status ]] && return 0; sleep 0.1; done; return 1 }
# shown <text> — until the pane or its output has it.
shown() {
	local i
	for i in {1..100}; do
		[[ "$(tmux capture-pane -p -J -t mgr:asked 2>/dev/null)$(cat "$T/out" 2>/dev/null)" == *"$1"* ]] && return 0
		sleep 0.1
	done
	return 1
}

print "\nwith a terminal"
cd "$REPO"
linked '[pr(41; "feat")]'
in_terminal --spawn-issue 21 autonomous no-switch
await 100 && ok "a spawn asks nothing" || bad "a spawn asks nothing" "still running"
has "and says on stderr that there is a PR" "already has an open PR: #41" "$(<"$T/err")"
has "and reports its session" "apex-session" "$(<"$T/out")"
tmux kill-window -t mgr:asked 2>/dev/null

# What the picker's own window does with the row of an issue. A branch with
# U+009B in it is cleaned where it is shown.
linked '[pr(43; "seq\u009b31m")]'
print -r -- $'autonomous\nissue:22' >"$T/fzf-out"
in_terminal
shown "instead?" && ok "it asks" || bad "it asks" "$(<"$T/out")"
asked="$(tmux capture-pane -p -J -t mgr:asked)$(<"$T/out")"
has "with the branch name" "Open the existing PR branch (seq 31m) instead?" "$asked"
tmux send-keys -t mgr:asked n
await 100 && ok "and goes on after n" || bad "and goes on after n" "still running"

# Another PR has the number that this one's branch is named like.
linked '[pr(45; "171")]'
print -r -- $'autonomous\nissue:22' >"$T/fzf-out"
for s in ${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-issue-22}; do tmux kill-session -t "=$s"; done
git -C "$REPO" worktree remove --force "${$(git -C "$REPO" worktree list --porcelain | sed -n 's/^worktree \(.*-issue-22\)$/\1/p')}"
git -C "$REPO" branch -q -D "$(git -C "$REPO" branch --list --format='%(refname:short)' '*-issue-22')"
in_terminal
shown "instead?"
tmux send-keys -t mgr:asked y
await 100 && ok "and ends after y" || bad "and ends after y" "still running"
opened=(${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-(171|other|issue-22)})
eq "y opens that PR, by its number" "${REPO:t}-171" "${(F)opened}"
eq "and makes no branch for the issue" "" "$(git -C "$REPO" branch --list '*-issue-22')"
tmux kill-session -t "=${REPO:t}-171:"

linked '[]'
: >"$T/gh/linked-fails"
issue_branch() { git -C "$REPO" branch --list "*-issue-$1" }
for key n made in Escape 23 "" x 24 one; do
	print -r -- $'autonomous\nissue:'$n >"$T/fzf-out"
	in_terminal
	shown "press any key" && ok "when gh fails it waits" || bad "when gh fails it waits" "$(<"$T/out")"
	tmux send-keys -t mgr:asked $key
	await 100 && ok "and ends after $key" || bad "and ends after $key" "still running"
	if [[ -n $made ]]; then
		has "$key makes the branch" "-issue-$n" "$(issue_branch $n)"
	else
		eq "$key makes no branch" "" "$(issue_branch $n)"
	fi
done
rm -f "${T:?}/gh/linked-fails" "${T:?}/fzf-out"
for s in ${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-issue-2[0-9]}; do tmux kill-session -t "=$s"; done

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
