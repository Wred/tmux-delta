# Sourced first by every suite, so that what the caller's session holds cannot
# reach the code under test. A suite must give the same result from a shell, a
# tmux pane, a coding agent's tool call and CI.
#
# It isolates, it does not stub behaviour: a suite still sets whatever it needs.

# Nothing here is interactive. An inherited stdin that never closes would hang
# whatever reads it.
exec </dev/null

_hermetic=$(mktemp -d "${TMPDIR:-/tmp}/dh.XXXXXX") || exit 1
mkdir -p "$_hermetic/home" "$_hermetic/bin" "$_hermetic/t"
# What a suite and the scripts it runs make goes in here, and so is removed with
# the rest. A suite's own trap cannot be relied on for that: under err_return a
# failing command, such as a kill with nothing to kill, ends it early.
export TMPDIR="$_hermetic/t"
# Removed by a watcher, not by this shell. An EXIT trap would be replaced by the
# suite's own. A zshexit hook is skipped when err_return ends the suite, and
# runs when a subshell calls `exit`, deleting the directory mid-suite.
# Disowned, so a suite's bare `wait` does not wait for it, and with no stdout,
# so nothing reading the suite's output does either.
#
# A killed run skips the suite's own trap, and a tmux server whose socket goes
# with the folder can then only be reached by its pid. So first each server with
# a socket in the folder is told to stop, by that socket.
{
	trap '' HUP INT TERM
	# Looked up now, so that it is never a stub the suite puts on PATH later.
	tmux=$(whence -p tmux)
	while kill -0 $$; do sleep 0.2; done
	[[ ${_hermetic:t} == dh.?????? ]] || exit
	for socket in $_hermetic/**/*(ND=); do
		$tmux -S $socket kill-server &
		# At most 2s, so that a hung server does not keep the folder.
		for i in {1..20}; do kill -0 $! || break; sleep 0.1; done
	done
	rm -rf "${_hermetic:?}"
} >/dev/null 2>&1 &!

# The calling tmux client, agent, apex session and user preferences.
unset -m 'TMUX*' 'PI_*' 'DELTA_*' 'CLAUDE*' 'CODEX*' 'OPENCODE*' 'APEX_*' \
	'XDG_*' 'GIT_*' 'GH_*' AI_AGENT CODING_AGENT DEV_EDITOR KUBECONFIG ZDOTDIR BASH_ENV

# Installed hooks, extensions, skills and caches all hang off HOME. So does
# ~/.zshenv, which every script a suite runs would otherwise source, and which
# may put real binaries ahead of the stubs on PATH.
export HOME="$_hermetic/home"

# A real tmux that a suite does not stub fails: no socket can be made under
# /dev/null. Not a temp dir, because tmux silently falls back to the default
# socket, the caller's server, when TMUX_TMPDIR does not exist. A suite that
# wants a server of its own passes -S.
export TMUX_TMPDIR=/dev/null

# scripts/lib/agent-session.sh names the running agent by walking the process
# tree, which no variable can override. End that walk above this suite, so the
# pi or claude running it is not found. Agents a suite starts are still below.
() {
	local -a above=()
	local pid=$PPID real=$(whence -p ps)
	while [[ $pid == <-> ]] && (( pid > 1 )); do
		above+=($pid)
		pid=${$(ps -o ppid= -p $pid)// }
	done
	# Callers ask about one process, as `ps -o <field>= -p <pid>`, or for all of
	# them, as `ps -A … -o pid= …`.
	print -r -- "#!/bin/sh
case \"\$1\" in -A) '$real' \"\$@\" | awk 'index(\" $above \", \" \" \$1 \" \") == 0'; exit ;; esac
for last; do :; done
case ' $above ' in *\" \$last \"*) exit 1 ;; esac
exec '$real' \"\$@\"" > "$_hermetic/bin/ps"
	chmod +x "$_hermetic/bin/ps"
}
export PATH="$_hermetic/bin:$PATH"
