#!/usr/bin/env zsh
# Which tmux sessions `reap` closes (issue #122). It may close one tmux-delta
# made for the worktree it removes. Never the manager's, never one of the
# user's, and not one where a pane runs something that is not the member's.
#
# Against a real tmux server on a private socket, with real worktrees, and with
# the panes of a finished member laid out by tmux-dev-layout.sh itself. The agent
# and the editor are one copy of perl, linked under their names.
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
case \"\$*\" in *set-option*@delta_session_dir*) [ ! -f '$TMPROOT/nomark' ] || exit 1 ;; esac
exec '$REAL_TMUX' -S '$SOCK' -f /dev/null \"\$@\"" > "$BIN/tmux"
# $TMPROOT/hook runs once, when the worktree is being removed.
print -r -- "#!/bin/sh
case \"\$*\" in *'worktree remove'*)
  [ ! -f '$TMPROOT/hook' ] || { mv '$TMPROOT/hook' '$TMPROOT/hook.ran'; . '$TMPROOT/hook.ran'; } ;;
esac
exec '$REAL_GIT' \"\$@\"" > "$BIN/git"
cp "$(whence -p perl)" "$BIN/claude"
for name in nvim codex emacs; do ln "$BIN/claude" "$BIN/$name"; done
# dev-layout asks which agent the pane will run, then launches it.
print -r -- "#!/bin/sh
case \"\$*\" in *__delta_agent__*) echo __delta_agent__=claude; exit 0 ;; esac
exec '$BIN/claude' -e 'sleep 600'" > "$BIN/direnv"
print -r -- "#!/bin/sh
exit 1" > "$BIN/gh"
print -r -- "#!/bin/sh
case \"\$*\" in *tpgid=*) [ ! -f '$TMPROOT/nops' ] || exit 1 ;; esac
exec '$(whence -p ps)' \"\$@\"" > "$BIN/ps"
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
	( cd "${REAP_FROM:-$TMPROOT/repo}" && lib '_reap_live_pr_state() { jq -c ".pr_state = \"MERGED\"" <<< "$1" }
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
# marked. Sets S, ED (the editor's pane) and WP (the member's). VIA, if set, is
# another path to the worktree, for the session to be made with, and EDITOR_AS
# another editor, as arguments of $BIN/emacs.
spawn() {
	worktree "$1"; S=$1
	if [[ ${2:-} == old ]]; then
		tmux new-session -d -s "$S" -x 200 -y 50 -c "${VIA:-$TREE}"
	else
		( source "$SCRIPTS/lib/session-mark.sh" 2>/dev/null && delta_new_session "$S" "${VIA:-$TREE}" ) \
			|| tmux new-session -d -s "$S" -x 200 -y 50 -c "${VIA:-$TREE}"
	fi
	tmux set-environment -t "$S" CODING_AGENT_ISSUE 1
	tmux set-environment -t "$S" CODING_AGENT_APEX_SESSION mgr
	ED=$(first_pane "=$S:")
	local editor="$BIN/nvim" set=""
	[[ -z ${EDITOR_AS:-} ]] || { editor="$BIN/emacs"; set="DEV_EDITOR=${(qq):-$editor $EDITOR_AS} " }
	tmux send-keys -t "$ED" "$set$SCRIPTS/tmux-dev-layout.sh" Enter
	wait_for "[[ -f \$MEMBERS/$S:\$(other_pane '=$S:' $ED).json ]]"
	WP=$(other_pane "=$S:" "$ED")
	# The picker records the path git has, not the one it came by.
	local record="$MEMBERS/$S:$WP.json"
	jq -c --arg wt "$TREE" '.worktree = $wt' "$record" > "$TMPROOT/record" && command mv "$TMPROOT/record" "$record"
	wait_for "pgrep -f '^$editor' >/dev/null"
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

# As Emacs does in a terminal: a process group of its own, in the foreground.
print -r -- 'use POSIX; $SIG{TTOU} = "IGNORE"; setpgid(0, 0); tcsetpgrp(0, getpgrp()); sleep 600' \
	> "$TMPROOT/takes-tty.pl"
print "\nan editor that takes the terminal for itself"
EDITOR_AS="$TMPROOT/takes-tty.pl" spawn own-group
wait_for "[[ \$(cmd_of $ED) == emacs ]]"
reap --yes >/dev/null
eq "is known too, and the session goes" "" "$(sessions own-group)"
clean own-group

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

# ─── idle only when everything says so ───────────────────────────────

# suspend_editor — ctrl-z: the editor stops, and the shell has the terminal.
suspend_editor() {
	tmux send-keys -t "$ED" C-z
	wait_for "[[ \$(cmd_of $ED) == zsh ]]"
}
# stays <what> <session> <why> — the dry run and reap name it, and it stays.
stays() {
	local out
	out=$(reap)
	contains "the dry run names $1" "Session $2 would stay open: $3" "$out"
	out=$(reap --yes)
	contains "reap names it" "Left session $2 open: $3" "$out"
	contains "and says how to close it" "tmux kill-session -t '=$2'" "$out"
	eq "and it stays" "$2" "$(sessions "$2")"
}

print "\na program started beside the suspended editor"
spawn beside
suspend_editor
run_in "$ED" "$BIN/codex -e 'sleep 600'" codex
stays "it" beside "pane $ED has a suspended program, and runs codex"
clean beside

print "\nthe suspended editor at a prompt"
spawn stopped
suspend_editor
stays "it" stopped "pane $ED has a suspended program"
clean stopped

print "\na suspended program at a prompt"
spawn paused
quit_editor
run_in "$ED" "$BIN/codex -e 'sleep 600'" codex
suspend_editor
stays "it" paused "pane $ED has a suspended program"
clean paused

print -r -- 'sleep 600; :' > "$TMPROOT/own.sh"
print "\na script that is the pane's own command"
spawn command
OWN=$(tmux split-window -d -t "=$S:" -P -F '#{pane_id}' "bash $TMPROOT/own.sh")
wait_for "pgrep -f '$TMPROOT/own.sh' >/dev/null"
stays "it" command "pane $OWN runs something in bash"
clean command

print "\nwhat runs in a pane cannot be listed"
spawn blind
quit_editor
touch "$TMPROOT/nops"
stays "it" blind "pane $ED could not be checked for what runs in it"
command rm -f "$TMPROOT/nops"
clean blind

print "\nCOLUMNS is exported and narrow"
spawn narrow
COLUMNS=20 reap --yes >/dev/null
eq "the editor is still known, and the session goes" "" "$(sessions narrow)"
clean narrow

print "\na member's pane that is not being reaped"
spawn shared
OWN=$(tmux split-window -d -t "=$S:" -P -F '#{pane_id}' -c "$TREE")
tmux set-option -p -t "$OWN" @apex_role worker
contains "is named, idle or not" "pane $OWN is a member's" "$(reap)"
clean shared

# ─── a symlink to the worktree ───────────────────────────────────────

for age in new old; do
	print "\na session made by way of a symlink ($age session)"
	VIA="$TMPROOT/link/via-$age" spawn "via-$age" ${age:#new}
	reap --yes >/dev/null
	eq "goes with its worktree" "no " "$(there "$TREE") $(sessions "$S")"
	clean "$S"
done

print "\na session that cannot be marked"
touch "$TMPROOT/nomark"
rc=0
( source "$SCRIPTS/lib/session-mark.sh" && delta_new_session unmarked "$TMPROOT" ) 2>/dev/null || rc=$?
eq "is made all the same" "0 unmarked" "$rc $(sessions unmarked)"
command rm -f "$TMPROOT/nomark"
clean unmarked

# ─── folders with a newline or a tab in their name (issue #193) ──────
# mine <session> — so that it passes for one from a spawn.
mine() {
	tmux set-environment -t "$1" CODING_AGENT_APEX_SESSION mgr
	tmux set-environment -t "$1" CODING_AGENT_ISSUE 1
}
marked() { source "$SCRIPTS/lib/session-mark.sh"; delta_new_session "$1" "$2" }

rc=0
print "\nsessions of a folder that has a newline after the reaped one's name"
spawn nl
other="$TREE"$'\n'
git -C "$TMPROOT/repo" worktree add -q -b nl-other "$other"
rc=0
( marked nl-new "$other" ) || rc=$?
eq "none is made by tmux-delta, which would make it in the shorter folder" "1 " "$rc $(sessions nl-new)"
# As made and marked before: the name cut at the newline.
tmux new-session -d -s nl-old -x 200 -y 50 -c "$other"; mine nl-old
tmux set-option -t nl-old @delta_session_dir "$TREE"
reap --yes >/dev/null
eq "the worktree goes, with its session" "no " "$(there "$TREE") $(sessions nl)"
eq "the session of the other folder stays" nl-old "$(sessions nl-old)"
clean nl nl-new nl-old

print "\na member whose worktree has a newline in its name"
worktree kept
other="$TREE"$'\n'
git -C "$TMPROOT/repo" worktree add -q -b kept-other "$other"
tmux new-session -d -s odd -x 200 -y 50 -c "$TMPROOT"
pane=$(first_pane '=odd:')
register "$pane" worker "$other"
out=$(reap --yes --force)
contains "is kept, saying why" "its worktree has a newline in its name" "$out"
eq "both folders stay" "yes yes" "$(there "$TREE") $(there "$other")"
eq "and the record" "odd:$pane" "$(records)"
clean odd

# ─── 1. the manager's own session and worktree ───────────────────────
# Last: a reap that closes this one takes the test's own member list with it.

TREE="$TMPROOT/tree-mgr"
# As if the picker had made it: only the role protects it.
tmux set-option -t mgr @delta_session_dir "$TREE"
# So that the server outlives a manager that is wrongly closed.
tmux new-session -d -s keeper -x 200 -y 50
MGR=$TMUX_PANE
# at <dir> — move the manager's pane there.
at() {
	tmux send-keys -t "$MGR" "cd $1" Enter
	wait_for "[[ \$(tmux display-message -p -t $MGR '#{pane_current_path}') == $1 ]]"
}

print "\nthe manager runs in the worktree of a finished member, with another one finished"
WP=$(tmux split-window -d -t "=mgr:" -P -F '#{pane_id}' -c "$TREE")
register "$WP" worker "$TREE"
MWP=$WP
spawn zz-other
TREE="$TMPROOT/tree-mgr"
kept="mgr:$MWP  — KEPT: the manager is in its worktree"
contains "the dry run says why it is kept" "$kept" "$(reap)"
out=$(REAP_FROM=$TREE reap --yes --force)
contains "reap run there says so too" "$kept" "$out"
eq "its worktree, record and pane stay" "yes mgr:$MWP $MWP" "$(there "$TREE") $(records) $(panes "$MWP")"
eq "and the other member is finished all the same" "no " "$(there "$TMPROOT/zz-other") $(sessions zz-other)"

print "\nonly the manager's pane is there"
contains "is enough" "$kept" "$(reap --yes)"
eq "the worktree stays" yes "$(there "$TREE")"

print "\nonly reap is run there"
at "$TMPROOT"
contains "is enough too" "$kept" "$(REAP_FROM=$TREE reap --yes)"
eq "the worktree stays" yes "$(there "$TREE")"

print "\nthe manager has left the worktree its session was made in"
out=$(reap --yes)
eq "the worktree goes" no "$(there "$TREE")"
eq "the manager's session and pane stay" "mgr $MGR" "$(sessions mgr) $(panes "$MGR" "$MWP")"
contains "reap says so" "Left session mgr open: it is the manager's" "$out"
[[ $out != *"kill-session"* ]] && ok "without saying to close it" || bad "without saying to close it" "got: $out"

print ""
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
