# Which pane a codex conversation is in, and whether it is still in it (issue
# #125). Sourced by tmux-apex.sh after apex-state.sh and agent-session.sh.
#
# codex's shared server gives every hook and command the TMUX_PANE of the codex
# that started it (see delta_codex_caller), and nothing it offers says which pane
# shows which conversation. So what is known is used, and anything else is
# "unclear", which changes nothing:
#
#   - the conversation is on record for a manager or a member: the pane recorded
#     there
#   - only one codex can be on that server: its pane. Unless the conversation on
#     record for that pane is still open, because then this is some other one, such
#     as a remote client's

# _codex_ttys — sets `reply` to the ttys with a codex that may be on the shared
# server. Some options besides --no-daemon keep one off it too. Counting those as
# well can only make a pane unclear.
_codex_ttys() {
	local line pid
	local -a w args
	reply=()
	for line in ${(f)"$(ps -U "$UID" -ww -o pid= -o tty= -o args= 2>/dev/null)"}; do
		w=(${=line})
		pid=${w[1]:-}
		shift w
		[[ ${${w[2]:-}:t} == codex && ${w[3]:-} != app-server && $w[1] != \?* ]] || continue
		# ps runs the arguments together, so a prompt that says --no-daemon looks
		# like the option. Linux has them apart; without that, ps will have to do.
		args=("${w[@]}")
		[[ ! -r /proc/$pid/cmdline ]] || args=("${(@0)"$(<"/proc/$pid/cmdline")"}")
		(( ${args[(Ie)--no-daemon]} )) || reply+=("/dev/$w[1]")
	done
	reply=(${(u)reply})
}

# _codex_on_record <pane> — the codex conversation on record for a member's pane, or
# for the manager of its session, whose own pane may be gone.
_codex_on_record() {
	local manager session
	manager=$(tmux show-option -p -t "$1" -qv @apex_session 2>/dev/null)
	if [[ -n $manager ]]; then
		apex_member_get "$manager" "$(tmux show-option -p -t "$1" -qv @apex_member 2>/dev/null)" agent_session_id
		return 0
	fi
	session=$(tmux display-message -p -t "$1" '#S' 2>/dev/null)
	[[ $(_sopt "$session" @apex_role) == manager ]] || return 0
	jq -r 'select(.agent == "codex") | .agent_session // empty' "$(apex_file "$session")" 2>/dev/null
}

# _codex_pane <conversation> — sets `codex_pane` for a hook or command that the
# shared server runs. 1 when that is unclear, with the reason in `codex_unclear`.
_codex_pane() {
	local id="$1" f session pane other rc=0
	typeset -g codex_pane="" codex_unclear=""
	[[ -n $id ]] && { delta_codex_open "$id" || rc=$? }
	if [[ -z $id ]] || (( rc == 1 )); then
		codex_unclear="codex did not name a conversation that is open"
		return 1
	fi
	local -a reply ttys
	_codex_ttys; ttys=($reply)

	local -a files=("$APEX_ROOT"/*/apex.json(N) "$APEX_ROOT"/*/members/*.json(N))
	(( ! ${#files} )) || for f in ${(f)"$(grep -lF -- "$id" $files 2>/dev/null)"}; do
		if [[ ${f:t} == apex.json ]]; then
			session=${f:h:t}
			pane=$(jq -r --arg id "$id" 'select(.agent_session == $id) | .agent_pane // empty' "$f" 2>/dev/null)
		else
			session=${${f:t:r}%%:*}
			pane=$(jq -r --arg id "$id" --arg p "${${f:t:r}#*:}" 'select(.agent_session_id == $id) | $p' "$f" 2>/dev/null)
		fi
		# Pane ids start over with every tmux server, so the session and what runs
		# in the pane have to fit as well.
		[[ -n $pane && $(tmux display-message -p -t "$pane" '#S' 2>/dev/null) == "$session" ]] || continue
		(( ${ttys[(Ie)$(tmux display-message -p -t "$pane" '#{pane_tty}' 2>/dev/null)]} )) || continue
		codex_pane=$pane
		return 0
	done

	if (( ${#ttys} != 1 )); then
		codex_unclear="${#ttys} open codex sessions may share one server, and it does not say which of them this is"
		return 1
	fi
	pane=$(tmux list-panes -a -F '#{pane_tty} #{pane_id}' 2>/dev/null | awk -v t="$ttys[1]" '$1 == t { print $2; exit }')
	if [[ -z $pane ]]; then
		codex_unclear="the only codex it can be is not in a pane of this tmux server"
		return 1
	fi
	other=$(_codex_on_record "$pane")
	if [[ -n $other && $other != "$id" ]] && delta_codex_open "$other"; then
		codex_unclear="the conversation on record for $pane is another one ($other), which is still
  open or was left less than a minute ago. If it was left, try again in a minute"
		return 1
	fi
	codex_pane=$pane
}

# _codex_own_pane <command> — when codex's shared server runs this command, point
# TMUX_PANE at the pane it came from, which decides what everything else here acts
# on. Ends the command when that is unclear, except `doctor`, which only looks.
_codex_own_pane() {
	[[ -n ${CODEX_THREAD_ID:-} ]] || return 0
	local id caller
	caller=$(delta_codex_caller)
	[[ $caller == (shared|sandboxed) ]] || return 0
	id=$(delta_agent_session_id codex) || id=""
	if [[ $caller == shared ]] && _codex_pane "$id"; then
		export TMUX_PANE=$codex_pane
		return 0
	fi
	if [[ $1 == doctor ]]; then
		print -u2 "tmux-apex: cannot tell which pane this codex is in. What follows is about ${TMUX_PANE:-no pane}, which may be another one's."
		# The reason its hooks are being ignored, too.
		[[ $caller != shared ]] || print -u2 "  $codex_unclear."
		return 0
	fi
	[[ $caller == shared ]] || _die "$1: cannot tell which pane this codex is in, so nothing was done:
  the command runs in codex's sandbox, where the codex that runs it cannot be seen.
  Run it outside the sandbox."
	_die "$1: cannot tell which pane this codex is in, so nothing was done:
  $codex_unclear.
  codex runs the commands of all open codex sessions in one shared server, which
  does not say where one came from. A codex with --no-daemon does not use it. To
  move this conversation to one, quit codex and run in the same pane:
    codex --no-daemon resume ${id:-<conversation>}
  If codex then says that it is open in another app, wait a minute and press r."
}

# _codex_shared_pane <pane> — is a codex in this pane that may be on the shared
# server, and is that running?
_codex_shared_pane() {
	local tty
	local -a reply
	tty=$(tmux display-message -p -t "$1" '#{pane_tty}' 2>/dev/null)
	_codex_ttys
	[[ -n $tty ]] && (( ${reply[(Ie)$tty]} )) || return 1
	ps -U "$UID" -ww -o args= 2>/dev/null | grep -qE '^([^ ]*/)?codex app-server '
}

# _codex_shared_warning <manager> — for `doctor`: which codex sessions of this apex
# tmux-delta may not be able to tell from others.
_codex_shared_warning() {
	local manager="$1" m pane
	local -a found=()
	[[ $(jq -r '.agent // empty' "$(apex_file "$manager")" 2>/dev/null) == codex ]] \
		&& pane=$(_agent_pane "$manager") && _codex_shared_pane "$pane" \
		&& found+=("$manager:$pane  manager, conversation $(_codex_manager_thread "$manager")")
	for m in ${(f)"$(apex_members "$manager")"}; do
		[[ $(apex_member_get "$manager" "$m" agent) == codex ]] && _codex_shared_pane "${m#*:}" \
			&& found+=("$m  member, conversation $(apex_member_get "$manager" "$m" agent_session_id)")
	done
	(( ${#found} )) || return 0
	print -u2 "tmux-apex: WARNING — these codex sessions use the server that all open codex sessions share:"
	print -u2 -l -- "  "$^found
	print -u2 "  Its hooks and commands do not say which pane they are for. With a second codex open,"
	print -u2 "  one that cannot be placed is ignored: 'init' refuses, a member's status stands still,"
	print -u2 "  and a /new in the manager is not noticed. fix: quit codex and run, in the same pane:"
	print -u2 "    codex --no-daemon resume <conversation>"
}

# _codex_last_turn <conversation> — its last turn event, as codex records them in
# the conversation's rollout file. Little can follow one, so the end of it will do.
_codex_last_turn() {
	local f
	for f in "${CODEX_HOME:-$HOME/.codex}"/sessions/*/*/*/rollout-*-"$1".jsonl(Nom[1]); do
		tail -c 262144 "$f" 2>/dev/null | LC_ALL=C grep -E \
			'"type":"event_msg","payload":\{"type":"(task|turn)_(started|complete|aborted)"' | tail -n 1
	done
}

# _codex_closed <conversation> — is it known that no codex has it open? Not when there
# is nothing of it here, as with a codex that has another CODEX_HOME.
_codex_closed() {
	local rc=0
	local -a log=("${CODEX_HOME:-$HOME/.codex}"/sessions/*/*/*/rollout-*-"$1".jsonl(N[1]))
	(( ${#log} )) || return 1
	delta_codex_open "$1" || rc=$?
	(( rc == 1 ))
}

# _codex_member_thread <manager> <member> <worktree> — the conversation that a codex
# member is in, to send it something. The one on record, or else the only open one in
# its worktree that is not on record for another: a worker and its reviewer share
# that directory. 1 when it is not known. The message is then typed into the
# member's pane, which is the right one whatever it shows.
_codex_member_thread() {
	local id f home="${CODEX_HOME:-$HOME/.codex}"
	id=$(apex_member_get "$1" "$2" agent_session_id)
	if [[ -n $id ]]; then
		_codex_closed "$id" && return 1
		print -r -- "$id"
		return 0
	fi
	local -a log files=("$APEX_ROOT"/*/apex.json(N) "$APEX_ROOT"/*/members/*.json(N))
	local -aU found=()
	for f in "$home"/thread-writer-locks/*.lock(N); do
		delta_codex_open "${f:t:r}" || (( $? == 2 )) || continue
		log=("$home"/sessions/*/*/*/rollout-*-"${f:t:r}".jsonl(N[1]))
		(( ${#log} )) || continue
		# A subagent has a file of its own, which names the session it is in.
		id=$(head -n1 "$log[1]" | jq -r --arg wt "$3" \
			'select(.type == "session_meta" and .payload.cwd == $wt) | .payload.session_id // empty' 2>/dev/null)
		[[ -n $id ]] && ! grep -qsF -- "\"$id\"" $files && found+=("$id")
	done
	(( ${#found} == 1 )) && print -r -- "$found[1]"
}

# _codex_viewed <manager> <conversation> <now> — is the manager's conversation still
# the one in its pane? codex takes a message for one that no pane shows: either it
# is closed and the message waits until someone resumes it, or it is not closed yet
# and runs a turn that nobody sees.
#   1  no, it is closed
#   2  not known yet. The pane can only have gone over to a conversation that was
#      opened later, so once there is one, wait and see: codex closes the one that
#      was left after a minute, or that long after a turn still running in it.
#      Having outlived that is remembered, so each new conversation costs one wait.
#      One of a member costs none, as that is in the member's pane. (A conversation
#      resumed on a lock file left by a killed codex keeps the time of that file, so
#      it can pass for an older one.)
# 0 as well when codex's files do not tell: no lock files, or no such conversation.
typeset -g _CODEX_CLOSE_SECS=65
_codex_viewed() {
	local manager="$1" thread="$2" now="$3" home="${CODEX_HOME:-$HOME/.codex}" seen f
	local -a log=("$home"/sessions/*/*/*/rollout-*-"$thread".jsonl(Nom[1])) newer own opened used members
	(( ${#log} )) || return 0
	_codex_closed "$thread" && return 1
	newer=("$home"/thread-writer-locks/*.lock(N.om))
	members=("$(apex_members_dir "$manager")"/*.json(N))
	(( ! ${#members} )) || members=(${(f)"$(jq -r '.agent_session_id // empty' $members 2>/dev/null)"})
	newer=(${newer:#*/(${(j:|:)~members:-}|$thread).lock})
	(( ${#newer} )) || return 0
	zmodload -F zsh/stat b:zstat 2>/dev/null || return 0
	zstat -A own +mtime "$home/thread-writer-locks/$thread.lock" 2>/dev/null || return 2
	zstat -A used +mtime "$log[1]" 2>/dev/null || return 2
	seen=$(_apex_watch_state "$manager" codex_seen)
	for f in $newer; do # the newest first
		zstat -A opened +mtime "$f" 2>/dev/null || continue
		(( opened[1] >= own[1] && opened[1] > ${seen:-0} )) || return 0
		delta_codex_open "${f:t:r}" || (( $? == 2 )) || continue
		[[ $(_codex_last_turn "$thread") != *'"payload":{"type":"'(task|turn)'_started"'* ]] || return 2
		(( now - opened[1] >= _CODEX_CLOSE_SECS && now - used[1] >= _CODEX_CLOSE_SECS )) || return 2
		_apex_watch_save "$manager" "{\"codex_seen\":$opened[1]}" || true
		return 0
	done
	return 0
}
