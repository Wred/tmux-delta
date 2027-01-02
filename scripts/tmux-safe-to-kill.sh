#!/bin/sh
# tmux-safe-to-kill.sh <pane> — exit 0 only when killing the pane's session is
# known to lose no uncommitted work: its folder is a clean worktree, or no
# repository at all. session_kill asks first on anything else, also when the
# check itself does not work.

# The x keeps a newline at the end of a folder name, which $(…) would cut. In
# another locale tmux gives a tab or a newline back as `_`.
dir=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$1" '#{pane_current_path}' && echo x) || exit 1
dir=${dir%?x}
[ -n "$dir" ] || exit 1
if out=$(LC_ALL=C git -C "$dir" status --porcelain 2>&1); then
	[ -z "$out" ]
	exit
fi
# With the "(": a worktree whose repository is gone says "not a git repository:
# <path>", and may well hold work.
case $out in *'not a git repository ('*) exit 0 ;; esac
exit 1
