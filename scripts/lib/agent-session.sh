# agent-session.sh — which coding agent is running us, and which of its
# conversations. Plain POSIX sh: sourced by zsh (tmux-apex.sh) and bash
# (apex-manager-notify.sh, agent-tmux-status.sh) alike.
#
# Apex needs a conversation id in two places: to tell a resumed manager from a
# cleared one (relink, _apex_manager_agent_gone), and to resume a member into
# the conversation it had (recover). Every supported harness publishes one to
# the processes it starts, each under its own name:
#
#   claude    CLAUDE_CODE_SESSION_ID   tool commands and hooks
#   pi        PI_SESSION_ID            bash tool commands (docs/environment-variables.md)
#   codex     CODEX_THREAD_ID          exec'd commands
#   opencode  OPENCODE_SESSION_ID      shell tool commands
#
# Environment variables are inherited, so these leak: a pi started from a
# shell inside Claude Code carries CLAUDE_CODE_SESSION_ID too, and "first one
# set wins" would hand pi's caller Claude's conversation. The nearest coding
# agent among our ancestors is the one actually running this command, so that
# decides which variable is read. Only when no ancestor is recognisable does
# this fall back to the first variable set.
#
# DELTA_AGENT_SESSION_ID, when set, beats all of that. It is the explicit
# handoff for callers that know the id first-hand: tmux-delta's pi and opencode
# extensions pass it to the scripts they exec, since those run outside any
# agent tool call.

# What an opencode process, and so its pane, can be called: npm installs `opencode2`
# too, and the binary in its package is `opencode.exe`.
DELTA_OPENCODE_NAMES='opencode opencode2 opencode.exe'

# _delta_is_opencode_name <word> — a process name or argv[0], as a path too.
_delta_is_opencode_name() {
	case " $DELTA_OPENCODE_NAMES " in *" ${1##*/} "*) return 0 ;; esac
	return 1
}

# _delta_agent_name <word> — the agent a process name or argv[0] denotes, if any.
_delta_agent_name() {
	case "${1##*/}" in
		claude)   printf 'claude' ;;
		pi)       printf 'pi' ;;
		codex)    printf 'codex' ;;
		*)        _delta_is_opencode_name "$1" && printf 'opencode' ;;
	esac
}

# _delta_agent_ancestor [pid] — "<agent> <pid>" of the nearest ancestor of <pid>
# (default: this shell) that is a coding agent, or nothing. Both the command
# name and argv[0] are checked: pi is a node script, so ps reports its command
# as `node`, but it sets process.title, which is what argv[0] shows.
_delta_agent_ancestor() {
	_das_pid="${1:-$$}" _das_n=0
	while [ -n "$_das_pid" ] && [ "$_das_pid" -gt 1 ] 2>/dev/null && [ "$_das_n" -lt 32 ]; do
		_das_comm=$(ps -o comm= -p "$_das_pid" 2>/dev/null) || return 1
		_das_args=$(ps -o args= -p "$_das_pid" 2>/dev/null)
		if _das_name=$(_delta_agent_name "$_das_comm") || _das_name=$(_delta_agent_name "${_das_args%% *}"); then
			printf '%s %s' "$_das_name" "$_das_pid"
			return 0
		fi
		_das_pid=$(ps -o ppid= -p "$_das_pid" 2>/dev/null | tr -d ' ')
		_das_n=$((_das_n + 1))
	done
	return 1
}

# delta_agent_self [pid] — that agent's name.
delta_agent_self() {
	_das_found=$(_delta_agent_ancestor "$@") || return 1
	printf '%s' "${_das_found%% *}"
}

# delta_agent_pid [pid] — that agent's process id.
delta_agent_pid() {
	_das_found=$(_delta_agent_ancestor "$@") || return 1
	printf '%s' "${_das_found##* }"
}

# _delta_agent_session_var <agent> — that agent's variable's value.
_delta_agent_session_var() {
	case "$1" in
		claude)   printf '%s' "${CLAUDE_CODE_SESSION_ID:-}" ;;
		pi)       printf '%s' "${PI_SESSION_ID:-}" ;;
		# A subagent's commands have a thread of their own, in the same session.
		codex)    printf '%s' "${CODEX_SESSION_ID:-${CODEX_THREAD_ID:-}}" ;;
		opencode) printf '%s' "${OPENCODE_SESSION_ID:-}" ;;
	esac
}

# delta_agent_session_id [agent] — the current conversation id, or nothing.
# <agent> skips the ancestry walk when the caller already knows which agent it
# is asking about (a member record names it).
delta_agent_session_id() {
	if [ -n "${DELTA_AGENT_SESSION_ID:-}" ]; then
		printf '%s' "$DELTA_AGENT_SESSION_ID"
		return 0
	fi
	_dasi_agent="${1:-}"
	[ -n "$_dasi_agent" ] || _dasi_agent=$(delta_agent_self) || _dasi_agent=""
	if [ -n "$_dasi_agent" ]; then
		_dasi_id=$(_delta_agent_session_var "$_dasi_agent")
		[ -n "$_dasi_id" ] && { printf '%s' "$_dasi_id"; return 0; }
		return 1
	fi
	for _dasi_agent in claude pi codex opencode; do
		_dasi_id=$(_delta_agent_session_var "$_dasi_agent")
		[ -n "$_dasi_id" ] && { printf '%s' "$_dasi_id"; return 0; }
	done
	return 1
}

# ─── codex's shared server (issue #125) ──────────────────────────────
#
# codex 0.180 runs the hooks and tool commands of every open codex in one server,
# with the environment of the codex that happened to start it. TMUX_PANE is then
# that codex's pane, whoever the hook or command belongs to. Its own are only the
# conversation id and the working directory. The server is a child of the codex
# that started it, so "my pane is among my ancestors" is true for all of them too:
# only the server itself among the ancestors tells. `codex --no-daemon` has none.

# delta_codex_caller [pid] — what TMUX_PANE is worth here:
#   shared     codex's shared server runs us, so it says nothing
#   sandboxed  nor does it in codex's sandbox, where that server cannot be seen
#   nested     an agent runs the codex that runs us, such as `codex exec` in a tool
#              call, which fires the same hooks, in that agent's pane
# Nothing for anything else.
#
# Called for every hook of every agent, so the process list is not read for the hooks
# of the others. A tool command of codex, and what it runs, has CODEX_THREAD_ID. That
# alone does not make it one: a tmux server started from a tool call passes it on to
# all its panes.
delta_codex_caller() {
	[ -n "${CODEX_THREAD_ID:-}" ] || [ -z "${CLAUDE_PLUGIN_ROOT:-}${DELTA_AGENT_SESSION_ID:-}" ] || return 0
	# Set by the sandbox of macOS.
	[ -z "${CODEX_SANDBOX:-}" ] || { printf 'sandboxed'; return 0; }
	# A pipe, not a here-document: that goes through a temp file in zsh and bash 3.2,
	# and a shared codex then passes for an ordinary one when /tmp is full (issue
	# #153). And `read`, not expansions: to take a line off a variable, zsh needs
	# memory that grows with the square of its length, which nothing limits here.
	_dcc_first="" _dcc_first_tty=""
	ps -A -ww -o pid= -o ppid= -o tty= -o args= 2>/dev/null | awk -v pid="${1:-$$}" '
		{ up[$1] = $2; line[$1] = $3 " " $4 " " $5 }
		END { while (pid in up && n++ < 32) { print line[pid]; pid = up[pid] } }' |
	while read -r _dcc_tty _dcc_cmd _dcc_arg; do
		case "${_dcc_cmd##*/}:$_dcc_arg" in
			codex:app-server) _dcc_name=server ;;
			codex-linux-sandbox:*) _dcc_name=sandbox ;;
			*) _dcc_name=$(_delta_agent_name "$_dcc_cmd") || continue ;;
		esac
		case "$_dcc_name:$_dcc_first" in
			# Or a wrapper of that name that waits for the real one, as Volta's: that
			# has the same terminal, which a tool call has not.
			codex:codex) [ "$_dcc_tty" = "$_dcc_first_tty" ] || { printf 'nested'; return 0; } ;;
			*:codex) printf 'nested'; return 0 ;;
			server:*) printf 'shared'; return 0 ;;
			sandbox:*) printf 'sandboxed'; return 0 ;;
			*:) _dcc_first=$_dcc_name _dcc_first_tty=$_dcc_tty ;;
		esac
	done
}

# delta_codex_open <conversation> — is it open in some codex? codex (since 0.149)
# holds a lock for as long as it is, and until a minute after the last codex that
# showed it went to another. 1 when it is not, 2 when there is no telling. The
# conversation in which codex thinks up a title never has one.
#
# The lock is a flock on a file, which stays behind when codex is killed or its pane
# is closed. So look who holds it, without trying to take it: a codex that is just
# opening the conversation would find it taken, and refuse.
delta_codex_open() {
	_dco_file="${CODEX_HOME:-$HOME/.codex}/thread-writer-locks/$1.lock"
	[ -d "${_dco_file%/*}" ] || return 2
	[ -e "$_dco_file" ] || return 1
	if [ -r "${DELTA_PROC_LOCKS:-/proc/locks}" ]; then
		_dco_inode=$(command ls -i "$_dco_file" 2>/dev/null) || return 1
		# An empty list is that of a sandbox, which sees no one's locks.
		awk -v file="$_dco_inode" '
			BEGIN { split(file, inode, " ") }
			$2 == "FLOCK" && $6 ~ (":" inode[1] "$") { found = 1 }
			END { exit found ? 0 : NR ? 1 : 2 }' "${DELTA_PROC_LOCKS:-/proc/locks}"
	elif command -v lsof >/dev/null 2>&1; then
		[ -n "$(lsof -t "$_dco_file" 2>/dev/null)" ]
	else
		return 2
	fi
}
