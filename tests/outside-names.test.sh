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
export XDG_CACHE_HOME=$T/cache
# Without these zsh -i can wait for an answer in a pane: it asks a new user
# questions, and Ubuntu's /etc/zsh/zshrc asks about folders others can write to.
: >"$HOME/.zshrc"
print 'skip_global_compinit=1' >"$HOME/.zshenv"

# What git takes in a branch name, and what a folder can be called as well.
RUNS='$(>hit-a)`>hit-b`&>hit-c&;>hit-d;|'
BRANCH="feat/-x'\"${RUNS}{}#1"
REPO="$T/r e'p\"o ${RUNS}"
ESC=$'\e'
# A title with all of that, a control sequence, and lines that look like rows.
TITLE="Fix \"it\" \\ and \\\" \\n \\\\ 'so' ${RUNS} #[fg=red]#(>hit-e)#{pid} ${ESC}[31mred${ESC}]0;t"$'\a'"	wt:/	x"$'\n'"issue:999	#999  more;"

# ─── a tmux server of our own, and the stubs ──────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin" "$T/gh"
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in switch-client | attach-session) exit 0 ;; esac
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
# Answers with a file from gh/, and puts what it was asked in gh.log.
cat >"$T/bin/gh" <<EOF
#!/usr/bin/env zsh
print -r -- "\${(qq)@}" >>'$T/gh.log'
case "\$*" in
	'auth status'*) exit 0 ;;
	*linkedPullRequests*) f=linked ;;
	'issue list'*) f=issues ;;
	'pr list'*)    f=prs ;;
	'issue view'*) f=issue ;;
	'pr view'*)    f=pr ;;
	*) exit 1 ;;
esac
i=\${@[(I)--jq]}
(( i )) && exec jq -r "\${@[i+1]}" "$T/gh/\$f"
exec cat "$T/gh/\$f"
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
git check-ref-format "refs/heads/$BRANCH" && ok "git takes the branch name used here" \
	|| bad "git takes the branch name used here" "$BRANCH"

jq -n --arg t "$TITLE" --arg b "$BRANCH" '
	[{number:7, title:$t, labels:[{name:$t}], assignees:[{login:"me"}]},
	 {number:8, title:"plain", labels:[], assignees:[]}]' >"$T/gh/issues"
jq -n --arg t "$TITLE" --arg b "$BRANCH" '
	[{number:41, title:$t, headRefName:$b, author:{login:"me"}, isDraft:false, reviewDecision:"",
	  statusCheckRollup:[{__typename:"StatusContext", state:"SUCCESS"}], mergedAt:null},
	 {number:42, title:"plain", headRefName:"plain", author:{login:"me"}, isDraft:false, reviewDecision:"",
	  statusCheckRollup:[{__typename:"StatusContext", state:"SUCCESS"}], mergedAt:null}]' >"$T/gh/prs"
jq '.[0]' "$T/gh/issues" >"$T/gh/issue"
jq '.[0] + {url:"https://x/41", state:"OPEN"}' "$T/gh/prs" >"$T/gh/pr"
print '{"linkedPullRequests":[]}' >"$T/gh/linked"

# ─── the lists ────────────────────────────────────────────────────────────────
print "a title in the picker's lists"
cd "$REPO"
for list key in --list-issues issue:7 --list-prs "pr:$BRANCH" --list-prs-ready "pr:$BRANCH" --list-prs-closed "pr:$BRANCH"; do
	out=$(picker $list)
	eq "$list: a row for each, and the key of each" \
		"$key"$'\n'"${${key:#pr:*}:+issue:8}${${(M)key:#pr:*}:+pr:plain}" "$(print -r -- "$out" | cut -f1)"
	has "$list: the title is as it was written" "Fix \"it\" \\ and \\\" \\n \\\\ 'so' $RUNS" "$out"
	eq "$list: without control characters" "$'" "${$(controls "$out")%\'}"
done

print "\nan issue's own pull request is offered"
jq -n --arg t "$TITLE" --arg b "$BRANCH" \
	'{linkedPullRequests:[{number:41, title:$t, headRefName:$b, state:"OPEN"}]}' >"$T/gh/linked"
out=$(picker --spawn-issue 7 autonomous no-switch "X_OUTSIDE=a;")
has "under its branch" "Open the existing PR branch ($BRANCH) instead?" "$out"
eq "its title is fit to print" "$'" "${$(controls "$out")%\'}"
ISSUE_S=${(M)${(f)"$(tmux list-sessions -F '#{session_name}')"}:#*-issue-7}
eq "what a spawn sets is set whole" "X_OUTSIDE=a;" "$(tmux show-environment -t "=$ISSUE_S:" X_OUTSIDE 2>&1)"
tmux kill-session -t "=$ISSUE_S"
print '{"linkedPullRequests":[]}' >"$T/gh/linked"

print "\ntmux-issue.sh"
: >"$T/fzf-out"
"$SCRIPTS/tmux-issue.sh" </dev/null >/dev/null 2>&1
out=$(<"$T/fzf-in")
eq "a row for each issue" $'7\n8' "$(print -r -- "$out" | cut -f1)"
has "the title is as it was written" "Fix \"it\" \\ and \\\" \\n \\\\ 'so' $RUNS" "$out"
eq "without control characters" "$'" "${$(controls "$out")%\'}"
rm -f "${T:?}/fzf-out"

print "\na branch that begins with a dash"
: >"$T/gh.log"
picker --spawn-pr-review -x no-switch >/dev/null
has "a review asks gh for it as a branch" "'--' '-x'" "$(<"$T/gh.log")"
: >"$T/gh.log"
print -r -- $'browse\npr:-x' >"$T/fzf-out"
( unset SSH_CONNECTION SSH_TTY; DISPLAY=:0 picker >/dev/null )
has "and so does opening it in the browser" "'--' '-x'" "$(<"$T/gh.log")"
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
eq "the branch" "$BRANCH" "$(drawn "$(tmux show-option -gqv @git_branch_cache)")"
eq "the repo" "${REPO:t}" "$(drawn "$(tmux show-option -gqv @git_repo_cache)")"
label="41: ${S#${REPO:t}-}"
eq "the session's label" "${label[1,24]}…" "$(drawn "$(tmux show-option -t "=$S:" -qv @session_label)")"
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
tmux kill-session -t "=$S2"

print "\nan agent's pane"
# Where the shell is dash, which does not know zsh's quotes for an ESC.
d="$T/d${ESC}[31m \$(>hit-f)'\""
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
print -r -- "$(sed -n '/^_copy_to_clipboard()/,/^}/p' "$SCRIPTS/tmux-picker.sh")"$'\n'"source '$SCRIPTS/lib/tmux-quote.sh'; _copy_to_clipboard 'https://x/a;'" >"$T/copy"
tmux run-shell "zsh '$T/copy' || true"
eq "a URL is copied whole" 'https://x/a;' "$(tmux show-buffer 2>&1)"
nothing_ran "the panes"

# ─── apex ─────────────────────────────────────────────────────────────────────
print "\napex"
cd "$REPO"
# As `init` leaves it, without its watcher.
tmux set-option -t mgr: @apex_role manager
tmux set-option -t mgr: @apex_repo "$REPO"
mkdir -p "$XDG_CACHE_HOME/tmux-delta/apex/mgr/members"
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
# The commands a manager is given have to name the member when they are run.
named() { local -a w=("${(@Q)${(z)1}}"); print -r -- "${w[3]:-}" }
out=$(APEX_STARTING_STALE=0 apex pending)
line=${(M)${(f)out}:#*session=$KEY *}
eq "the manager is told how to write to it" "$KEY" "$(named "${${line#*either \'}%% <continue*}")"
# With no id it would be the manager's.
tmux kill-pane -t "${${KEY##*:}:?no reviewer}"
out=$(apex recover)
has "a dead one is listed" "  $KEY  — role=monitor" "$out"
rm -f "${T:?}/agent"
out=$(APEX_RECOVER_NUDGE=0 apex recover --yes)
await "$T/agent"
has "and brought back" "Recovered $S:%" "$out"
eq "in its worktree" "$WT" "$(head -n 1 "$T/agent" 2>/dev/null)"
[[ ! -e $T/direnv-wrong ]] && ok "direnv is given the folder whole" || bad "direnv is given the folder whole" "$(<"$T/direnv-wrong")"
has "status names them" "$S" "$(apex status)"
nothing_ran "apex"

mkrepo "$T/b\\e[31mc\\n"
cd "$T/b\\e[31mc\\n"
has "a backslash in a folder is printed as one" "repo     : $T/b\\e[31mc\\n"$'\n' "$(apex authority)"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
