#!/bin/sh
# tmux-safe-to-kill.sh <pane> — exit 0 only when killing the pane's session is
# known to lose no uncommitted work: its folder is a clean worktree, or no
# repository at all. session_kill asks first on anything else, also when the
# check itself does not work. What the question then begins with is left in the
# pane's @tmux_delta_kill_why.

. "${0%/*}/lib/git-changes.sh" || exit 1

# The x keeps a newline at the end of a folder name, which $(…) would cut. In
# another locale tmux gives a tab or a newline back as `_`.
dir=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$1" '#{pane_current_path}' && echo x) || exit 1
dir=${dir%?x}
[ -n "$dir" ] || exit 1
rc=0
delta_git_changes "$dir" || rc=$?
case $rc in
	0|2) exit 0 ;;
	1) why='Uncommitted changes' ;;
	*) why="Could not check for uncommitted changes (${DELTA_GIT_WHY%;})" ;;
esac
tmux set-option -p -t "$1" @tmux_delta_kill_why "$why"
exit 1
