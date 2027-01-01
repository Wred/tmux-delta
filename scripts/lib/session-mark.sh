# The mark tmux-delta leaves on the sessions it makes, so that `tmux-apex.sh
# reap` closes no other.
#
# @delta_session_dir (session) — the directory tmux-delta made the session for.

# delta_new_session <name> <dir> — a detached session, marked.
delta_new_session() {
	local id
	id=$(tmux new-session -dP -F '#{session_id}' -s "$1" -c "$2") || return
	tmux set-option -t "$id" @delta_session_dir "${2:A}"
}
