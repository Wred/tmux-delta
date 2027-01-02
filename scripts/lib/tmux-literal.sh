# shellcheck shell=bash
# Sourced by bash and zsh scripts.
#
# Names, paths, titles and messages that somebody else can choose, written so that
# tmux gives them back as they are. Three places read them, each in its own way:
#
#   delta_tmux_arg      any argument, -t included: tmux ends the command at one
#                       that ends in `;`
#   delta_tmux_literal  an argument that is expanded as well: new-session -s and
#                       -c, new-window and split-window -c, rename-session,
#                       run-shell's command and others. A `#(…)` there runs as a
#                       command, and `#S` or `#{…}` is replaced
#   delta_tmux_text     an option's value that the status line shows: `#[…]` in it
#                       is a style. To set the option, pass it through
#                       delta_tmux_arg too

# delta_tmux_arg <text> — <text> as a whole argument of a tmux command.
delta_tmux_arg() {
	case $1 in
		*\;) printf '%s' "${1%;}\\;" ;;
		*)   printf '%s' "$1" ;;
	esac
}

# delta_tmux_literal <text> — <text> as a whole argument that tmux expands. Every
# run of # is doubled, except before [: tmux passes such a run through unchanged,
# as a style. Also for a part of run-shell's command, if that part does not end in
# `;`, as a word in quotes never does.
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
	delta_tmux_arg "$out$s"
}

# delta_tmux_text <text> — <text> for an option that the status line shows. There
# every `##` is a `#`, also before [. Control characters become spaces. tmux leaves
# out most of them itself, but sends U+0080 to U+009F on, and a terminal can take
# U+009B for ESC [. In bytes, so that it does not depend on the locale.
delta_tmux_text() {
	local LC_ALL=C
	[[ -z ${ZSH_VERSION:-} ]] || setopt localoptions nomultibyte
	local s=${1//[#]/##}
	s=${s//[$'\001'-$'\037'$'\177']/ }
	printf '%s' "${s//$'\302'[$'\200'-$'\237']/ }"
}

# For text that somebody else wrote and jq reads (a title, a label, a login): `clean`
# makes one line of it with no control characters. A row of a list is one line, its
# key ends at a tab, and some of it is printed to a terminal.
# shellcheck disable=SC2034
DELTA_JQ_CLEAN='def clean: (. // "") | gsub("\\p{Cc}+"; " "); '
