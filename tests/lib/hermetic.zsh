# Sourced first by every suite, so that what the caller's session holds cannot
# reach the code under test. A suite must give the same result from a shell, a
# tmux pane, a coding agent's tool call and CI.
#
# It isolates, it does not stub behaviour: a suite still sets whatever it needs.

# Nothing here is interactive. An inherited stdin that never closes would hang
# whatever reads it.
exec </dev/null

# Short name: tmux socket paths have a length limit.
_hermetic=$(mktemp -d "${TMPDIR:-/tmp}/dh.XXXXXX") || exit 1
mkdir -p "$_hermetic/home" "$_hermetic/tmux" "$_hermetic/bin"
_hermetic_cleanup() { rm -rf "$_hermetic" }
# A hook and not a trap, which the suite's own EXIT trap would replace.
zshexit_functions+=(_hermetic_cleanup)

# The calling tmux client, agent, apex session and user preferences.
unset -m 'TMUX*' 'PI_*' 'DELTA_*' 'CLAUDE*' 'CODEX*' 'OPENCODE*' 'APEX_*' \
	'XDG_*' 'GIT_*' 'GH_*' AI_AGENT CODING_AGENT DEV_EDITOR KUBECONFIG ZDOTDIR BASH_ENV

# Installed hooks, extensions, skills and caches all hang off HOME. So does
# ~/.zshenv, which every script a suite runs would otherwise source, and which
# may put real binaries ahead of the stubs on PATH.
export HOME="$_hermetic/home"

# A real tmux that a suite does not stub finds no server, not the caller's.
export TMUX_TMPDIR="$_hermetic/tmux"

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
	# Every caller asks about one process as `ps -o <field>= -p <pid>`.
	print -r -- "#!/bin/sh
for last; do :; done
case ' $above ' in *\" \$last \"*) exit 1 ;; esac
exec '$real' \"\$@\"" > "$_hermetic/bin/ps"
	chmod +x "$_hermetic/bin/ps"
}
export PATH="$_hermetic/bin:$PATH"
