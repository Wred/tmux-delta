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

# A log over this many bytes is moved to <log>.old by whoever writes to it next,
# so the two hold about twice this. Moved, not cut: no line of a writer at the
# same moment is lost, and one that still has it open writes to <log>.old.
DELTA_LOG_MAX=1000000

# delta_log_trim <word> — sh that does that. <word> is the log, quoted for sh.
# The lock keeps a second writer from moving the new log over the old one;
# whoever does not get it goes on without waiting. A lock a minute old was left
# by a writer that was killed. noclobber and not mkdir: that of uutils coreutils
# can succeed for two at once (issue #143).
delta_log_trim() {
	local size="\$(2>/dev/null wc -c <$1)"
	printf '%s' "if [ \"$size\" -gt $DELTA_LOG_MAX ] 2>/dev/null; then if (set -C; : >$1.lock) 2>/dev/null; then if [ \"$size\" -gt $DELTA_LOG_MAX ] 2>/dev/null; then mv -f $1 $1.old 2>/dev/null; fi; rm -f $1.lock; elif [ -n \"\$(find $1.lock -prune -mmin +1 2>/dev/null)\" ]; then rm -f $1.lock; fi; fi;"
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
	printf '%s' "mkdir -p $dir 2>/dev/null; $(delta_log_trim "$log") if true 2>/dev/null >>$log; then exec >>$log 2>&1; else exec >/dev/null 2>&1; fi; $3 || { rc=\$?; echo \"\$(date +%FT%T) $2 failed with status \$rc\" 2>/dev/null >>$log; }; true"
}
