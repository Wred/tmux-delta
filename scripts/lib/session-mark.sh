# The mark tmux-delta leaves on the sessions it makes, so that `tmux-apex.sh
# reap` closes no other.
#
# @delta_session_dir (session) — the directory tmux-delta made the session for.

source "${${(%):-%x}:A:h}/tmux-literal.sh"

# delta_new_session <name> <dir> — a detached session, marked. It fails only when
# there is no session: one that could not be marked is there all the same, and to
# `reap` it is like one from before the mark.
delta_new_session() {
	local id
	id=$(tmux new-session -dP -F '#{session_id}' -s "$(delta_tmux_literal "$1")" \
		-c "$(delta_tmux_literal "$2")") || return
	# With no id, set-option would mark whichever session is current.
	[[ -z $id ]] || tmux set-option -t "$id" @delta_session_dir "${2:A}" || true
}
