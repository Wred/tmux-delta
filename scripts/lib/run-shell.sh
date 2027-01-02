# shellcheck shell=bash
# Sourced by bash and zsh scripts, after tmux-literal.sh.
#
# `tmux run-shell` opens view mode in a pane to show whatever its command writes
# to stdout, and "'…' returned 1" when it fails, -b and -d included. A pane in
# view mode takes the keys meant for the program in it. So every command handed
# to run-shell goes through delta_quiet (issue #174).

# delta_sh_quote <text> — <text> as one word in single quotes, which sh and
# tmux's own parser both read, in every locale. printf %q can give $'…', which
# dash does not know.
delta_sh_quote() {
	local s=$1 out=''
	while [[ $s == *"'"* ]]; do
		out+=${s%%"'"*}"'\\''"
		s=${s#*"'"}
	done
	printf '%s' "'$out$s'"
}

# delta_quiet <log> <label> <command> — <command> as an sh line that prints
# nothing and exits 0. What it writes, and a line when it fails, go to <log>; if
# that cannot be written, the command still runs and its output is dropped.
# <command> is sh, and run-shell still expands #{…} in it. To put the result in
# a hook's command, pass it through delta_sh_quote.
delta_quiet() {
	local log dir
	# run-shell expands formats, and a path is not one.
	log=$(delta_tmux_literal "$(delta_sh_quote "$1")")
	dir=$(delta_tmux_literal "$(delta_sh_quote "${1%/*}")")
	printf '%s' "mkdir -p $dir 2>/dev/null; if true 2>/dev/null >>$log; then exec >>$log 2>&1; else exec >/dev/null 2>&1; fi; $3 || { rc=\$?; echo \"\$(date +%FT%T) $2 failed with status \$rc\"; }; true"
}
