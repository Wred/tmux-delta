# shellcheck shell=bash
# Sourced by bash and zsh scripts.
#
# tmux expands some arguments as a format: new-session -s and -c, new-window and
# split-window -c, rename-session, run-shell's command and others. A `#(…)`
# there runs as a command, and `#S` or `#{…}` is replaced, so a name or path
# that comes from a branch or a folder goes through delta_tmux_literal first.

# delta_tmux_literal <text> — <text> written so that tmux's expansion gives it
# back as it is. Every run of # is doubled, except before [: tmux passes such a
# run through unchanged, as a style.
delta_tmux_literal() {
	local s=$1 out='' run head
	while [[ $s == *'#'* ]]; do
		head=${s%%'#'*}
		out+=$head
		s=${s#"$head"}
		run=''
		while [[ $s == '#'* ]]; do
			run+='#'
			s=${s#?}
		done
		if [[ $s == '['* ]]; then out+=$run; else out+=$run$run; fi
	done
	printf '%s' "$out$s"
}
