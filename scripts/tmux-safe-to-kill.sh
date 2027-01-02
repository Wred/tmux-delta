#!/bin/sh
# tmux-safe-to-kill.sh <pane> — exit 0 only when killing the pane's session is
# known to lose no uncommitted work: its folder is a clean worktree, or no
# repository at all. session_kill asks first on anything else, also when the
# check itself does not work. Where it found changes, it sets the pane's
# @tmux_delta_kill_dirty.

. "${0%/*}/lib/git-changes.sh" || exit 1

# The x keeps a newline at the end of a folder name, which $(…) would cut. In
# another locale tmux gives a tab or a newline back as `_`.
dir=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$1" '#{pane_current_path}' && echo x) || exit 1
dir=${dir%?x}
[ -n "$dir" ] || exit 1
rc=0
# It deletes no file, so the user's own status.showUntrackedFiles counts.
delta_git_changes "$dir" as-configured || rc=$?
case $rc in
	0|2) exit 0 ;;
	1) tmux set-option -p -t "$1" @tmux_delta_kill_dirty 1 ;;
esac
exit 1
