#!/usr/bin/env zsh
# A branch, folder or session name, a label or a PR title can come from somebody
# else. Nothing tmux-delta.tmux sets up may run what is written in one. All of it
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
gone()  { ! alive "$1" }

# ── from a branch name to a switch ───────────────────────────────────
print "a branch name, as far as the switch to its session"
git init -q -b main "$TMPROOT/wt/repo"
git -C "$TMPROOT/wt/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x
# git takes it, and a branch name cannot hold a space: hence the bare redirect.
branch='x$(>from-branch)'
(cd "$TMPROOT/wt/repo" && source "$REPO/scripts/gwt.zsh" && gwta "$branch" >/dev/null 2>&1)
dir="$TMPROOT/wt/repo-$branch"
[[ -d $dir ]] && ok "gwta makes a folder of it" || bad "gwta makes a folder of it" "$(ls "$TMPROOT/wt")"
# The name and the session as the picker makes them.
name=$(basename "$dir" | tr . _)
sid=$(tmux new-session -d -P -F '#{session_id}' -s "$name" -c "$dir" 'sleep 300')
eq "the session has the name" "$name" "$(tmux display-message -p -t "$sid" '#{session_name}')"
eq "nothing ran yet" "" "$(made from-branch)"
go "$sid"
sleep 1
eq "switching there runs nothing" "" "$(made from-branch)"

# ── the status line ──────────────────────────────────────────────────
print "names, labels and titles in the status line"
# ## in -s gives a literal #.
tmux new-session -d -s '##(>value-session)' 'sleep 300'
tmux set-option -t "$sid" @session_label '#(>value-label)'
for o in branch repo pr_number pr_title pr_author; do
	tmux set-option -g @git_${o}_cache "#(>value-$o)"
done
tmux set-option -g @kube_context_cache '#(>value-context)'
# The control: a job written into the format itself does run.
tmux set-option -ag status-right '#(>control)'
tmux refresh-client -t "$client" -S
sleep 2.5
[[ -n $(made control) ]] && ok "the control job ran" || bad "the control job ran" "the status line was not drawn"
eq "no value ran" "" "$(made 'value-*')"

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
go "$sid"
press M-d
wait_until gone clean && ok "a clean worktree is killed at once" || bad "a clean worktree is killed at once" "still there"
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
sleep 0.5
eq "window_new opens there" "${TMPROOT:A}/wt/$quoted" "$(tmux display-message -p -t "$sid:" '#{pane_current_path}')"
eq "none of it ran" "" "$(made from-quote)"

print
print "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
