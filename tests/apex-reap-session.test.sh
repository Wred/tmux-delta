#!/usr/bin/env zsh
# Which tmux sessions `reap` closes (issue #122). It may close one tmux-delta
# made for the worktree it removes. Never the manager's, never one of the
# user's, and not one where a pane runs something that is not the member's.
#
# Against a real tmux server on a private socket, with real worktrees, and with
# the panes of a finished member laid out by tmux-dev-layout.sh itself. The agent
# and the editor are copies of perl under their names.
#
# Run: tests/apex-reap-session.test.sh
#      REAP_TEST_SCRIPTS=<dir> runs it against another copy of the scripts.

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${REAP_TEST_SCRIPTS:-${0:A:h:h}/scripts}"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/rs.XXXXXX")
TMPROOT=${TMPROOT:A}

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}
contains() {
	if [[ $3 == *$2* ]]; then ok "$1"
	else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}

# ─── a server of our own ─────────────────────────────────────────────

REAL_TMUX=$(whence -p tmux)
REAL_GIT=$(whence -p git)
SOCK="$TMPROOT/s"
BIN="$TMPROOT/bin"; mkdir -p "$BIN"
print -r -- "#!/bin/sh
[ \"\$1\" = run-shell ] && exit 0
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
# $TMPROOT/hook runs once, when the worktree is being removed.
print -r -- "#!/bin/sh
case \"\$*\" in *'worktree remove'*)
  [ ! -f '$TMPROOT/hook' ] || { mv '$TMPROOT/hook' '$TMPROOT/hook.ran'; . '$TMPROOT/hook.ran'; } ;;
esac
exec '$REAL_GIT' \"\$@\"" > "$BIN/git"
for name in claude nvim codex; do cp "$(whence -p perl)" "$BIN/$name"; done
# dev-layout asks which agent the pane will run, then launches it.
print -r -- "#!/bin/sh
case \"\$*\" in *__delta_agent__*) echo __delta_agent__=claude; exit 0 ;; esac
exec '$BIN/claude' -e 'sleep 600'" > "$BIN/direnv"
print -r -- "#!/bin/sh
exit 1" > "$BIN/gh"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
export XDG_CACHE_HOME="$TMPROOT/cache"
export DEV_EDITOR="$BIN/nvim -e 'sleep 600'"

# By pid: the server on our own socket, and no other.
stop_server() {
	local pid=$(tmux display-message -p '#{pid}' 2>/dev/null)
	[[ $pid == <-> ]] || return 0
	kill $pid
	while kill -0 $pid 2>/dev/null; do sleep 0.05; done
}
trap 'stop_server' EXIT

APEX_ROOT="$XDG_CACHE_HOME/tmux-delta/apex"
MEMBERS="$APEX_ROOT/mgr/members"
mkdir -p "$MEMBERS"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
	GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q --bare "$TMPROOT/remote.git"
git init -q "$TMPROOT/repo"
git -C "$TMPROOT/repo" commit -q --allow-empty -m init
git -C "$TMPROOT/repo" remote add origin "$TMPROOT/remote.git"
ln -s "$TMPROOT" "$TMPROOT/link"
# worktree <name> — a clean, pushed one. Sets TREE.
worktree() {
	TREE="$TMPROOT/$1"
	git -C "$TMPROOT/repo" worktree add -q -b "$1" "$TREE" >/dev/null 2>&1
	git -C "$TREE" push -q origin "$1" 2>/dev/null
}

# The manager runs in a worktree of its own, which a member is given below.
worktree tree-mgr
TMUX= tmux new-session -d -s mgr -x 200 -y 50 -c "$TREE" zsh -f
tmux set-option -g default-shell "$(whence -p zsh)"
tmux set-option -g default-command "zsh -f"
tmux set-option -t mgr @apex_role manager
export TMUX="$SOCK,0,0" TMUX_PANE="$(tmux display-message -p -t mgr '#{pane_id}')"

apex() { "$SCRIPTS/tmux-apex.sh" "$@" }
lib() {
	local code="$1"; shift
	zsh -fc 'script=$1 code=$2; shift 2; args=("$@"); set --; source "$script" >/dev/null 2>&1
		set -- "${args[@]}"; eval "$code"' x "$SCRIPTS/tmux-apex.sh" "$code" "$@"
}
# reap [--yes] — with the PR of every member merged.
reap() {
	( cd "$TMPROOT/repo" && lib '_reap_live_pr_state() { jq -c ".pr_state = \"MERGED\"" <<< "$1" }
		_cmd_reap "$@"' "$@" 2>&1 ) || true
}

wait_for() {
	local -i i
	for (( i = 0; i < 200; i++ )); do
		eval "$1" && return 0
		sleep 0.05
	done
	print -u2 -- "never happened: $1"
	return 1
}
cmd_of() { tmux display-message -p -t "$1" '#{pane_current_command}' }
# The pane of a session's first window that is not <pane>.
other_pane() { tmux list-panes -t "$1" -F '#{pane_id}' | grep -vxF -- "$2" | head -n 1 }
first_pane() { tmux display-message -p -t "$1" '#{pane_id}' }
panes() { tmux list-panes -a -F '#{pane_id}' | grep -xF -e "$1" -e "${2:-$1}" | paste -sd' ' - || true }
sessions() { tmux list-sessions -F '#S' | grep -xF -e "$1" -e "${2:-$1}" | paste -sd' ' - || true }
there() { [[ -d $1 ]] && print yes || print no }
records() { local -a all=("$MEMBERS"/*.json(N:t:r)); print -r -- "$all" }
clean() {
	local s
	for s in "$@"; do tmux kill-session -t "=$s" 2>/dev/null || true; done
	command rm -f "$MEMBERS"/*.json(N) "$TMPROOT/hook" "$TMPROOT/hook.ran"
}

register() {
	local issue=1 pr="" task=issue:1
	[[ $2 == worker ]] || { issue="" pr=7 task=pr:7 }
	apex _register-member "$1" mgr "$2" $task "$3" "" "" autonomous claude "" "$issue" "$pr" conv-$2 >/dev/null 2>&1 || true
}

# spawn <name> [old] — what a spawn leaves: a session in a worktree of that name,
# the editor beside a registered agent. "old": one from before sessions were
# marked. Sets S, ED (the editor's pane) and WP (the member's).
spawn() {
	worktree "$1"; S=$1
	if [[ ${2:-} == old ]]; then
		tmux new-session -d -s "$S" -x 200 -y 50 -c "$TREE"
	else
		( source "$SCRIPTS/lib/session-mark.sh" 2>/dev/null && delta_new_session "$S" "$TREE" ) \
			|| tmux new-session -d -s "$S" -x 200 -y 50 -c "$TREE"
	fi
	tmux set-environment -t "$S" CODING_AGENT_ISSUE 1
	tmux set-environment -t "$S" CODING_AGENT_APEX_SESSION mgr
	ED=$(first_pane "=$S:")
	tmux send-keys -t "$ED" "$SCRIPTS/tmux-dev-layout.sh" Enter
	wait_for "[[ -f \$MEMBERS/$S:\$(other_pane '=$S:' $ED).json ]]"
	WP=$(other_pane "=$S:" "$ED")
	wait_for "pgrep -f '$BIN/nvim' >/dev/null"
}
# reviewer — a second member in the same session. Sets RP.
reviewer() {
	RP=$(tmux split-window -d -t "=$S:" -P -F '#{pane_id}' -c "$TREE")
	register "$RP" reviewer "$TREE"
}
# quit_editor — the editor's pane back at a prompt.
quit_editor() {
	tmux send-keys -t "$ED" C-c
	wait_for "[[ \$(cmd_of $ED) == zsh ]] && ! pgrep -P \$(tmux display-message -p -t $ED '#{pane_pid}') >/dev/null"
}
run_in() {
	tmux send-keys -t "$1" "$2" Enter
	wait_for "[[ \$(cmd_of $1) == ${3} ]]"
}

# ─── a finished pair goes completely ─────────────────────────────────

for age in new old; do
	for renamed in "" renamed; do
		print "\na finished pair, ${age} session ${renamed}"
		spawn "pair-$age${renamed:+-$renamed}" ${age:#new}
		reviewer
		name=$S
		if [[ -n $renamed ]]; then
			tmux rename-session -t "=$S" "now-$S"; name="now-$S"
		fi
		out=$(reap)
		[[ $out != *"stay open"* ]] && ok "the dry run keeps nothing back" \
			|| bad "the dry run keeps nothing back" "got: $out"
		out=$(reap --yes)
		eq "both are reaped" "" "$(records)"
		eq "the worktree goes" no "$(there "$TREE")"
		eq "and the session" "" "$(sessions "$name")"
		clean "$name"
	done
done

# ─── 2. a session of the user's, made in the worktree ────────────────

for way in directly symlink; do
	print "\na session of the user's made in the worktree ($way), the member's pane moved into it"
	spawn "user-$way"
	made=$TREE
	[[ $way == directly ]] || made="$TMPROOT/link/user-$way"
	tmux new-session -d -s mine -x 200 -y 50 -c "$made"
	OWN=$(first_pane "=mine:")
	tmux join-pane -d -s "$WP" -t "=mine:"
	out=$(reap --yes)
	eq "the worktree goes" no "$(there "$TREE")"
	eq "the member's pane is closed" "" "$(panes "$WP")"
	eq "the user's session and pane stay" "mine $OWN" "$(sessions mine) $(panes "$OWN")"
	contains "reap says so" "Left session mine open: nothing says tmux-delta made it" "$out"
	clean mine "$S"
done

# ─── 3. a session whose directory was changed to the worktree ────────

print "\na session of the user's, moved to the worktree with attach-session -c"
spawn moved
tmux new-session -d -s mine -x 200 -y 50 -c "$TMPROOT"
OWN=$(first_pane "=mine:")
# It takes a client.
tmux new-session -d -s client -x 200 -y 50
tmux send-keys -t "=client:" "TMUX= tmux attach-session -t mine -c $TREE" Enter
wait_for "[[ \$(tmux display-message -p -t $OWN '#{session_path}') == \$TREE ]]"
tmux kill-session -t "=client"
tmux join-pane -d -s "$WP" -t "=mine:"
out=$(reap --yes)
eq "the worktree goes" no "$(there "$TREE")"
eq "the user's session and pane stay" "mine $OWN" "$(sessions mine) $(panes "$OWN")"
clean mine moved

# ─── 4. another session takes the name while reap runs ───────────────

print "\na session that takes over the member's session name during reap"
spawn taken
print -r -- "tmux rename-session -t =taken was-taken
tmux new-session -d -s taken -x 200 -y 50 -c '$TMPROOT'" > "$TMPROOT/hook"
out=$(reap --yes)
[[ -f $TMPROOT/hook.ran ]] && ok "renamed during reap" || bad "renamed during reap" "got: $out"
eq "the new one stays" taken "$(sessions taken)"
eq "the member's own goes" "" "$(sessions was-taken)"
clean taken was-taken

# ─── the comment: a program of the user's in a member's session ──────

for age in new old; do
	print "\na program of the user's in the editor pane of a finished member ($age session)"
	spawn "prog-$age" ${age:#new}
	quit_editor
	run_in "$ED" "$BIN/codex -e 'sleep 600'" codex
	out=$(reap)
	contains "the dry run names it" "Session prog-$age would stay open: pane $ED runs codex" "$out"
	out=$(reap --yes)
	contains "reap names it" "Left session prog-$age open: pane $ED runs codex" "$out"
	eq "the session and the program stay" "prog-$age codex" "$(sessions "$S") $(cmd_of "$ED")"
	eq "the member's pane and worktree go" " no" "$(panes "$WP") $(there "$TREE")"
	clean "$S"
done

print "\na script, which goes by the name of its shell"
spawn script
quit_editor
print -r -- 'sleep 600; :' > "$TMPROOT/long.sh"
tmux send-keys -t "$ED" "zsh -f $TMPROOT/long.sh" Enter
wait_for "pgrep -f '$TMPROOT/long.sh' >/dev/null"
out=$(reap --yes)
contains "is not taken for a prompt" "pane $ED runs something in zsh" "$out"
eq "and stays" script "$(sessions script)"
clean script

print "\nthe editor's pane back at its prompt"
spawn prompt
quit_editor
reap --yes >/dev/null
eq "the session goes" "" "$(sessions prompt)"
clean prompt

print "\nan old session that was spawned for another task"
spawn other old
tmux set-environment -t "$S" CODING_AGENT_ISSUE 99
out=$(reap --yes)
eq "stays, as whose it is cannot be told" other "$(sessions other)"
contains "reap says so" "Left session other open" "$out"
clean other

# ─── what a user deletes by hand ─────────────────────────────────────

print "\nthe picker, for a user"
spawn byhand
( cd "$TMPROOT/repo" && TMUX_DELTA_ASSUME_YES=1 "$SCRIPTS/tmux-picker.sh" --delete-wt "wt:$TREE" >/dev/null 2>&1 )
eq "deletes the worktree and its session, as before" "no " "$(there "$TREE") $(sessions byhand)"
clean byhand

# ─── 1. the manager's own session ────────────────────────────────────
# Last: a reap that closes this one takes the test's own member list with it.

print "\nthe manager runs in the worktree of a finished member, which has a pane there"
TREE="$TMPROOT/tree-mgr"
# As if the picker had made it: only the role protects it.
tmux set-option -t mgr @delta_session_dir "$TREE"
# So that the server outlives a manager that is wrongly closed.
tmux new-session -d -s keeper -x 200 -y 50
MGR=$TMUX_PANE
WP=$(tmux split-window -d -t "=mgr:" -P -F '#{pane_id}' -c "$TREE")
register "$WP" worker "$TREE"
out=$(reap --yes)
eq "the manager's session stays" mgr "$(sessions mgr)"
eq "with the manager's pane, and without the member's" "$MGR" "$(panes "$MGR" "$WP")"
eq "the worktree goes" no "$(there "$TREE")"
contains "reap says so" "Left session mgr open: it is the manager's" "$out"

print ""
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
