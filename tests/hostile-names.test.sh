#!/usr/bin/env zsh
# A branch, folder or session name, a label or a PR title can come from somebody
# else. Neither tmux-delta.tmux nor the way from a branch to its session may run
# what is written in one. All of it
# against a real tmux server with a real client, as only tmux decides what is
# expanded and parsed. Running a name here only creates an empty file.
#
# Run: tests/hostile-names.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

REPO="${0:A:h:h}"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi }

REAL_TMUX=$(command -v tmux) || { bad "tmux is installed" "not on PATH"; exit 1 }

TMPROOT=$(mktemp -d "$TMPDIR/hn.XXXXXX") || exit 1
[[ $TMPROOT == "$TMPDIR"/hn.* ]] || exit 1
mkdir -p "$TMPROOT/bin" "$TMPROOT/wt" || exit 1
cd "$TMPROOT" || exit 1
SOCK="$TMPROOT/s" OUTER="$TMPROOT/o"

print -r -- "#!/bin/sh
exec '$REAL_TMUX' -S '$SOCK' \"\$@\"" > "$TMPROOT/bin/tmux"
chmod +x "$TMPROOT/bin/tmux"
# A program a folder name can name.
print -r -- "#!/bin/sh
: > '$TMPROOT/from-path'" > "$TMPROOT/bin/probe-path"
chmod +x "$TMPROOT/bin/probe-path"
export PATH="$TMPROOT/bin:$PATH" XDG_CACHE_HOME="$TMPROOT/cache"

cleanup() { "$REAL_TMUX" -S "$OUTER" kill-server 2>/dev/null; tmux kill-server 2>/dev/null; rm -rf "${TMPROOT:?}" }
trap cleanup EXIT

# The plugin as it is, with scripts that do nothing.
PLUGIN="$TMPROOT/plugin"
mkdir -p "$PLUGIN/scripts/lib"
cp "$REPO/tmux-delta.tmux" "$PLUGIN/"
cp "$REPO"/scripts/lib/*.sh "$PLUGIN/scripts/lib/"
for s in ${(u)${(f)"$(grep -o '[A-Za-z0-9_-]*\.sh' "$REPO/tmux-delta.tmux")"}}; do
	print '#!/bin/sh' > "$PLUGIN/scripts/$s"
	chmod +x "$PLUGIN/scripts/$s"
done
# The one script a binding's outcome depends on is the real one.
[[ ! -f $REPO/scripts/tmux-safe-to-kill.sh ]] || cp "$REPO/scripts/tmux-safe-to-kill.sh" "$PLUGIN/scripts/"

# Files a name made, wherever the job ran.
made() { find "$TMPROOT" "$HOME" -name "$1" | head -n 1 }

# wait_until <command…>
wait_until() { local i; for i in {1..50}; do "$@" && return 0; sleep 0.1; done; return 1 }

tmux -f /dev/null new-session -d -s main -x 200 -y 40 'sleep 300'
tmux set-option -g detach-on-destroy off
tmux set-option -g status-interval 1
tmux set-option -g @tmux_delta_keys on
tmux set-option -g @catppuccin_flavor ''
"$PLUGIN/tmux-delta.tmux" >/dev/null 2>&1
"$REAL_TMUX" -S "$OUTER" -f /dev/null new-session -d -x 200 -y 40 "env -u TMUX '$REAL_TMUX' -S '$SOCK' attach -t main"
has_client() { [[ -n $(tmux list-clients) ]] }
wait_until has_client || { bad "a client attaches" "none did"; exit 1 }
client=$(tmux list-clients -F '#{client_name}')
go()    { tmux switch-client -c "$client" -t "$1" }
press() { tmux send-keys -K -c "$client" "$1" }
alive() { tmux has-session -t "$1" 2>/dev/null }
screen() { "$REAL_TMUX" -S "$OUTER" capture-pane -p | grep . }
gone()  { ! alive "$1" }

# ── from a branch name to everything that shows it ───────────────────
# tmux itself runs #(…) in what new-session -s and the -c of a split are given,
# and replaces #S, #{…} and ##.

# What the agent, the editor and gh are here.
print -r -- '#!/bin/sh
shift 2
exec "$@"' > "$TMPROOT/bin/direnv"
print -r -- '#!/bin/sh
exec sleep 300' > "$TMPROOT/bin/claude"
print -r -- '#!/bin/sh
exit 1' > "$TMPROOT/bin/gh"
chmod +x "$TMPROOT/bin"/{direnv,claude,gh}
rehash

# The picker's own way from a folder to a session.
open_session() {
	TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0" zsh -c '
		REPO=$1 SCRIPTS=$2
		source "$REPO/scripts/lib/session-mark.sh"
		[[ ! -f $REPO/scripts/lib/run-shell.sh ]] || source "$REPO/scripts/lib/run-shell.sh"
		for f in _record_dir_history _set_session_label _run_status_refresh _open_session; do
			eval "$(sed -n "/^$f() {/,/^}/p" "$REPO/scripts/tmux-picker.sh")"
		done
		_HIST_FILE=$3
		_open_session "$4"
	' zsh "$REPO" "$PLUGIN/scripts" "$TMPROOT/history" "$1" >/dev/null 2>&1
}
# opened <dir> — the session the picker made for it, under the folder's name.
opened() {
	local want=${${1:t}//./_}
	open_session "$1"
	eq "the session has the folder's name" "$want" "$(tmux list-sessions -F '#{session_name}' | grep -xF -- "$want")"
	eq "and is in that folder" "${1:A}" "$(tmux list-sessions -F '#{session_name}	#{session_path}' | awk -F '\t' -v n="$want" '$1 == n { print $2 }')"
}

print "a branch name, through the picker"
git init -q -b main "$TMPROOT/wt/repo"
git -C "$TMPROOT/wt/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x
# git takes it, and a branch name cannot hold a space: hence the bare redirects.
# Lower case: gwta makes a new branch so.
branch='x#(>from-branch)$(>from-branch)#h#{pid}%h'
(cd "$TMPROOT/wt/repo" && source "$REPO/scripts/gwt.zsh" && gwta "$branch" >/dev/null 2>&1)
dir="$TMPROOT/wt/repo-$branch"
[[ -d $dir ]] && ok "gwta makes a folder of it" || bad "gwta makes a folder of it" "$(ls "$TMPROOT/wt")"
opened "$dir"
name=${${dir:t}//./_}
sleep 1
eq "creating and switching run nothing" "" "$(made 'from-*')"

print "the dev layout and apex"
tmux new-session -d -s m 'sleep 300'
tmux set-option -t m @apex_role manager
pane=$(tmux list-panes -a -F '#{session_name}	#{pane_id}' | awk -F '\t' -v n="$name" '$1 == n { print $2; exit }')
tmux set-environment -t "$name" CODING_AGENT_APEX_SESSION m
tmux set-environment -t "$name" CODING_AGENT_ISSUE 1
# The pane the picker typed the layout into may still be starting its shell.
tmux respawn-pane -k -t "$pane" 'sleep 300'
(cd "$dir" && TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0" TMUX_PANE=$pane DEV_EDITOR=true \
	"$REPO/scripts/tmux-dev-layout.sh" >/dev/null 2>&1)
agent=$(tmux show-option -t "$name" -qv @agent_pane)
eq "the agent pane is in that folder" "${dir:A}" "$(tmux display-message -p -t "$agent" '#{pane_current_path}')"
eq "apex has it as a member, by that name" "$name:$agent" "$(tmux show-option -p -t "$agent" -qv @apex_member)"
# A finished turn arms a timer, whose run-shell command names the session.
TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0" TMUX_PANE=$agent APEX_QUIET_SECS=1 \
	"$REPO/scripts/tmux-apex.sh" event clear >/dev/null 2>&1
settled() { grep -rqs '"settled_seq"' "$XDG_CACHE_HOME/tmux-delta/apex/m/members" }
wait_until settled && ok "the timer reaches that member" \
	|| bad "the timer reaches that member" "$(cat "$XDG_CACHE_HOME/tmux-delta/apex/m/run-shell.log" 2>&1)"

print "the pills and the picker's list"
export TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0"
for s in agent-icons-refresh.sh tmux-git-status-refresh.sh tmux-pr-status-refresh.sh; do
	"$REPO/scripts/$s" >/dev/null 2>&1
done
[[ $("$REPO/scripts/tmux-picker.sh" --list-sessions 2>/dev/null) == *"session:$name:"* ]] \
	&& ok "the picker lists it" || bad "the picker lists it" "not listed"
unset TMUX
sid=$(tmux list-sessions -F '#{session_name}	#{session_id}' | awk -F '\t' -v n="$name" '$1 == n { print $2 }')
go main
go "$sid"
sleep 2
eq "none of it ran" "" "$(made 'from-*')"

print "a folder name with what a branch cannot hold"
folder="$TMPROOT/wt/f#(>from-folder)#[x]##[y]##%d#,#}"
mkdir -p "$folder"
opened "$folder"
mkdir -p "$TMPROOT/wt/issue#12"
opened "$TMPROOT/wt/issue#12"
go main
sleep 1
eq "nothing ran" "" "$(made 'from-*')"

# ── the helper, against tmux ─────────────────────────────────────────
print "delta_tmux_literal"
if [[ -f $REPO/scripts/lib/tmux-literal.sh ]]; then
	source "$REPO/scripts/lib/tmux-literal.sh"
	# set -F and new-session -s expand the same way.
	for text in 'a#b' '#' '##' '###' 'x#' '#S#h' '##S' '#{pid}' '#(>from-literal)' '##(>from-literal)' \
		'#[x]' '##[x]' '#[fg=red]#S#(>from-literal)' '###[' '%H%%' '#,#}' 'plain name' '\#(' 'a{b}'; do
		tmux set-option -gF @literal "$(delta_tmux_literal "$text")"
		eq "${(qqq)text} arrives as it is" "$text" "$(tmux show-option -gqv @literal)"
	done
	sleep 0.5
	eq "and runs nothing" "" "$(made from-literal)"
else
	bad "delta_tmux_literal exists" "no scripts/lib/tmux-literal.sh"
fi

# tmux keeps a run of # before [ as it is, so the helper must not double that
# one. At each kind of argument, as they are expanded in different places.
print "runs of # before [, at -s, -c and run-shell"
if [[ -f $REPO/scripts/lib/tmux-literal.sh ]]; then
	n=0
	for text in 'a#[x]' 'a##[x]' 'a###[x]' 'a#[' 'a##[#(>from-run)]'; do
		(( n++ ))
		sid=$(tmux new-session -d -P -F '#{session_id}' -s "$(delta_tmux_literal "$text$n")" 'sleep 300')
		eq "-s ${(qqq)text}" "$text$n" "$(tmux list-sessions -F '#{session_id}	#{session_name}' | awk -F '\t' -v i="$sid" '$1 == i { print $2 }')"
		mkdir -p "$TMPROOT/c/$text"
		sid=$(tmux new-session -d -P -F '#{session_id}' -s "c$n" -c "$(delta_tmux_literal "$TMPROOT/c/$text")" 'sleep 300')
		eq "-c ${(qqq)text}" "${TMPROOT:A}/c/$text" "$(tmux list-sessions -F '#{session_id}	#{session_path}' | awk -F '\t' -v i="$sid" '$1 == i { print $2 }')"
		: > "$TMPROOT/ran"
		tmux run-shell "$(delta_tmux_literal "printf %s ${(qq)text} > ${(qq)TMPROOT}/ran")"
		eq "run-shell ${(qqq)text}" "$text" "$(<$TMPROOT/ran)"
	done
	sleep 0.5
	eq "and none of it ran" "" "$(made from-run)"
fi

# tmux puts a session's name in for #S after the shell quoting of a command.
print "apex, with #S in the names of a manager and a member"
sid=$(tmux new-session -d -P -F '#{session_id}' -s 'boss##S##(>from-apex)' 'sleep 300')
boss='boss#S#(>from-apex)'
tmux set-option -t "$sid" @apex_role manager
pane=$(tmux new-session -d -P -F '#{pane_id}' -s 'hand##S##(>from-apex)' 'sleep 300')
export TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0"
APEX="$REPO/scripts/tmux-apex.sh"
"$APEX" _register-member "$pane" "$boss" worker "" "$TMPROOT" >/dev/null 2>&1
TMUX_PANE=$pane APEX_QUIET_SECS=1 "$APEX" event clear >/dev/null 2>&1
idle() { grep -rqs '"settled_seq"' "$XDG_CACHE_HOME/tmux-delta/apex/$boss/members" }
wait_until idle && ok "the member's idle event is recorded" \
	|| bad "the member's idle event is recorded" "$(cat "$XDG_CACHE_HOME/tmux-delta/apex/$boss/run-shell.log" 2>&1)"
"$APEX" watch "$boss" >/dev/null 2>&1
out=$("$APEX" watch --status "$boss" 2>&1)
[[ $out == *"watch: running"* ]] && ok "the watcher starts for that manager" || bad "the watcher starts for that manager" "$out"
"$APEX" watch --stop "$boss" >/dev/null 2>&1
unset TMUX
sleep 1
eq "and no name ran" "" "$(made from-apex)"

# A new call that hands tmux a folder or a name has to go through it.
eq "every -c and -s with a variable is escaped" "" "$(cd "$REPO" && grep -nE '(new-session|new-window|split-window|rename-session)[^|]* -[cs] "\$|^[[:space:]]*-c "\$' scripts/*.sh scripts/lib/*.sh | grep -v delta_tmux_literal)"

# ── the status line ──────────────────────────────────────────────────
print "names, labels and titles in the status line"
# ## in -s gives a literal #.
tmux new-session -d -s '##(>value-session)' 'sleep 300'
tmux set-option -t main @session_label '#(>value-label)'
for o in branch repo pr_number pr_title pr_author; do
	tmux set-option -g @git_${o}_cache "#(>value-$o)"
done
# The kube pill as catppuccin builds it, with the text tmux-delta gives it, and
# its value from the script that reads it.
tmux set-option -g @catppuccin_flavor mocha
eval "$(sed -n '/^tmux set-option -gF @catppuccin_kube_text/,+1p' "$REPO/tmux-delta.tmux")"
tmux set-option -g @catppuccin_flavor ''
tmux set-option -g @catppuccin_status_kube '#{E:@catppuccin_kube_text}'
context='#[fg=red]#(>value-context)#{pid}'
print -r -- "#!/bin/sh
case \"\$*\" in *current-context) printf '%s\\n' '$context' ;; esac" > "$TMPROOT/bin/kubectl"
chmod +x "$TMPROOT/bin/kubectl"
rehash
TMUX="$SOCK,$(tmux display-message -p '#{pid}'),0" "$REPO/scripts/tmux-kube-status-refresh.sh" >/dev/null 2>&1
# The control: a job written into the format itself does run. By its full path:
# a job runs in the folder of the session shown, where a file of its own would
# be an uncommitted change to the session_kill checks below.
tmux set-option -ag status-right "#(>${(q)TMPROOT}/control)"
tmux refresh-client -t "$client" -S
sleep 2.5
[[ -n $(made control) ]] && ok "the control job ran" || bad "the control job ran" "the status line was not drawn"
eq "no value ran" "" "$(made 'value-*')"
screen=$("$REAL_TMUX" -S "$OUTER" capture-pane -p)
[[ $screen == *"$context:default"* ]] && ok "the kube context is drawn, and as it is" \
	|| bad "the kube context is drawn, and as it is" "$(print -r -- "$screen" | head -n 3)"

# ── key bindings ─────────────────────────────────────────────────────
print "session_kill (M-d) in a folder whose name holds a newline"
odd=$TMPROOT/wt/$'line\nprobe-path'
mkdir -p "$odd"
git init -q "$odd"
: > "$odd/untracked"
sid=$(tmux new-session -d -P -F '#{session_id}' -s dirty -c "$odd" 'sleep 300')
go "$sid"
press M-d
sleep 1
eq "the path runs nothing" "" "$(made from-path)"
alive dirty && ok "uncommitted changes there are still asked about" \
	|| bad "uncommitted changes there are still asked about" "the session was killed"
press y
wait_until gone dirty && ok "and y kills the session" || bad "and y kills the session" "still there"

git init -q "$TMPROOT/wt/clean \$(>from-clean)"
sid=$(tmux new-session -d -P -F '#{session_id}' -s clean -c "$TMPROOT/wt/clean \$(>from-clean)" 'sleep 300')
# Until the pane's process has started, tmux can name another folder.
in_clean() { [[ $(tmux display-message -p -t "$sid:" '#{pane_current_path}') == */wt/clean\ * ]] }
wait_until in_clean
go "$sid"
# A redraw of the status line, whose jobs run in this folder, before the key.
tmux refresh-client -t "$client" -S
sleep 1.5
press M-d
wait_until gone clean && ok "a clean worktree is killed at once" \
	|| bad "a clean worktree is killed at once" "still there; the client shows:
$(screen)"
eq "and its path runs nothing" "" "$(made from-clean)"

# tmux passes these through a command string. It does not expand into one
# before parsing it; this holds it to that.
print "bindings that hand tmux a name"
quoted="q';run-shell '>from-quote';display 'q"
mkdir -p "$TMPROOT/wt/$quoted"
sid=$(tmux new-session -d -P -F '#{session_id}' -s "$quoted" -c "$TMPROOT/wt/$quoted" 'sleep 300')
go "$sid"
press M-x
sleep 1
eq "session_delete keeps the name" "$quoted" "$(tmux show-option -gqv @tmux_delta_here_session)"
eq "and the path" "${TMPROOT:A}/wt/$quoted" "$(tmux show-option -gqv @tmux_delta_here_path)"
press C-y
two_windows() { [[ $(tmux display-message -p -t "$sid:" '#{session_windows}') == 2 ]] }
wait_until two_windows && ok "window_new opens a window" || bad "window_new opens a window" "the client shows:
$(screen)"
eq "window_new opens there" "${TMPROOT:A}/wt/$quoted" "$(tmux display-message -p -t "$sid:" '#{pane_current_path}')"
eq "none of it ran" "" "$(made from-quote)"

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
