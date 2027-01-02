# Names and titles from outside (a branch, a folder, a PR's title) as an argument
# of a tmux command. Each prints <text> so that what comes out is <text> again. For
# bash and zsh.

# delta_tmux_arg <text> — for any argument. tmux ends the command at one that ends
# in `;`, unless there is a backslash before that.
delta_tmux_arg() {
	case $1 in
		*\;) printf '%s\n' "${1%;}\\;" ;;
		*)   printf '%s\n' "$1" ;;
	esac
}

# delta_tmux_text <text> — for an option that is drawn in the status line, where
# `#[...]` is a style and `##` is a `#`.
delta_tmux_text() {
	delta_tmux_arg "${1//[#]/##}"
}
