# shellcheck shell=bash
# Sourced by bash and zsh scripts, after tmux-literal.sh.
#
# `tmux run-shell` opens view mode in a pane to show whatever its command writes
# to stdout, and "'…' returned 1" when it fails, -b and -d included. A pane in
# view mode takes the keys meant for the program in it. So every command handed
# to run-shell goes through delta_quiet (issue #174).

# delta_quiet <log> <label> <command> — <command> as an sh line that prints
# nothing and exits 0. What it writes, and a line when it fails, go to <log>; if
# that cannot be written, the command still runs and its output is dropped.
# <command> is sh, and run-shell still expands #{…} in it. The result holds no
# single quote of its own, so it fits in a '…' argument of a hook.
delta_quiet() {
	local log dir
	# run-shell expands formats, and a path is not one.
	log=$(delta_tmux_literal "$(printf %q "$1")")
	dir=$(delta_tmux_literal "$(printf %q "${1%/*}")")
	printf '%s' "mkdir -p $dir 2>/dev/null; if true 2>/dev/null >>$log; then exec >>$log 2>&1; else exec >/dev/null 2>&1; fi; $3 || { rc=\$?; echo \"\$(date +%FT%T) $2 failed with status \$rc\"; }; true"
}
