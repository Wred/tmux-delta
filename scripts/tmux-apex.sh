#!/usr/bin/env zsh

# tmux-apex.sh — apex mode for tmux-delta.
#
# One tmux session hosts a "manager" coding agent that spawns, tracks and
# instructs "worker"/"monitor" agent sessions created through the normal
# tmux-delta picker machinery (worktree + session + dev layout).
#
# Transport: per-session @-options carry role metadata, and a JSON state
# tree under $XDG_CACHE_HOME/tmux-delta/apex survives agent context
# compaction. send-keys carries worker-directed messages (`send`), but
# status pings to the manager are pull-based, not pushed: the manager's own
# Claude Code hooks (scripts/apex-manager-notify.sh) call `pending` on its
# behalf on every turn and on resume, so nothing ever writes into the
# manager's own pane — see `pending` below for why that matters.
#
# That pull is manager-driven, so on its own it leaves the manager blind
# between its own turns (issue #14). `watch` closes that gap: a background
# poller, not an agent turn, that watches durable state at ~1s and nudges the
# manager's pane only when `pending` has something — see `watch`.
#
# In-process delivery (issue #78). An agent integration that can inject messages
# into its own conversation (tmux-delta's pi extension and opencode plugin, and
# for Claude Code the background hook apex-claude-wait.sh) advertises that by
# setting the pane option @apex_native_delivery to the agent's pid; it is
# trusted only while that pid is alive. For such a pane nothing is ever typed:
#   - `watch` does not nudge an advertising manager; the integration pulls
#     `pending` itself (wake mode: tmux option @apex_wake_mode, default polite).
#   - `send`, pair relays and `recover` nudges to an advertising claude, pi or
#     opencode member are stored in that member's inbox, which the integration
#     drains with `check`.
# Without it, an opencode member gets nothing, and neither does `watch` type into an
# opencode manager: that could answer a permission dialog.
# codex has no such integration, but takes messages from outside: `watch` hands a
# codex manager its events with `codex queue` (see _apex_watch_codex), as `send`
# does for a codex member (_send_native).
#
# Inbox format, shared by any adapter that consumes it:
#   path     $APEX_ROOT/<manager>/inbox/<member>.jsonl  (<member> = session:%pane)
#   lines    one JSON object per line, oldest first, append-only:
#            {"at": <epoch secs>, "from": "<sender label>", "text": "<message>"}
#            `text` already carries the "[apex from:<label>] " tag.
#   handled  <path>.handled holds the count of leading lines already handled;
#            everything after it is unread. Writers and `check` serialise on
#            the flock <path>.lock. While the count cannot be saved (disk full,
#            inbox/ or the lock not writable), or the messages cannot be
#            printed, `check` exits 1, and the member record holds
#            `inbox_stuck`, for `pending` to report.
#   status   of `check`: 0, what it printed is handled; 1, it is still unread,
#            and a reader discards it. Ended by a signal (above 128, or no
#            status at all), it may be either: a reader takes what it printed,
#            as a message twice is better than one lost.
#   moves    with the member, .handled and all, when its key changes: it is at
#            the path of the key it has now (see _apex_member_move)
#   read it  tmux-apex.sh check [--peek] [--json] <member>, by any key it had
#
# Subcommands: init stop relink recover spawn send check event status pending
#              reap profiles watch doctor authority

SELF="${0:A}"
SCRIPTS="${SELF:h}"

source "${SCRIPTS}/lib/apex-state.sh"
source "${SCRIPTS}/lib/apex-authority.sh"
source "${SCRIPTS}/lib/apex-confirm.sh"
source "${SCRIPTS}/lib/apex-profiles.sh"
source "${SCRIPTS}/lib/pr-cache.sh"
source "${SCRIPTS}/lib/agent-default.sh"
source "${SCRIPTS}/lib/session-mark.sh"
source "${SCRIPTS}/lib/agent-session.sh"
source "${SCRIPTS}/lib/claude-box.sh"
source "${SCRIPTS}/lib/claude-waiting.sh"
source "${SCRIPTS}/lib/codex-pane.sh"
source "${SCRIPTS}/lib/tmux-literal.sh"
source "${SCRIPTS}/lib/run-shell.sh"

APEX_QUIET_SECS=${APEX_QUIET_SECS:-30}

# ─── tmux helpers ────────────────────────────────────────────────────

_die() { print -ru2 -- "tmux-apex: $*"; exit 1; }

# _need_val <context> <flag> $# — guard a two-argument option.
#
# zsh's `shift 2` with only one positional left fails *and leaves $# unchanged*,
# so an unguarded `while (( $# ))` parser spins at 100% CPU forever on a dropped
# value. That is not merely a bad error message here: `verdict` is run by the
# reviewer agent itself, and a wedged pane never reaches its Stop hook — so
# `_settle` never runs and the loop's own "reviewer went idle without a verdict"
# escalation never fires either. The pair just hangs, silently.
#
# Takes the remaining argument count rather than the value, so an intentionally
# empty value (`--note ''`) is still accepted.
_need_val() {
	(( $3 >= 2 )) || _die "$1: $2 needs a value"
}

_cur_session() {
	tmux display-message -p '#S' 2>/dev/null
}

# Session pills draw one icon per agent pane; membership changes change that
# set, so nudge the cache after registering or relinking a member.
_refresh_agent_icons() {
	[[ -n ${1:-} ]] || return 0
	"${SCRIPTS}/agent-icons-refresh.sh" "$1" >/dev/null 2>&1 || true
}

# Member identity is "<session>:<pane_id>" (e.g. "myworktree:%57"); a manager
# is identified by its bare session name. Tmux session names can't contain
# "%", so "contains :%" reliably distinguishes the two shapes.
_is_member() { [[ $1 == *:%* ]]; }
_member_session() { print -r -- "${1%%:*}"; }
_member_pane() { print -r -- "${1#*:}"; }

# _sopt/_sset resolve to pane-scoped options for a member id, session-scoped
# options for a bare session (manager) name.
_sopt() {
	if _is_member "$1"; then
		tmux show-option -p -t "$(_member_pane "$1")" -qv "$2" 2>/dev/null
	else
		tmux show-option -t "$(delta_tmux_arg "$1")" -qv "$2" 2>/dev/null
	fi
}

_sset() {
	local target="$1" key="$2" val="$3"
	if _is_member "$target"; then
		tmux set-option -p -t "$(_member_pane "$target")" "$key" "$(delta_tmux_arg "$val")"
	else
		tmux set-option -t "$(delta_tmux_arg "$target")" "$key" "$(delta_tmux_arg "$val")"
	fi
}

_session_alive() { tmux has-session -t="$(delta_tmux_arg "$1")" 2>/dev/null; }

# A member is alive as long as its pane still exists — the session it lives
# in may host other members too, so session liveness alone isn't enough.
_member_alive() {
	if _is_member "$1"; then
		# Session-scoped on purpose. Pane ids are recycled across a tmux server
		# restart, so matching a bare pane id finds "%7" alive in some unrelated
		# session and reports a dead member as healthy — which made `recover`
		# skip exactly the members it exists to recover (issue #18). Nor is it the
		# pane in the key when that one, or another one for it, has a mark that
		# says so (_apex_pane_member).
		local -a own panes=(${(f)"$(tmux list-panes -a -F '#{session_name}:#{pane_id} #{@apex_member}' 2>/dev/null)"})
		own=(${(M)panes:#"$1"(| *)})
		(( ${#own} )) || return 1
		[[ $own[1] != *' '?* ]] || { [[ ${own[1]##*:} == "${1#*:}" ]]; return }
		panes=(${(M)panes:#*" $1"})
		(( ! ${#panes} ))
	else
		_session_alive "$1"
	fi
}

# _apex_registered <manager> <member> — is there a record under this very key that
# came from a registration? Before issue #119 a hook of a renamed member wrote one
# of its own, which is nobody's.
_apex_registered() {
	local file
	file=$(apex_member_file "$1" "$2")
	[[ -f $file && $(<"$file") == *'"spawned_at"'* ]]
}

# _apex_same_task <manager> <member> <task> — is that (an @apex_task) what the
# member's record says it was given? yes or no, and nothing when either does not
# say. Both forms count for a record with an issue and a PR, and so does the one
# that older versions made of the two (issue #18).
_apex_same_task() {
	[[ -n $3 ]] || return 0
	jq -r --arg t "$3" '[(.issue // "" | select(. != "") | "issue:\(.)"),
			(.review_pr // "" | select(. != "") | "pr:\(.)")]
		| if length == 0 then empty elif any(.[], add; . == $t) then "yes" else "no" end' \
		"$(apex_member_file "$1" "$2")" 2>/dev/null || true
}

# _apex_pane_member <manager> <pane> — the key of the member that <pane> is,
# whatever its session is called now. 1 when it is none of this manager's, or its
# record was removed. 2 when it is one of several and there is no telling which.
# 3 when it is none yet, but wants a record that relink could not move to it.
#
# For that last one, @apex_member is a key with another pane's id. Such a mark says
# only that this pane wants that record, and has its agent. It is never who the
# pane is, and nothing may act on the pane that it names: after a restart of tmux
# that one can be anyone's (issue #143).
#
# The pane says so itself (@apex_member), because its id does not prove it: a
# restarted tmux server hands the same ids out again, and a record from before
# that may still be there. A pane registered before there was that option gets it
# from _apex_member_current. Until then it is the only one with its pane id, not
# counting those that were given another task than the pane was. Of several, it is
# the one whose key is what the pane is called now, if the task is the same too.
# The name alone is no proof: a session can be given any.
_apex_pane_member() {
	local own="" f i task same
	local -a keys=()
	tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qxF -- "$2" || return 1
	[[ -n $1 && $(tmux show-option -p -t "$2" -qv @apex_session 2>/dev/null) == "$1" ]] || return 1
	own=$(tmux show-option -p -t "$2" -qv @apex_member 2>/dev/null)
	if [[ -n $own ]]; then
		own=$(apex_member_key "$1" "$own")
		# Waiting for a record that was removed, every hook would try relink again.
		[[ ${own#*:} == "$2" ]] || { apex_member_exists "$1" "$own" && return 3; return 1 }
	else
		task=$(tmux show-option -p -t "$2" -qv @apex_task 2>/dev/null)
		# Listed once more when there was none: it can have moved after the list was
		# made and before it was read.
		for i in 1 2; do
			for f in "$(apex_members_dir "$1")"/*:"$2".json(N:t:r); do
				_apex_registered "$1" "$f" || continue
				same=$(_apex_same_task "$1" "$f" "$task")
				[[ $same != no ]] || continue
				keys+=("$f")
				[[ $same == yes ]] && _member_alive "$f" && own=$f
			done
			(( ! ${#keys} )) || break
		done
		(( ${#keys} )) || return 1
		[[ -n $own ]] || (( ${#keys} == 1 )) || return 2
		own=${own:-$keys[1]}
	fi
	# Looked up again: another process can be moving it just now.
	apex_member_exists "$1" "$own" || return 1
	print -r -- "$own"
}

# _member_panes <manager> <member> — the panes with that key for a mark: its own,
# and those that want its record (_apex_pane_member).
_member_panes() {
	local -a panes=(${(f)"$(tmux list-panes -a -F '#{@apex_session} #{@apex_member} #{pane_id}' 2>/dev/null)"})
	panes=(${(M)panes:#"$1 $2 "*})
	(( ! ${#panes} )) || print -rl -- ${panes##* }
}

# _member_agent_pane <manager> <member> — the one of them that its agent is in, or
# was. Nothing when there are none.
_member_agent_pane() {
	local p
	local -a panes=(${(f)"$(_member_panes "$1" "$2")"})
	(( ${#panes} < 2 )) || for p in $panes; do
		_pane_agent_exited "$p" "$(apex_member_get "$1" "$2" agent)" || { print -r -- "$p"; return }
	done
	print -r -- "${panes[1]:-}"
}

# _member_alive_elsewhere <manager> <member> — the member's pane is there under
# another session name: its session was renamed, or it was moved to another one,
# and nothing has moved its record yet. Only for asking whether it is there or its
# agent is dead (the watcher, _member_facts, and recover, for its plan and again
# before it acts), which should change nothing. Whoever has something for it calls
# _apex_member_current.
#
# Yes too when the pane may be its own or another member's: what follows from "no"
# is a second agent in its worktree, or the worktree removed. And when its record
# has moved since the caller got <member> from a list of them. And when its agent
# is in another pane now, and relink could not move the record there.
_member_alive_elsewhere() {
	local own rc=0
	_is_member "$2" || return 1
	own=$(_apex_pane_member "$1" "${2#*:}") || rc=$?
	if (( rc == 2 )) || [[ $own == "$2" || $own == "$(apex_member_key "$1" "$2")" ]]; then
		! _member_alive "$2"
		return
	fi
	own=$(_member_agent_pane "$1" "$2")
	[[ -n $own ]] && ! _pane_agent_exited "$own" "$(apex_member_get "$1" "$2" agent)"
}

# _member_unclear <manager> <member> — is that the reason? Prints what to tell the
# human, for status, and for reap and recover, which then leave the member alone.
#
# What settles it is to tell the pane whose it is. Giving the session its old name
# back would not do when the pane was moved to another session.
_member_unclear() {
	local rc=0 pane="${2#*:}"
	_is_member "$2" || return 1
	_apex_pane_member "$1" "$pane" >/dev/null || rc=$?
	(( rc == 2 )) && ! _member_alive "$2" || return 1
	print -r -- "UNCLEAR: pane $pane, now in session $(tmux display-message -p -t "$pane" '#S' 2>/dev/null), may be this member or another one with the same pane id. Left alone until you say which. If it is this one: tmux set-option -p -t $pane @apex_member ${(q-)2}"
}

# _apex_member_current <manager> <key> [<pane>] — the key that the member known as
# <key> has now, for anyone about to read, write or deliver something of its.
#
# A rename tells nobody, so this is also where it is noticed: when the member's
# pane is no longer in the session its key names, its state is moved first. <key>
# may be the old one (a partner, a timer, the manager) or the one it should have
# (its own hooks and integration). For a key that is no member, or one that is
# dead or gone, prints <key>. 1 when its pane is waiting for a record. <pane> is
# the one that asks: about itself, a note of where a member with that key went is
# about an earlier one. 1 as well when the record of that pane's member was removed,
# and there is one by the name the pane has now: that is another member's.
#
# A pane in a window that several sessions share has more than one name. It keeps
# the one it was registered under for as long as that is right.
_apex_member_current() {
	local manager="$1" key="$2" own now rc=0
	if [[ -n $manager ]] && _is_member "$key"; then
		key=$(apex_member_key "$manager" "$key")
		[[ ${2#*:} != "${3:-}" || ${key#*:} == "$3" ]] || key=$2
		own=$(_apex_pane_member "$manager" "${key#*:}") || rc=$?
		if (( ! rc )); then
			if ! _member_alive "$own"; then
				now=$(tmux display-message -p -t "${own#*:}" '#S' 2>/dev/null)
				now="$now:${own#*:}"
				if _member_alive "$now"; then
					# Fails when another process was first, which is as good, or when there
					# is no room. Then it still has the old key, and the next one tries again.
					_apex_member_move "$manager" "$own" "$now" || true
					own=$(apex_member_key "$manager" "$own")
				fi
			fi
			# Also in a pane from before there was this option, as long as it is
			# still clear whose it is.
			[[ $(tmux show-option -p -t "${own#*:}" -qv @apex_member 2>/dev/null) == "$own" ]] \
				|| tmux set-option -p -t "${own#*:}" @apex_member "$own" 2>/dev/null || true
			# Only by a name the pane has now: a removed member's key can have the
			# same pane id. So can a dead one's, and when that could not be set aside,
			# it has this very name.
			if _member_alive "$key"; then key=$own; fi
		elif (( rc == 1 )) && [[ ${2#*:} == "${3:-}" ]]; then
			own=$(tmux show-option -p -t "$3" -qv @apex_member 2>/dev/null)
			[[ -z $own || $own == "$key" ]] || ! apex_member_exists "$manager" "$key" || rc=3
		fi
		(( rc == 3 )) || key=$(apex_member_key "$manager" "$key")
	fi
	print -r -- "$key"
	(( rc != 3 ))
}

# _member_reachable <manager> <member> — can something be delivered to it? Like
# _member_alive, but a rename since its key was looked up does not count: typing
# goes by the pane, and the inbox follows the member.
#
# The two lookups are not one instant, and a move between them would make a live
# member look gone. So a difference counts only when it is still there.
_member_reachable() {
	local own i
	_member_alive "$2" && return 0
	_is_member "$2" || return 1
	for i in {1..5}; do
		own=$(_apex_pane_member "$1" "${2#*:}") || return 1
		[[ $own != "$(apex_member_key "$1" "$2")" ]] || return 0
	done
	return 1
}

# _apex_members_now <manager> — apex_members, by the keys they have now.
_apex_members_now() {
	local s
	local -aU now=()
	for s in ${(f)"$(apex_members "$1")"}; do now+=("$(_apex_member_current "$1" "$s")"); done
	(( ! ${#now} )) || print -rl -- $now
}

# Does any pane in <session> already have a registered apex member on it?
_session_has_apex_member() {
	local p
	for p in ${(f)"$(_session_panes "$1")"}; do
		[[ -n $(tmux show-option -p -t "$p" -qv @apex_role 2>/dev/null) ]] && return 0
	done
	return 1
}

# _session_panes <session> — the ids of all its panes. By comparing names:
# `list-panes -t` also takes a session, or a window, whose name only begins with
# this, and lists one window.
_session_panes() {
	local p
	for p in ${(f)"$(tmux list-panes -a -F '#{session_name}:#{pane_id}' 2>/dev/null)"}; do
		[[ ${p%:*} != "$1" ]] || print -r -- "${p##*:}"
	done
}

# _worktree_user <worktree> <member> — another member, of any manager, whose
# record has that worktree and that is alive, or may be. 1 when there is none.
_worktree_user() {
	local f wt key
	[[ -n $1 ]] || return 1
	for f in "$APEX_ROOT"/*/members/*.json(N); do
		key=${f:t:r}
		[[ $key != "$2" ]] || continue
		wt=$(jq -r '.worktree // empty' "$f" 2>/dev/null)
		# A record that has just moved is read again where it is now.
		[[ -f $f ]] || wt=$(apex_member_get "${f:h:h:t}" "$key" worktree) || continue
		[[ -n $wt && ${wt:A} == "${1:A}" ]] || continue
		# A pane is enough, as for any member, also one that its record could not be
		# moved to: `recover` needs the worktree.
		if _member_alive "$key" || _member_alive_elsewhere "${f:h:h:t}" "$key" \
			|| [[ -n $(_member_agent_pane "${f:h:h:t}" "$key") ]]; then
			apex_member_key "${f:h:h:t}" "$key"
			return 0
		fi
	done
	return 1
}

_main_tree() {
	delta_main_worktree "${1:-$PWD}"
}

# For a member id the pane IS the identity — no indirection needed.
_agent_pane() {
	if _is_member "$1"; then
		_member_pane "$1"
	else
		_sopt "$1" @agent_pane
	fi
}

# Only ever send keys into a pane that is actually running an interactive agent —
# sending into a shell would execute the message as a command.
# pi is a node script — `node` on macOS, its process title `pi` where tmux
# reports that instead. opencode is its own binary.
typeset -g _APEX_AGENT_CMDS="node claude codex gemini pi opencode"

_agent_cmds() {
	local allow
	allow=$(tmux show-option -gqv @tmux_delta_apex_agent_cmds 2>/dev/null)
	print -r -- "${allow:-$_APEX_AGENT_CMDS}"
}

_pane_is_agent() {
	local pane="$1" cmd
	[[ -n $pane ]] || return 1
	tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qxF "$pane" || return 1
	cmd=$(tmux display-message -p -t "$pane" '#{pane_current_command}' 2>/dev/null)
	local -a allowed=(${=$(_agent_cmds)})
	(( ${allowed[(Ie)$cmd]} ))
}

typeset -ga _APEX_SHELLS=(sh bash zsh fish dash ash ksh mksh tcsh csh nu)

# _agent_own_names <agent> — sets `reply` to the process names that mean <agent>
# is running: its own, any only the user's agent list has, and `node` for pi,
# which can show up as that on macOS, and for an agent not in the default list.
# Not the whole default list: a dead agent's pane may well run `node`.
_agent_own_names() {
	local agent=${1:t}
	local -a listed=(${=$(_agent_cmds)}) defaults=(${=_APEX_AGENT_CMDS})
	reply=($agent ${listed:|defaults})
	if [[ $agent == pi ]] || (( ! ${defaults[(Ie)$agent]} )); then
		reply+=(node node-MainThread)
	fi
}

# _pane_agent_exited <pane> <agent> — the pane is there but its agent is not: it
# is dead (remain-on-exit), or back at a shell. Stricter than "not
# _pane_is_agent", because `recover` starts another agent on the strength of it,
# so anything in doubt counts as still running:
#   - the foreground job must be all shells (a wrapper script reads as a shell);
#   - nothing on the tty may be stopped, whatever its name: a suspended agent,
#     or what it runs under, need not be called after it;
#   - nothing on the tty may be named after <agent>, or by a name only the
#     user's agent list has. Not the whole default list: a dead agent can leave
#     `node` children behind. `node` counts only for pi, which can show up as
#     that on macOS, and for an agent that is not in the default list.
_pane_agent_exited() {
	local pane="$1" agent="${2:-claude}" cmd tty line comm
	[[ -n $pane ]] || return 1
	[[ $(tmux display-message -p -t "$pane" '#{pane_dead}' 2>/dev/null) == 1 ]] && return 0
	local -a shells=($_APEX_SHELLS) f
	cmd=$(tmux display-message -p -t "$pane" '#{pane_current_command}' 2>/dev/null)
	(( ${shells[(Ie)$cmd]} )) || return 1
	local -a listed=(${=$(_agent_cmds)}) reply
	(( ${listed[(Ie)$cmd]} )) && return 1
	_agent_own_names "$agent"
	local -a names=($reply)
	tty=$(tmux display-message -p -t "$pane" '#{pane_tty}' 2>/dev/null)
	[[ $tty == /dev/* ]] || return 1
	local -a procs=(${(f)"$(ps -o pgid=,tpgid=,stat=,comm= -t "${tty#/dev/}" 2>/dev/null)"})
	(( ${#procs} )) || return 1
	for line in $procs; do
		f=(${=line})
		[[ $f[3] == [Tt]* ]] && return 1
		comm=${${f[4]#-}:t}
		(( ${names[(Ie)$comm]} )) && return 1
		[[ $f[1] == $f[2] ]] && (( ! ${shells[(Ie)$comm]} )) && return 1
	done
	return 0
}

# _member_agent_exited <manager> <member> [<pane>] — _pane_agent_exited for a member,
# except while it is still launching: its pane is a shell until the agent execs.
_member_agent_exited() {
	local pane=${3:-$(_member_agent_pane "$1" "$2")}
	_pane_agent_exited "${pane:-$(_agent_pane "$2")}" "$(apex_member_get "$1" "$2" agent)" || return 1
	[[ $(apex_member_get "$1" "$2" status) == starting ]] || return 0
	local since
	since=$(apex_member_get "$1" "$2" recovered_at)
	[[ -n $since ]] || since=$(apex_member_get "$1" "$2" spawned_at)
	[[ $since != <-> ]] || (( $(date +%s) - since >= APEX_RECOVER_NUDGE_WAIT ))
}

# _apex_utf8_locale — name of a UTF-8 locale to run multibyte pattern matches
# under, or "" if this machine has none.
#
# The box-drawing characters the prompt heuristic matches on are multibyte, and
# under a single-byte locale (LC_ALL=C, which hooks and cron can hand us) a
# bracket expression like [│┃|] matches individual *bytes* of them instead. The
# result is not an error, it is a silently wrong answer: the caret check then
# fails, every box reads as empty, and `send` quietly stops clearing before it
# types. Pin the locale rather than inherit it.
#
# Cached in APEX_UTF8_LOCALE — `locale -a` is not free and this runs per member
# in `status`.
_apex_utf8_locale() {
	if [[ -n ${APEX_UTF8_LOCALE+set} ]]; then
		print -r -- "$APEX_UTF8_LOCALE"
		return 0
	fi
	local cur=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
	if [[ ${cur:l} == *utf(-|)8* ]]; then
		APEX_UTF8_LOCALE=$cur
		print -r -- "$APEX_UTF8_LOCALE"
		return 0
	fi
	# Prefer C.UTF-8 (no collation surprises) over a language locale; take any
	# UTF-8 locale over none. Naming differs by platform: glibc spells it
	# "C.utf8", macOS ships only language locales.
	local l first=""
	APEX_UTF8_LOCALE=""
	for l in ${(f)"$(locale -a 2>/dev/null)"}; do
		case ${l:l} in
			c.utf8|c.utf-8)             APEX_UTF8_LOCALE=$l; break ;;
			en_us.utf8|en_us.utf-8)     APEX_UTF8_LOCALE=$l ;;
			*utf8|*utf-8) [[ -z $first ]] && first=$l ;;
		esac
	done
	[[ -z $APEX_UTF8_LOCALE ]] && APEX_UTF8_LOCALE=$first
	print -r -- "$APEX_UTF8_LOCALE"
}

# _pane_input_line <pane> — the text currently sitting unsent in the agent's
# input box, or "" if the box looks empty.
#
# Agent TUIs (Claude Code, codex) render input inside a box-drawn prompt:
#
#     ╭──────────────────────────────╮
#     │ > mark ready for review      │
#     ╰──────────────────────────────╯
#
# so the pending text is recoverable from a plain capture: find the last
# prompt line in the visible pane and strip the frame off it. This is a
# heuristic on rendered cells, and it deliberately cannot distinguish real
# typing from the agent's own *autosuggestion ghost text* — Claude Code
# predicts a plausible next input and paints it into the empty box, which
# looks identical here (issue #10). Callers must phrase what they report
# accordingly: "unsent input", never "someone typed this".
#
# Claude Code's box is found by its two rules (lib/claude-box.sh), and its first
# line with anything on it is the answer, "" for an empty box. Everything below
# is for panes without that box. codex (0.180.0) draws the same box with another
# caret, see _codex_input. There, two things keep the heuristic from
# firing on ordinary agent output, which is full of lines that begin with a
# caret (shell transcripts, markdown blockquotes, diffs):
#
#   - Only the bottom of the *visible* pane is read, never scrollback. The
#     input box lives there; a wider window is all false-positive surface.
#   - A framed prompt wins over an unframed one. If the pane draws a box at
#     all, an unframed caret line is output rather than pending input. Panes
#     with no box at all (a bare `❯ ` prompt) still work, they just have no
#     frame to disambiguate with.
_pane_input_line() {
	local pane="$1" cap
	[[ -n $pane ]] || return 1
	cap=$(tmux capture-pane -e -p -t "$pane" 2>/dev/null) || return 1
	_box_line_of "$cap"
}

# _pane_input_text <pane> — the whole draft on one line, for telling whether it
# changed and for reporting what was cleared. _pane_input_line's one line is
# what a sent message is matched against.
_pane_input_text() {
	local pane="$1" cap
	[[ -n $pane ]] || return 1
	cap=$(tmux capture-pane -e -p -t "$pane" 2>/dev/null) || return 1
	_box_text_of "$cap"
}

_box_text_of() {
	setopt localoptions extendedglob
	local -x LC_ALL
	LC_ALL=$(_apex_utf8_locale)
	[[ -z $LC_ALL ]] && unset LC_ALL
	if ! _claude_input "$1" && ! _codex_input "$1"; then
		_box_line_of "$1"
		return
	fi
	_box_join
}

# _box_join — the box lines in `reply` as one line.
_box_join() {
	setopt localoptions extendedglob
	local line
	local -a out=()
	for line in "${reply[@]}"; do
		line=${${line##[[:space:]]##}%%[[:space:]]##}
		[[ -n $line ]] && out+=("$line")
	done
	print -r -- "${(j: :)out}"
}

# _claude_input <capture> — sets `reply` to the lines of Claude Code's input box
# with the caret removed. 1 when the pane does not show one. Two rules are not
# enough to say so (a question dialog draws them too): the box starts with a
# caret, or has scrolled it away and says so on its top rule.
_claude_input() {
	setopt localoptions extendedglob
	_claude_box "$1" || return 1
	local first=${reply[1]:-} REPLY
	if [[ $first == [[:space:]]#(❯|\>|\!)([[:space:]]*|) ]]; then
		first=${first##[[:space:]]#}
		reply[1]=${first#(❯|\>|\!)}
		return 0
	fi
	local -a lines=("${(@f)1}")
	_strip_escapes "$lines[claude_box_first]"
	[[ $REPLY == *↑*more* ]]
}

# _shaded_box <capture> — _claude_box for a box that is a block of background
# colour instead: sets `reply`, and `claude_box_first` / `claude_box_last` to the
# blank rows that pad it. 1 when the lowest such block is not the input box.
#
# codex shades other things too. The input box is the lowest block and starts with a
# blank row; a menu's selected row does not, and the `›` of a past message is dim.
_shaded_box() {
	setopt localoptions extendedglob
	local line part sgr text bg="" first_bg run="" REPLY
	local -a lines=("${(@f)1}")
	integer i first=0 last=0
	typeset -gi claude_box_first=0 claude_box_last=0
	typeset -ga reply=()
	for (( i = 1; i <= ${#lines}; i++ )); do
		# A colour stays on until it is changed, across lines as well. What counts
		# is the one the first character of a line has, or else the line's last.
		line=${lines[i]} first_bg=""
		[[ $line == [^$'\e']* ]] && first_bg=${bg:-none}
		for part in "${(@)${(@ps:\e[:)line}[2,-1]}"; do
			sgr=${part%%m*} text=${part#*m}
			case $sgr in
				(|0|0\;*|49)              bg="" ;;
				(48[\;:]*|4[0-7]|10[0-7]) bg=$sgr ;;
			esac
			[[ -z $first_bg && -n $text ]] && first_bg=${bg:-none}
		done
		first_bg=${${first_bg:-$bg}:#none}
		if [[ -z $first_bg ]]; then
			run=""
		elif [[ $first_bg == "$run" ]]; then
			last=i
		else
			run=$first_bg first=i last=i
		fi
	done
	(( first && last > first )) || return 1
	_strip_escapes "$lines[first]"
	[[ $REPLY == [[:space:]]# ]] || return 1
	claude_box_first=first claude_box_last=last
	for line in "${(@)lines[first+1,last]}"; do
		_strip_dim "$line"
		reply+=("$REPLY")
	done
}

# _codex_input <capture> [<cursor row>] — _claude_input for codex, which draws its
# box in two ways: shaded where it could ask the terminal for its background, and
# otherwise between two rules like Claude Code. The caret is `›`, or `»` at the
# highest effort, on the first visible line however long the draft. In shell mode it
# is `!`, which is left in, as what is entered there gets run.
#
# With a cursor row (from 1, 0 for a hidden cursor) the cursor must be in the box.
# Nothing in codex's output can imitate that, and it is not so while a dialog or a
# menu has the keyboard, even one that leaves the box visible.
#
# Kept apart from _claude_input because the dialog checks take Claude Code's box on
# screen to mean that no dialog is open, which is not known of codex.
_codex_input() {
	setopt localoptions extendedglob
	local find
	for find in _shaded_box _claude_box; do
		$find "$1" || continue
		[[ ${reply[1]:-} == (›|»|!)([[:space:]]*|) ]] || continue
		[[ -z ${2:-} ]] || (( claude_box_first < $2 && $2 <= claude_box_last )) || continue
		reply[1]=${reply[1]#(›|»)}
		return 0
	done
	return 1
}

# _codex_look <pane> — what a codex pane shows, for the watcher:
#   codex_box    1 when its input box is on screen, has the keyboard and belongs to
#                a conversation, and the pane is in no tmux mode
#   codex_in_mode  1 when the pane is in one, as copy mode: tmux then pastes without
#                the brackets that codex's questions ignore, and keeps the Enter
#   codex_starting  1 when the box is there before that (_codex_session_shown)
#   codex_at     "<pane id> <cursor column> <cursor row>" of a box that has the
#                keyboard, for _codex_enter
#   codex_draft  the text in it
#   codex_turn   the line above it that says a turn is running, "• Working (9s • esc
#                to interrupt)". Only output that is not indented can look like it;
#                see _codex_turn_live for that.
_codex_look() {
	setopt localoptions extendedglob
	typeset -g codex_box="" codex_starting="" codex_draft="" codex_turn="" codex_at=""
	typeset -g codex_in_mode=""
	local cap cursor line REPLY
	# In one call, so that the cursor belongs to the screen.
	cap=$(tmux capture-pane -e -p -t "$1" \; \
		display-message -p -t "$1" '#{cursor_flag} #{cursor_y} #{cursor_x} #{pane_id} #{pane_in_mode}' 2>/dev/null) || return 0
	local -a at=(${=cap##*$'\n'})
	cap=${cap%$'\n'*}
	[[ ${at[5]:-} != <1-> ]] || codex_in_mode=1
	cursor=0
	[[ ${at[1]:-} != 1 || ${at[2]:-} != <-> ]] || cursor=$(( at[2] + 1 ))
	_codex_input "$cap" $cursor || return 0
	(( ${#at} < 4 )) || codex_at="$at[4] $at[3] $at[2]"
	codex_draft=$(_box_join)
	local -a lines=("${(@f)cap}")
	# Only an empty box: one with a draft is refused anyway, and in a very narrow
	# pane nothing may be left below it while apex's own text is there.
	if [[ -z $codex_draft ]] && ! _codex_session_shown "${(F)lines[claude_box_last+1,-1]}"; then
		codex_starting=1
		return 0
	fi
	codex_box=1
	integer i
	for (( i = claude_box_first - 1; i > 0 && i >= claude_box_first - 12; i-- )); do
		_strip_escapes "$lines[i]"
		[[ $REPLY == [^[:space:]]*\([0-9hms\ ]##\ •\ *\ to\ interrupt\)* ]] || continue
		codex_turn=$REPLY
		break
	done
	# Only now: the turn and the draft are still what they are.
	[[ -z $codex_in_mode ]] || codex_box=""
}

# _codex_session_shown <what is below the box> — does it belong to a conversation?
#
# codex 0.180 draws a live, empty box before it has one: while it starts, and while
# it resumes or forks. Only then does it ask whether to trust the folder, to review
# hooks or where to resume, which take single keys. Below that early box is nothing
# but "? for shortcuts", or "f1 for shortcuts" and the like where that key is
# remapped. A conversation's has its status line, "← for agents",
# "100% context left" or "tab to queue" there.
_codex_session_shown() {
	setopt localoptions extendedglob
	local line REPLY below=""
	for line in "${(@f)1}"; do
		_strip_escapes "$line"
		# The hint, with whatever key it is set to. By line, so that a status line
		# without a "·" is not taken with it.
		REPLY=${REPLY//[^·]# for shortcuts/}
		[[ $REPLY == [[:space:]]#(───*|) ]] || below+=" $REPLY"
	done
	[[ $below == *[^[:space:]]* ]]
}

# _codex_turn_live <manager> <now> — is $codex_turn really a running turn's? That
# line counts the seconds. One that has stood still for a while is a copy of it in
# the agent's output, or belongs to a codex that hangs.
_codex_turn_live() {
	local last since
	last=$(_apex_watch_state "$1" turn)
	if [[ $codex_turn != "$last" ]]; then
		_apex_watch_save "$1" "$(jq -nc --arg l "$codex_turn" --argjson t "$2" '{turn:$l, turn_since:$t}')" || true
		[[ -n $codex_turn ]]
		return
	fi
	[[ -n $codex_turn ]] || return 1
	since=$(_apex_watch_state "$1" turn_since)
	[[ $since == <1-> ]] && (( $2 - since < 10 ))
}

# What the watcher types into a manager's input box.
typeset -g _APEX_NUDGE="[apex] a member just changed state — the pending events are attached to this message; review them and act."

# _apex_nudge_left <draft> — is that the watcher's nudge, left there unsubmitted? Only
# when it is all there is, but for where the box wraps it: with a word more, or
# less, somebody has been at it, and it is theirs.
_apex_nudge_left() {
	[[ -n $1 && ${1//[[:space:]]/} == "${_APEX_NUDGE//[[:space:]]/}" ]]
}

# _codex_ready <manager> <pane> <now> — may a codex manager be typed into? Only when
# its own input box has the keyboard, with nothing in it and no turn running. A
# draft, a dialog (where Enter could approve a command) or a screen it does not know
# is no. A nudge that was left there is no draft: _send_to_pane clears it.
_codex_ready() {
	_codex_look "$2"
	[[ -n $codex_box ]] || return 1
	[[ -z $codex_draft ]] || { [[ ${APEX_SEND_CLEAR:-1} == 1 ]] && _apex_nudge_left "$codex_draft" } || return 1
	! _codex_turn_live "$1" "$3"
}

# _codex_dialog <capture> — is codex waiting for an answer, as for an approval? 0
# when it is, with what it asks in REPLY. Goes by the footer at the very bottom,
# which a narrow pane wraps. In codex's output that cannot be at the bottom, where
# its input box and status lines are. There are three kinds:
#
#   - an approval of a command, an edit or more permissions: "press enter to
#     confirm or esc to cancel", and the caret on a numbered choice
#   - a form, as for an MCP tool's approval, an MCP server's question or codex's
#     own: "enter to submit … esc to cancel", or "… to interrupt", or with its
#     notes field open "… esc to clear notes | enter to submit answer", or
#     "… all" at the last of several questions, then "… to navigate questions"
#     when the keyboard is back on the choices, and "… to interrupt" when that
#     key is not Esc. It need not have choices, so the footer is all there is to
#     go by.
#   - one of the questions that come before anything else runs, each known by its
#     title as well: whether to trust the folder (_APEX_CODEX_TRUST), also when
#     the directory is changed inside codex; whether to open a folder that is
#     saved as untrusted; which directory to resume in; and hooks to review.
#     Their footers are "enter continue · esc …", with "· ^c quit" ("⌃c" on
#     macOS) unless the pane is narrow, and "enter confirm · esc skip". And
#     whether to update codex, "enter continue · esc skip", where Enter installs it
#     with npm or the like. What they ask is in _APEX_CODEX_STARTUP.
#   - "Submit with unanswered questions?" after a form.
#
# Only for knowing and saying what a pane shows. What may be typed into is decided
# the other way round, by _pane_refuses.
typeset -g _APEX_CODEX_TRUST="Trust this folder?"
typeset -ga _APEX_CODEX_STARTUP=("$_APEX_CODEX_TRUST" "Open this untrusted folder?"
	"Which directory to resume in?" "Hooks need review" "Update available")
_codex_dialog() {
	setopt localoptions extendedglob
	local line
	local -a lines=()
	for line in "${(@f)1}"; do
		_strip_escapes "$line"
		line=${${REPLY##[[:space:]]##}%%[[:space:]]##}
		[[ -n $line ]] && lines+=("$line")
	done
	REPLY=""
	local foot=${(L)${(j: :)lines[-3,-1]}//[[:space:]]##/ }
	integer i selected=0 first=0
	if [[ $foot == *"press enter to confirm or esc to cancel" ]]; then
		for (( i = ${#lines}; i > 0; i-- )); do
			if (( ! selected )); then
				[[ $lines[i] == ›\ <->.\ * ]] && selected=i
			fi
			if (( selected )) && [[ $lines[i] == (›\ |)1.\ * ]]; then first=i; break; fi
		done
		(( selected )) || return 1
		for (( i = first - 1; i > 0; i-- )); do
			[[ $lines[i] == "Would you like"* ]] && break
		done
		(( i > 0 )) || i=$(( first > 4 ? first - 4 : 1 ))
	elif [[ $foot == *"enter to submit"*"esc to "(cancel|interrupt)
		|| $foot == *"enter to submit "(answer|all)*" to interrupt"
		|| $foot == *"esc to clear notes"*"enter to submit "(answer|all)(|*"to navigate questions"|*"to interrupt") ]]; then
		# What is asked is between the field count and the answer.
		for (( i = ${#lines}; i > 0; i-- )); do
			[[ $lines[i] == (Field|Question)\ <->/<->* ]] && break
		done
		local -i head=i
		for (( first = head + 1; first < ${#lines}; first++ )); do
			[[ $lines[first] == (›|─)* || $lines[first] == 1.\ * ]] && break
		done
		(( i = head ? head + 1 : (first > 4 ? first - 4 : 1) ))
	elif [[ $foot == *"enter continue · esc "(back|cancel|use\ session)(|" · "("^"|"⌃")"c quit") ]]; then
		if [[ -n ${(M)lines:#"Trust this folder?"*} ]]; then
			REPLY=$_APEX_CODEX_TRUST
		elif [[ -n ${(M)lines:#Folder access} ]]; then
			REPLY=$_APEX_CODEX_STARTUP[2]
		elif [[ -n ${(M)lines:#Working directory · *} ]]; then
			REPLY=$_APEX_CODEX_STARTUP[3]
		else
			return 1
		fi
		return 0
	elif [[ $foot == *"enter confirm · esc skip" && -n ${(M)lines:#Hooks need review} ]]; then
		REPLY=$_APEX_CODEX_STARTUP[4]
		return 0
	elif [[ $foot == *"enter continue · esc skip" && -n ${(M)lines:#Update available*} ]]; then
		REPLY=$_APEX_CODEX_STARTUP[5]
		return 0
	elif [[ $foot == *"press enter to confirm or esc to go back" \
		&& -n ${(M)lines:#Submit with unanswered questions\?} ]]; then
		REPLY="Submit with unanswered questions?"
		return 0
	else
		return 1
	fi
	local what=""
	(( first > i )) && what=${(j: :)${(@)lines[i,first-1]:#Environment:*}}
	what=${what//[[:space:]]##/ }
	(( ${#what} > 220 )) && what="${what[1,217]}..."
	REPLY=$what
}

# _pane_codex_dialog <pane> — _codex_dialog for what the pane shows now.
_pane_codex_dialog() {
	local cap
	cap=$(tmux capture-pane -p -t "$1" 2>/dev/null) || return 1
	_codex_dialog "$cap"
}

# _codex_asks <what> — the same in words, for a _codex_dialog that left <what>.
_codex_asks() {
	case $1 in
		"$_APEX_CODEX_TRUST")       print "codex is asking there whether to trust the folder" ;;
		"$_APEX_CODEX_STARTUP[5]")  print "codex is asking there whether to update itself" ;;
		*)                          print "codex is asking for an approval or an answer there" ;;
	esac
}

# _pane_codex_startup <pane> — is codex at a question that comes before anything
# else runs? What it asks is left in REPLY.
_pane_codex_startup() {
	_pane_codex_dialog "$1" && (( ${_APEX_CODEX_STARTUP[(Ie)$REPLY]} ))
}

# _pane_codex_trust <pane> — is codex asking whether to trust the folder?
_pane_codex_trust() {
	local REPLY
	_pane_codex_dialog "$1" && [[ $REPLY == "$_APEX_CODEX_TRUST" ]]
}

# _box_line_of <capture> — _pane_input_line's parsing half, against a capture
# the caller already has. Split out so the send verify loop can answer both of
# its questions ("is our text still in the box", "has the pane changed at
# all") from one capture: it used to fork tmux twice per tick, which is 50
# forks per attempt at the default ceiling and — less obviously — sampled the
# two facts milliseconds apart, giving them one more way to disagree about the
# same moment.
_box_line_of() {
	setopt localoptions extendedglob
	# Scoped to this function; zsh calls setlocale() on assignment, and the
	# restore on return puts back whatever the caller had.
	local -x LC_ALL
	LC_ALL=$(_apex_utf8_locale)
	[[ -z $LC_ALL ]] && unset LC_ALL
	local cap="$1" line text REPLY
	if _claude_input "$cap" || _codex_input "$cap"; then
		for line in "${reply[@]}"; do
			line=${${line##[[:space:]]##}%%[[:space:]]##}
			[[ -n $line ]] && break
		done
		print -r -- "$line"
		return 0
	fi
	local boxed="" boxed_seen="" bare=""
	local -a lines=(${(f)cap})
	(( ${#lines} > 12 )) && lines=(${lines[-12,-1]})
	for line in $lines; do
		_strip_escapes "$line"
		line=$REPLY
		local edge=""
		[[ $line == [[:space:]]#[│┃\|]* ]] && edge=1
		# Strip a leading box edge, then require a prompt caret. Note "$" is
		# NOT a caret here: no agent TUI uses it, but agent output prints
		# "$ some-command" constantly.
		text=${line##[[:space:]]#[│┃|]}
		text=${${text##[[:space:]]##}%%[[:space:]]##}
		[[ $text == [\>❯][[:space:]]* ]] || continue
		text=${text#[\>❯]}
		# Strip the trailing box edge and padding.
		text=${text%[│┃|]}
		text=${${text##[[:space:]]##}%%[[:space:]]##}
		if [[ -n $edge ]]; then
			boxed=$text; boxed_seen=1
		else
			bare=$text
		fi
	done
	if [[ -n $boxed_seen ]]; then
		print -r -- "$boxed"
	else
		print -r -- "$bare"
	fi
}

# _attention_reason_of <capture> — why a member showing "needs attention" is
# showing it, as "<reason>\t<detail>".
#
# `@agent_needs_attention` is a boolean, and three very different situations
# set it: a worker blocked at a permission/safety dialog it cannot dismiss
# itself, a worker that just ended its turn at an empty prompt, and a worker
# that finished and is waiting for follow-up. Only the first needs a decision
# *now*, and only the first produces no further transitions — so it also
# produces no further pings, which is how one sat blocked for seven hours
# while `status` reported it correctly the whole time (issue #63).
#
# Reasons:
#   permission-prompt  a modal choice dialog is on screen; the detail carries
#                      its text so the manager can answer without capturing
#                      the pane by hand.
#   interrupted        the box is idle, but the last thing the pane printed
#                      says the turn died mid-response — an API error, or
#                      Claude Code's own "your computer went to sleep
#                      mid-response, the response above may be incomplete".
#                      The agent is alive and will not continue on its own.
#   idle               no dialog, no error notice, input box on screen.
#   unknown            none of those could be established — no capture, no
#                      box, or something on screen this does not recognise.
#
# `unknown` is deliberately its own answer and never folds into `idle`: the
# reassuring case is the one that gets ignored, and the whole defect here was
# a manager reading a state that could not distinguish "fine" from "stuck".
# `interrupted` exists for the same reason — an interrupted turn leaves a
# pane that looks exactly like a clean end-of-turn from outside, sets the
# same flag, and likewise produces no further transitions and so no further
# ping. It is a distinct reason because the manager's read of it differs:
# clean idle is self-resolving, an interrupted turn needs a send, and often
# has uncommitted work behind it.
#
# Claude Code 2.1.358 draws its dialogs with no frame at all, under a single
# rule and over a footer ending "esc to cancel". With text in the input box it
# draws the box below the dialog instead, with no footer and no caret on a
# choice, only "Send or clear your message to answer" above the box. Either way,
# lines below the rule above the first choice are read as if framed. Plan
# approval is instead hidden altogether while there is text in the box, leaving
# only a notice that there is a question, which is then all there is to quote.
#
# Sets _apex_dialog_sure when the answer is permission-prompt on more than a
# list and a question, which output can show too: see _dialog_open.
#
# Matching is on the dialog's own rendered shape rather than on any message
# text we choose, because the text belongs to the agent, not to us. Claude
# Code draws it inside the same box as the prompt:
#
#     ╭─────────────────────────────────────────╮
#     │ Bash command                            │
#     │   rm -f $TMPDIR/*                       │
#     │ Do you want to proceed?                 │
#     │ ❯ 1. Yes                                │
#     │   2. No, and tell Claude what to do (esc)│
#     ╰─────────────────────────────────────────╯
#
# so the load-bearing signal is the numbered choice list *inside the box*,
# with the selection caret Claude Code always renders on exactly one of them —
# or, as a fallback for a dialog whose caret did not render, one choice plus an
# explicit question line. A single numbered line is not enough (agent output is
# full of "1. do this"), being inside a box is not enough either (agents on
# this repo draw bordered tables with numbered rows), and requiring the
# question text alone would be worse still, since it is prose and prose gets
# reworded.
#
# The interrupted-turn notice has no shape to match on, only text, so that
# half is an explicit prefix list (_APEX_INTERRUPT_PATTERNS) against unframed
# lines. Prose does get reworded, which is why an unrecognised notice has to
# land in `idle` rather than being pretended away — the list is a way to catch
# the known cases early, not a claim to catch all of them. It errs in the same
# direction the dialog half does: a missed case reports a member as ordinarily
# idle, which is what it already looked like, whereas a false positive tells
# the manager to go send a worker that was fine.
# Lowercased line *prefixes* that mark a turn killed mid-response. Each one is
# how Claude Code has actually opened such a line on a stalled worker, matched
# case-insensitively so a reworded capitalisation does not silently drop a
# case, and anchored at the start of the line because unanchored they are
# short enough to occur in ordinary narration (see the match site below).
#
# "may be incomplete" was on this list and is not any more: it is the tail of
# the sleep notice, so the full notice still matches on its own opening, but
# on its own the phrase is something a worker writes about its own work.
#
# Each prefix is also kept short enough to survive the notice being *wrapped*
# across lines by a narrow pane — "your computer went to sleep" rather than
# "...mid-response", which a wrap can push onto the second line. The cost of a
# longer prefix is a silent false negative; the cost of this one is nothing,
# since nobody narrates that phrase about their own work.
#
# Not on the list, on purpose: "Interrupted by user" (a human stopped that
# turn deliberately — reporting it back to the manager as a fault would be
# reporting the manager to itself) and usage-limit notices (real stalls, but
# a send does not fix them, so they want their own reason and their own
# advice rather than being folded in here).
typeset -ga _APEX_INTERRUPT_PATTERNS=(
	'api error'
	'your computer went to sleep'
	'request was aborted'
)

_attention_reason_of() {
	setopt localoptions extendedglob
	# Same reason _box_line_of pins it: the box-drawing characters and the ❯
	# are multibyte, and under LC_ALL=C a bracket expression matches their
	# individual bytes instead — which is not an error, just a silently wrong
	# answer.
	local -x LC_ALL
	LC_ALL=$(_apex_utf8_locale)
	[[ -z $LC_ALL ]] && unset LC_ALL

	# `pat` is declared here rather than at its use site: a bare `local x` for
	# a name already local to the frame *prints* it in zsh, which on a loop
	# body means the function quietly emits "pat=..." lines into whatever is
	# reading it (tests/apex-status.test.sh guards exactly that).
	local cap="$1" line text pat REPLY
	typeset -gi _apex_dialog_sure=0
	# Blank lines stay, so that _claude_box's line numbers hold here.
	local -a lines=() filled=()
	for line in "${(@f)cap}"; do
		_strip_escapes "$line"
		lines+=("$REPLY")
		[[ $REPLY == *[^[:space:]]* ]] && filled+=(${#lines})
	done

	# Claude Code's input box, whose lines are a draft rather than output.
	integer box_first=0 box_last=0 stashed=0 cancel=0 i
	_claude_input "$cap" && box_first=$claude_box_first box_last=$claude_box_last

	# The hint or notice over a box that has a dialog waiting, wrapped or not.
	local above="" footer="" notice=""
	local -i seen=0
	for (( i = box_first - 1; i > 0 && seen < 5; i-- )); do
		[[ $lines[i] == *[^[:space:]]* ]] || continue
		above="${lines[i]##[[:space:]]#} $above"
		(( ++seen ))
		text=${above//[[:space:]]##/ }
		[[ $text == "Send or clear your message to answer"* ]] && stashed=1
		if [[ $text == "Claude has a question for you. It shows once you send or clear"* ]]; then
			stashed=1 notice=${text%% }
			# Without any tip drawn between it and the box.
			[[ $notice == *"typing."* ]] && notice="${notice%%typing.*}typing."
		fi
	done

	# The key hints are looked for outside the box: a draft may quote them.
	for i in $filled; do
		(( i > box_last )) && footer+=" $lines[i]"
		(( i >= ${filled[-4]:-1} && i > box_last )) || footer=""
	done
	[[ ${(L)footer//[[:space:]]##/ } == *"esc to cancel"* ]] && cancel=1
	# Under two rules but over those hints is no input box.
	(( cancel && ! stashed )) && box_first=0 box_last=0

	# An unframed dialog: from the rule above its "1." down.
	integer dialog=0 end=${#lines}
	(( stashed )) && end=$(( box_first - 1 ))
	# With the notice, any "1." on screen is output.
	if (( cancel || stashed )) && [[ -z $notice ]]; then
		for (( i = end; i > 0; i-- )); do
			if (( ! dialog )); then
				[[ $lines[i] == [[:space:]]#(❯[[:space:]]#|)1.[[:space:]]* ]] && dialog=i
			elif [[ $lines[i] == (───|▔▔▔)* ]]; then
				break
			fi
		done
		# With the top rule off screen, the dashed one under the title will do.
		if (( dialog && i == 0 )); then
			for (( i = 1; i < dialog; i++ )); do [[ $lines[i] == ╌* ]] && break; done
			(( i < dialog )) || i=0
		fi
		(( dialog )) && dialog=$(( i + 1 ))
	fi

	# A dialog whole, whatever its height and nothing above it; otherwise the
	# bottom of the pane.
	integer from=${filled[-30]:-1}
	(( dialog )) && from=$dialog
	# Nothing of a hidden dialog is on screen to read.
	[[ -n $notice ]] && from=$(( end + 1 ))

	local -i choices=0
	local question="" caret_seen="" sel_seen="" interrupt="" bare=""
	local -a detail=()
	(( box_first )) && caret_seen=1
	for (( i = from; i <= end; i++ )); do
		(( box_first && i >= box_first && i <= box_last )) && continue
		line=$lines[i]
		local framed=""
		[[ $line == [[:space:]]#[│┃\|]* ]] && framed=1
		text=${line##[[:space:]]#[│┃|]}
		text=${text%[│┃|]}
		text=${${text##[[:space:]]##}%%[[:space:]]##}
		[[ -z $text ]] && continue
		if (( dialog && i >= dialog )); then
			framed=1
			# Its own rules and key hints say nothing about what is asked.
			[[ $text == (─|╌)* || ${text:l} == *"esc to cancel"* \
				|| $text == "Send or clear your"* || $text == "shift+tab "* ]] && continue
		fi

		# Every dialog signal below is gated on `framed`, because the dialog
		# is drawn inside the box and agent *output* is not. Ungated, an
		# ordinary end-of-turn recap — "Here is what I did: 1. Fixed the
		# parser 2. Added a test" — counts as a choice list and reports a
		# finished worker as blocked at a safety prompt. That is the mirror
		# image of the defect this function exists to fix, and it lands
		# somewhere worse than a wrong label: `_cmd_status` suppresses the
		# unsent-input warning for a permission-prompt member, so a
		# misclassification also hides a real stuck-send.
		if [[ -n $framed ]]; then
			# A numbered choice, with or without the selection caret:
			# "1. Yes", "❯ 2. No, and tell Claude ...". Tested before the
			# caret check, which the "❯ " would otherwise swallow.
			if [[ $text == ([❯\>][[:space:]]#|)<->.[[:space:]]* ]]; then
				# Claude Code renders the selection caret on exactly one
				# choice, and a table does not have one. `framed` alone only
				# asks "is this inside a box", and agents on this repo draw
				# boxes constantly — a bordered table with numbered rows was
				# still reading as a blocked safety dialog.
				[[ $text == [❯\>]* ]] && sel_seen=1
				# Pre-increment: `choices++` evaluates to the *old* value, so
				# the first one exits non-zero, and this function is sourced
				# into the test suite's shell, which runs under `err_return`
				# — the count would return out of the function at the first
				# choice line and every dialog would classify as idle. Found
				# that way.
				(( ++choices ))
				continue
			fi
		fi
		# A caret line means the input box is drawn and accepting input, which
		# is what tells "idle" apart from "unknown". It is never detail: it is
		# the frame, not the question.
		if [[ $text == [\>❯][[:space:]]* || $text == [\>❯] ]]; then
			caret_seen=1
			continue
		fi
		if [[ -n $framed ]]; then
			# The question line is pulled out and re-appended last, so the
			# detail reads operation-then-question however the dialog
			# ordered it.
			if [[ $text == *\? ]]; then
				question=$text
				continue
			fi
			# Everything else inside the box is what the dialog is *about* —
			# the tool name and the command it wants to run. That is the text
			# the decision actually turns on, so it is what the detail
			# reports.
			detail+=("$text")
			continue
		fi

		# Unframed, i.e. transcript output. Interrupted-turn notices are
		# printed here; a member that merely typed the phrase into its own
		# input box has not been interrupted by anything.
		#
		# Matched as a line *prefix*, not a substring. Claude Code prints
		# these on a line of their own, and the phrases are short enough to
		# occur in ordinary prose — "a retry wrapper so an API error no
		# longer aborts the poller" is the kind of sentence a worker on this
		# repo writes at the end of a perfectly healthy turn, and reading it
		# as a dead turn produces a spurious `send`. Anchoring costs a real
		# notice only if Claude Code starts prefixing them with text, which
		# leaves the member in `idle` — the direction this errs in already.
		#
		# Leading decoration is stripped first, so a bulleted or gutter-marked
		# notice ("· API Error: 500") still matches.
		bare=${text##[^[:alnum:]]##}
		for pat in $_APEX_INTERRUPT_PATTERNS; do
			if [[ ${bare:l} == ${pat}* ]]; then interrupt=$bare; break; fi
		done
	done

	# Two arms, and the caret is what makes the first one safe. The second
	# stays uncaret-ed on purpose: it is the fallback for a dialog whose caret
	# did not render, and it pays for that looseness with an explicit question
	# line, which a table has no reason to carry.
	# Otherwise Claude Code's input box on screen means no dialog has replaced
	# it, whatever the output above it quotes.
	if (( stashed )) || { (( ! box_first )) && { { (( choices >= 2 )) && [[ -n $sel_seen ]] } \
	   || { (( choices >= 1 )) && [[ -n $question ]] } } }; then
		(( stashed || cancel || ${#sel_seen} )) && _apex_dialog_sure=1
		local d
		# Oldest-first, capped: the dialog's first lines name the tool and the
		# operation, and a ping line has to stay a line. Capped before the
		# question is appended, so the question is never the thing that gets
		# dropped — it is the part that says what is being asked.
		(( ${#detail} > 3 )) && detail=(${detail[1,3]})
		[[ -n $question ]] && detail+=("$question")
		[[ -n $notice ]] && detail=("$notice")
		d=${(pj: | :)detail}
		(( ${#d} > 220 )) && d="${d[1,217]}..."
		print -r -- "permission-prompt	${d}"
		return 0
	fi
	# A live dialog outranks an error notice above it: the dialog is the thing
	# blocking *now*, and answering it is what unblocks the pane either way.
	if [[ -n $interrupt ]]; then
		local d=$interrupt
		(( ${#d} > 220 )) && d="${d[1,217]}..."
		print -r -- "interrupted	${d}"
		return 0
	fi
	if [[ -n $caret_seen ]]; then
		print -r -- "idle	"
		return 0
	fi
	print -r -- "unknown	"
}

# _pane_attention_reason <pane> — _attention_reason_of against a live pane.
# Answers "unknown" rather than failing when the pane cannot be read: a
# member whose pane has gone is a member whose reason is genuinely not known.
_pane_attention_reason() {
	local pane="$1" cap
	[[ -n $pane ]] || { print -r -- "unknown	"; return 0 }
	cap=$(tmux capture-pane -p -t "$pane" 2>/dev/null) || { print -r -- "unknown	"; return 0 }
	_attention_reason_of "$cap"
}

# _dialog_open <capture> — is a dialog on screen, where typed text picks options
# and Enter confirms one? Not the same question as permission-prompt. Refusing
# to type takes more than the label does: a bordered list with a question in a
# codex or opencode pane would otherwise block delivery while it is on screen. A
# dialog with no numbered choices has only its caret and footer to show.
_dialog_open() {
	setopt localoptions extendedglob
	local -x LC_ALL
	LC_ALL=$(_apex_utf8_locale)
	[[ -z $LC_ALL ]] && unset LC_ALL
	local line REPLY
	local -a lines=()
	# Not in $(…): _apex_dialog_sure has to survive the call.
	_attention_reason_of "$1" >/dev/null
	(( _apex_dialog_sure )) && return 0
	_claude_input "$1" && return 1
	for line in ${(f)1}; do
		_strip_escapes "$line"
		[[ $REPLY == *[^[:space:]]* ]] && lines+=("$REPLY")
	done
	(( ${#lines} )) || return 1
	[[ ${(L)${(j: :)lines[-4,-1]}//[[:space:]]##/ } == *"esc to cancel"* ]] \
		&& (( ${lines[(I)[[:space:]]#❯[[:space:]]*]} ))
}

# _pane_prompt_recorded <pane> — "permission-prompt" or "permission-notice" when
# its hooks say a prompt is open (_claude_waiting), else nothing.
_pane_prompt_recorded() {
	local manager session said
	manager=$(tmux show-option -p -t "$1" -qv @apex_session 2>/dev/null)
	[[ -n $manager ]] || return 0
	session=$(tmux display-message -p -t "$1" '#{session_name}' 2>/dev/null)
	said=$(_claude_waiting "$manager" "${session}:$1")
	[[ $said == permission-* ]] && print -r -- "${said%%$'\t'*}"
	return 0
}

# What the hooks say is an extra reason not to type, next to what is on screen.
# Their saying nothing is not a reason to type.
_pane_dialog_open() {
	local cap said
	said=$(_pane_prompt_recorded "$1")
	[[ $said == permission-prompt ]] && return 0
	cap=$(tmux capture-pane -p -t "$1" 2>/dev/null) || { [[ -n $said ]]; return }
	_dialog_open "$cap" && return 0
	[[ -n $said ]] && ! _claude_input "$cap"
}

# _pane_runs_codex <pane> [<agent>] — by what apex has on record, or else by what
# runs there: an npm-installed codex shows as `node`.
_pane_runs_codex() {
	[[ ${2:-} == codex ]] \
		|| [[ $(tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null) == codex ]]
}

# _pane_runs_opencode <pane> [<agent>] — an npm-installed one can be just `node` there.
_pane_runs_opencode() {
	[[ ${2:-} == opencode ]] && return 0
	[[ $(tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null) == opencode ]]
}

# _pane_may_be_codex <pane> — for a pane apex does not know the agent of: does it
# show codex's input box, one of its dialogs, or what cannot be told apart from
# one? An npm-installed codex is just `node` there.
#
# Claude Code's box rules it out, and so does a pane named after another agent.
_pane_may_be_codex() {
	setopt localoptions extendedglob
	local cmd cap line REPLY
	cmd=$(tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null)
	[[ $cmd != (claude|pi|opencode|gemini) ]] || return 1
	cap=$(tmux capture-pane -e -p -t "$1" 2>/dev/null) || return 1
	_claude_input "$cap" && return 1
	_codex_input "$cap" && return 0
	_codex_dialog "$cap" && return 0
	local -a lines=()
	for line in "${(@f)cap}"; do
		_strip_escapes "$line"
		[[ $REPLY == *[^[:space:]]* ]] && lines+=("${REPLY##[[:space:]]##}")
	done
	(( ${#lines} > 12 )) && lines=("${(@)lines[-12,-1]}")
	# The selected row of a numbered choice, or of any menu over its key hints.
	(( ${lines[(I)›\ <->.\ *]} )) && return 0
	local hints=${(L)lines[-3,-1]}
	(( ${#lines} < 3 )) && hints=${(L)lines}
	[[ $hints == *enter* && $hints == *esc* ]] && (( ${lines[(I)›*]} ))
}

typeset -g _APEX_IN_MODE="that pane is in copy mode or another tmux mode"

# _pane_in_mode <pane> — copy mode, the tree of choose-tree and so on. What is
# typed there goes to the mode: a letter can act on it, or open a prompt that
# send-keys then waits at until somebody answers it (issue #179).
_pane_in_mode() {
	[[ $(tmux display-message -p -t "$1" '#{pane_in_mode}' 2>/dev/null) == <1-> ]]
}

# _type_unless_mode <pane id> <command> <also> [<tmux arguments> \;] — run a tmux
# command that types into the pane, only while it is in no mode (and <also>, if
# not empty, holds). tmux checks and runs in one go, so nothing comes between.
# The mode is not left: somebody may be reading there. 0 run, 1 tmux failed or the
# pane is gone, 2 it may or may not have run, 3 held back.
_type_unless_mode() {
	local only_if='#{==:#{pane_in_mode},0}' out
	[[ -z $3 ]] || only_if="#{&&:$only_if,$3}"
	out=$(tmux "${@:4}" if-shell -F -t "$1" "$only_if" \
		"$2 ; display-message -p typed" \
		"display-message -p -t $1 'held#{pane_in_mode}'") || return 1
	# A line of it: a user's hook, as after-load-buffer, can print there too, and
	# text that was typed must not be taken for a failure and sent again.
	local -a said=("${(@f)out}")
	(( ! ${said[(Ie)typed]} )) || return 0
	# if-shell does not fail for a pane that is gone: it has no mode to print.
	(( ! ${said[(Ie)held]} )) || return 1
	(( ${said[(I)held<->]} )) || return 2
	return 3
}

# _pane_refuses <pane> [<agent>] — 0 when nothing may be typed into <pane> now,
# with why in APEX_SEND_BLOCKED when there is more to say than "a dialog is open".
#
# For codex the rule is the positive one: only its own input box, with the cursor
# in it, is typed into. Its dialogs and menus come in more shapes than can be
# listed, so a screen that is not known counts as blocked. The draft, if any, is
# left in `codex_draft`.
_pane_refuses() {
	APEX_SEND_BLOCKED=""
	if ! _pane_runs_codex "$1" "${2:-}" \
		&& { [[ -n ${2:-} ]] || ! _pane_may_be_codex "$1" }; then
		if _pane_in_mode "$1"; then
			APEX_SEND_BLOCKED=$_APEX_IN_MODE
			return 0
		fi
		_pane_dialog_open "$1"
		return
	fi
	_codex_look "$1"
	[[ -z $codex_box ]] || return 1
	local REPLY
	# One look, so that a question that comes up now is not taken for another.
	if [[ -n $codex_in_mode ]]; then
		APEX_SEND_BLOCKED=$_APEX_IN_MODE
	elif _pane_codex_dialog "$1"; then
		APEX_SEND_BLOCKED=$(_codex_asks "$REPLY")
	elif [[ -n $codex_starting ]]; then
		APEX_SEND_BLOCKED="codex is still starting there, or resuming or forking a conversation"
	else
		APEX_SEND_BLOCKED="codex's input box is not recognised there"
	fi
}

# _clear_pane_input <pane> — empty the agent's input box, best effort.
# Echoes whatever is still in the box afterwards ("" on success).
#
# C-u alone is not enough. It kills to the start of the line, so it leaves
# anything to the right of the cursor — and an autosuggestion is painted
# *ahead* of a cursor sitting at column 0, which is exactly the case this
# needs to handle, where C-u on its own is a no-op. C-e first, then C-u,
# kills a whole line. A multi-line draft takes two rounds per line (the text,
# then the newline), so carry on past three for as long as the box is changing.
_clear_pane_input() {
	local pane="$1" cap still="" sig="" before i
	for (( i = 1; i <= 50; i++ )); do
		before=$sig
		_type_unless_mode "$pane" "send-keys -t $pane C-e" "" \
			&& _type_unless_mode "$pane" "send-keys -t $pane C-u" ""
		# 3: a mode has come up, and no later round would get through.
		local -i held=$(( $? == 3 ))
		sleep 0.1
		cap=$(tmux capture-pane -e -p -t "$pane" 2>/dev/null)
		still=$(_box_text_of "$cap")
		[[ -z $still ]] && break
		(( held )) && break
		# The raw lines: a round that removes only a newline leaves the text as
		# it was.
		_codex_input "$cap" || _claude_box "$cap" || reply=()
		sig="$still"$'\n'"${(F)reply}"$'\n'"${#reply}"
		(( i >= 3 )) && [[ $sig == "$before" ]] && break
	done
	[[ -z $still ]] || still=$(_box_line_of "$cap")
	print -r -- "$still"
}

# _box_pending <box-line> <sent-text> [residue] — is <box-line> our own line
# still sitting unsent, rather than something else the pane has since drawn?
#
# True when the box shows the whole line or the leading part of it. Prefix,
# not suffix: a line wider than the box soft-wraps and _pane_input_line only
# ever returns the caret line, so the tail of a long message is not visible
# there at all and matching on it would pass unconditionally, checking
# nothing. Anything else in the box is somebody else's text — a repainted
# suggestion, a human's draft — which means ours is gone.
#
# <residue> is text the caller already knows was in the box and would not
# clear, so our message got typed onto the end of it and the box reads
# `<residue><message>`. Strip it and the prefix test works on the remainder
# as if the box had been clean. Without that, a spliced send fails the prefix
# test on its very first read, the retry loop concludes "our text is gone, so
# it was submitted", and rc 2 — typed but never submitted — is unreachable on
# every spliced path (issue #22). Note this is a *known* residue, recorded
# before we typed: a substring match would find our text under an unknown
# prefix too, but it also matches an autosuggestion that quotes us back and
# gives up the soft-wrap protection the prefix direction exists for.
_box_pending() {
	local sent="$2" residue="${3:-}" left
	left=${1#"$residue"}
	if [[ -n $residue ]]; then
		# _pane_input_line trims, so a residue that ended in spaces was
		# recorded without them while the box still renders them between it
		# and our text. Drop that gap rather than let it fail the prefix test.
		while [[ $left == ' '* ]]; do left=${left# }; done
		# A retype into a box that will not clear appends rather than replaces,
		# so after N attempts the box holds `<residue><text><text>…`. Collapse
		# the repeats, or the second attempt onward reads as "not our text" and
		# the stall is lost again. Only on this path: on a clean box, text
		# beyond ours still means ours is gone.
		# Guarded on a non-empty $sent: stripping "" never shortens $left, so
		# an empty sent-text would spin here forever.
		if [[ -n $sent ]]; then
			while [[ $left == "$sent"?* ]]; do left=${left#"$sent"}; done
		fi
	fi
	[[ -n $left ]] || return 1
	[[ $sent == "$left"* ]]
}

# _pane_activity_sig <pane> — fingerprint of the *whole* visible pane.
#
# _pane_input_line answers "is our text still in the box", which cannot tell
# "never submitted" apart from "submitted, but the TUI has not repainted the
# box empty yet" (issue #24). This answers a different question — "is the pane
# doing anything at all" — and the two together can: an agent that accepted
# our message is rendering something (spinner, token counter, tool output), so
# its pane changes between samples. A pane whose every cell is identical for a
# full second, with our text still sitting in the box, is genuinely stalled.
#
# The fingerprint is the capture itself. Panes are one screen, so string
# comparison is exact and cheaper than shelling out to a hash.
_pane_activity_sig() {
	local pane="$1" cap
	[[ -n $pane ]] || return 1
	cap=$(tmux capture-pane -e -p -t "$pane" 2>/dev/null) || return 1
	print -r -- "$cap"
}

# _pane_type <pane> <text> [<agent>] — the text into the input box, without the
# Enter. Through a buffer, as `send-keys -l` cannot be put behind the check for a
# tmux mode without quoting the text for tmux. The bytes that arrive are the same,
# except that from tmux 3.7 on paste-buffer spells out control characters and
# invalid UTF-8, as "^[" for ESC; tab and text are unchanged.
#
# For codex a bracketed paste. Its questions ignore a paste, while each typed
# character answers them: "n", "q" or "2" decline the trust question. One can come
# up between the last look and the text.
#
# In pieces there, since a paste of more than 1000 characters shows as "[Pasted
# Content 1517 chars]", which is not known as apex's own text. Without control
# characters, one of which could end the paste early.
#
# In a tmux mode, as copy mode, tmux would also leave the brackets out. 0 typed, 1
# tmux failed, 2 a mode came up with some of the text in the box (codex only), 3 it
# was there and nothing was typed.
_pane_type() {
	setopt localoptions extendedglob
	local to=$1 text=$2 buf="apex-$$-$RANDOM" bracket=""
	local -i size=1000000000 pieces=0 rc
	if [[ ${3:-} == codex ]]; then
		bracket="-p " size=900
		# The pane's id, which can be quoted in a tmux command whatever the session
		# is called.
		[[ -z ${codex_at:-} ]] || to=${codex_at%% *}
		# So that a piece ends between two characters. Where the locale counts
		# bytes, no fewer than there are characters, a text this short is one piece
		# anyway.
		if (( ${#text} > size )); then
			local -x LC_ALL
			LC_ALL=$(_apex_utf8_locale)
			[[ -z $LC_ALL ]] && unset LC_ALL
		fi
		text=${text//[[:cntrl:]]/ }
	fi
	while [[ -n $text ]]; do
		rc=0
		# One call to tmux: the idle send is not to get slower.
		print -rn -- "${text[1,size]}" \
			| _type_unless_mode "$to" "paste-buffer ${bracket}-d -b $buf -t $to" "" \
				load-buffer -b $buf - \; || rc=$?
		if (( rc )); then
			# -d has not run.
			tmux delete-buffer -b $buf 2>/dev/null
			(( rc == 3 )) || return 1
			(( pieces )) && return 2
			return 3
		fi
		(( pieces += 1 ))
		text=${text[size+1,-1]}
	done
}

# _codex_enter <pane> — look, then Enter, only while the cursor is visible and
# where that look saw it (codex_at), and the pane in no tmux mode, which would keep
# the key. tmux checks that and sends the key in one go,
# so nothing comes between. codex 0.180 hides the cursor at its questions at the
# start and at approvals, and puts it elsewhere in a form's text field, so this
# also holds for a screen that passed as a box. 0 sent, 1 tmux failed, 2 not sent.
#
# A running turn's redraws hide the cursor for an instant, which fails the look or
# the check. Both are tried again, up to five times, unless codex asks something.
_codex_enter() {
	local -a at
	local -i try rc
	for (( try = 1; try <= 5; try++ )); do
		(( try == 1 )) || sleep 0.1
		if _pane_refuses "$1" codex; then
			_pane_codex_dialog "$1" && return 2
			continue
		fi
		at=(${=codex_at})
		(( ${#at} == 3 )) || continue
		rc=0
		_type_unless_mode "$at[1]" "send-keys -t $at[1] Enter" \
			"#{&&:#{cursor_flag},#{&&:#{==:#{cursor_x},$at[2]},#{==:#{cursor_y},$at[3]}}}" || rc=$?
		(( rc != 0 )) || return 0
		# 2: the key may be out, so no second one.
		(( rc == 3 )) || return $rc
	done
	return 2
}

# _pane_enter <pane> [<agent>] — what submits the text _pane_type put there, unless
# something has come up meanwhile, which a working agent can raise at any moment.
# 2 when nothing was sent for that.
_pane_enter() {
	if [[ ${2:-} == codex ]]; then
		_codex_enter "$1"
	else
		_pane_refuses "$1" "${2:-}" && return 2
		local -i rc=0
		_type_unless_mode "$1" "send-keys -t $1 Enter" "" || rc=$?
		(( rc != 1 )) || return 1
		(( rc == 0 )) || return 2
	fi
}

# _send_to_pane <pane> <text> [<agent>] — one line, literal, then Enter.
#
# Three hazards, all seen live:
#
#   1. Whatever is already in the input box gets our text appended to it, and
#      the agent receives one spliced line. The box is not reliably empty:
#      a human may be mid-draft, and Claude Code paints predictive ghost text
#      into an idle box on its own (issue #10). So clear the box first — and
#      say what was cleared, on stderr and in the event log, so nothing
#      vanishes silently and the operator isn't left guessing whether they
#      lost real typing. Clearing is best effort and verified, not assumed;
#      if the box will not drain, say so and splice rather than lie.
#   2. A TUI takes text that arrives at once as a paste; firing Enter in the same
#      instant lands mid-paste and gets dropped by some agent TUIs (observed
#      with codex — the message sits unsubmitted until a later, separate
#      Enter arrives). Give the pane a tick to finish processing the paste.
#   3. Even after that tick the Enter can be swallowed. Verify from the pane
#      that the box drained, and retry a bounded number of times if our own
#      text is still sitting there *and the pane has gone completely quiet* —
#      see the retry loop below for why the second half matters (issue #24).
#
# Sets APEX_SEND_CLEARED to the pre-existing input it discarded ("" if none),
# and APEX_SEND_UNCONFIRMED=1 when it returned 0 without ever seeing the box
# drain (a busy pane held our text past the ceiling; retrying would risk a
# duplicate turn, so it did not).
# Nothing is typed into an open dialog, where it would choose an option and the
# Enter would confirm it: a permission prompt would be approved unread. Nor into a
# pane in a tmux mode (_type_unless_mode).
#
# A codex pane is typed into only while its input box is recognised and empty,
# so a draft there is left alone and refused too (see _pane_refuses).
#
# Returns 0 delivered, 1 refused/tmux failure, 2 typed but never submitted,
# 3 a dialog is open, the pane is in a tmux mode, or for codex there is no empty
# input box, and nothing was typed.
_send_to_pane() {
	local pane="$1" text="$2" agent="${3:-}"
	text=${text//$'\n'/ }
	text=${text//$'\r'/ }
	[[ -z $text ]] && return 1

	# APEX_SEND_CLEARED is the pre-send box read, taken before we know whether
	# clearing will take. APEX_SEND_SPLICED says it did not: the text below is
	# still in the box and our message got appended to it. Callers that log
	# APEX_SEND_CLEARED must log this too — "we discarded a draft" and "we
	# garbled our own instruction onto one" are opposite outcomes, and on the
	# relay path the stderr line that distinguishes them is unread by design.
	APEX_SEND_CLEARED=""
	APEX_SEND_SPLICED=""
	APEX_SEND_UNCONFIRMED=""
	local codex_box="" codex_starting="" codex_draft="" codex_turn="" codex_at="" codex_in_mode=""
	if _pane_refuses "$pane" "$agent"; then
		print -u2 "tmux-apex: pane $pane: ${APEX_SEND_BLOCKED:-a dialog is open}; not typing into it"
		return 3
	fi
	# From here on it is held to codex's rule, whatever it shows next.
	[[ -z $codex_box ]] || agent=codex
	# What apex itself left there nobody else will clear, and it blocks the pane. Of a
	# message whose first line has scrolled out of the box the rest does not say whose
	# it is, so that stays, and the sender is told.
	if [[ -n $codex_draft ]] \
		&& ! { { [[ $codex_draft == '[apex from:'* ]] || _apex_nudge_left "$codex_draft" } \
			&& [[ ${APEX_SEND_CLEAR:-1} == 1 ]] }; then
		APEX_SEND_BLOCKED="codex's input box there holds unsent input"
		print -u2 "tmux-apex: pane $pane: $APEX_SEND_BLOCKED; not typing into it"
		return 3
	fi
	APEX_SEND_CLEARED=$(_pane_input_text "$pane" 2>/dev/null)
	if [[ -n $APEX_SEND_CLEARED ]] && [[ ${APEX_SEND_CLEAR:-1} == 1 ]]; then
		print -u2 "tmux-apex: pane $pane had unsent input; clearing it before delivery:"
		print -u2 "  ${APEX_SEND_CLEARED}"
		print -u2 "  (often the agent's own autosuggestion ghost text rather than typed"
		print -u2 "   input — see issue #10; recorded in the apex event log either way)"
		local unclearable
		unclearable=$(_clear_pane_input "$pane")
		# Nothing is appended to a codex box: it is refused below.
		if [[ -n $unclearable && $agent != codex ]]; then
			APEX_SEND_SPLICED="$unclearable"
			print -u2 "tmux-apex: pane $pane input box did not clear; delivery will be"
			print -u2 "  appended to: ${unclearable}"
		fi
	elif [[ -n $APEX_SEND_CLEARED ]]; then
		# APEX_SEND_CLEAR=0: report, but leave the box alone and let the
		# splice happen rather than destroying input the operator may want.
		APEX_SEND_SPLICED=$(_pane_input_line "$pane" 2>/dev/null)
		print -u2 "tmux-apex: pane $pane has unsent input and APEX_SEND_CLEAR=0;"
		print -u2 "  delivering anyway — it will be appended to: ${APEX_SEND_CLEARED}"
	fi
	# Clearing takes a while, and codex is typed into only with an empty box.
	if [[ $agent == codex && -n $APEX_SEND_CLEARED ]]; then
		local refused=0
		_pane_refuses "$pane" "$agent" && refused=1
		if (( ! refused )) && [[ -n $codex_draft ]]; then
			APEX_SEND_BLOCKED="codex's input box there did not clear"
			print -u2 "tmux-apex: pane $pane: $APEX_SEND_BLOCKED; not typing into it"
			refused=1
		fi
		# Nothing is known to have been cleared then, so callers must not log it.
		if (( refused )); then
			APEX_SEND_CLEARED=""
			return 3
		fi
	fi

	# With the cursor right behind "@word" or "$word" codex offers files or skills, and
	# Enter then takes the first of those into the box instead of submitting it (issue
	# #170). A space closes that list, and codex trims it off. $text stays as it is, to
	# be found in the box again.
	local typed=0 keys="$text"
	[[ $agent != codex || ${text##*[[:space:]]} != *[@$]* ]] || keys+=" "
	_pane_type "$pane" "$keys" "$agent" || typed=$?
	# 2 or 3: a tmux mode came up since the look.
	if (( typed == 3 )); then
		APEX_SEND_BLOCKED=$_APEX_IN_MODE
		print -u2 "tmux-apex: pane $pane: $APEX_SEND_BLOCKED; not typing into it"
		# A box that did not clear is not to be logged as cleared.
		[[ -z $APEX_SEND_SPLICED ]] || APEX_SEND_CLEARED="" APEX_SEND_SPLICED=""
		return 3
	fi
	(( typed != 2 )) || return 2
	(( typed == 0 )) || return 1
	sleep 0.2
	_pane_enter "$pane" "$agent" || return $?

	# Submitted means our own line is no longer pending in the box.
	#
	# Retries never fire a bare Enter. After a successful submit the agent
	# frequently repaints an autosuggestion of its own; if that ghost ever
	# fooled _box_pending, a bare Enter would submit the agent's guess as a
	# real instruction — the issue #10 failure mode, reintroduced by the fix
	# for it. Clear and retype instead, so the worst case is our own message
	# delivered twice rather than the agent's guess delivered once.
	#
	# Retrying on a timeout alone is what delivered messages twice for real
	# (issue #24): under a loaded turn the box can still show our text
	# seconds after the submit landed, and no fixed poll window is long
	# enough to rule that out. So the retry is gated on pane *activity*, not
	# on elapsed time. Our text still in the box plus a pane that has not
	# changed a single cell for a second is a stall; the same box with a pane
	# that keeps repainting is an agent working on what we just sent, and
	# retyping into that is the duplicate. Wait such a pane out to the
	# ceiling and, if the box never drains, report delivery as unconfirmed
	# (APEX_SEND_UNCONFIRMED) rather than sending it again.
	# Residue tracks what the box still holds *under* our text, so the pending
	# check below can see past it. It starts as whatever clearing failed to
	# drain and is re-read on every retype, because a retry's own clear may
	# well succeed where the first attempt's did not.
	local left i j sig sig0 residue="$APEX_SEND_SPLICED"
	local -i static
	# Clamped, not trusted. `local -i x=abc` is 0 with no error in zsh, and a
	# settle of 0 skips the poll loop entirely: nothing is ever read back, so
	# every send reports delivered-but-unconfirmed forever and no retry can
	# fire. A knob that silently turns off the verification it exists to tune
	# is the failure this repo already guards against at the door for `watch`
	# (see _apex_watch_check_knobs). Warn rather than _die: this is a library
	# function on the delivery path, and refusing to send is worse than
	# sending with the documented defaults.
	local -i settle idle
	settle=${APEX_SEND_SETTLE_TICKS:-25}
	idle=${APEX_SEND_IDLE_TICKS:-5}
	if (( settle < 1 )); then
		print -u2 "tmux-apex: APEX_SEND_SETTLE_TICKS='${APEX_SEND_SETTLE_TICKS}' is not a positive integer; using 25"
		settle=25
	fi
	if (( idle < 1 )); then
		print -u2 "tmux-apex: APEX_SEND_IDLE_TICKS='${APEX_SEND_IDLE_TICKS}' is not a positive integer; using 5"
		idle=5
	fi
	# An idle threshold above the ceiling can never be reached, which is the
	# settle=0 failure by another route: no retry could ever fire.
	(( idle > settle )) && idle=$settle
	for i in 1 2 3; do
		# Re-snapshot per attempt, after that attempt's Enter: the retype's
		# own repaint is our doing, not the agent's activity.
		sig0=$(_pane_activity_sig "$pane")
		static=0
		for (( j = 1; j <= settle; j++ )); do
			sleep 0.2
			# One capture answers both questions, and answers them about the
			# same instant — see _box_line_of.
			sig=$(_pane_activity_sig "$pane" 2>/dev/null)
			left=$(_box_line_of "$sig")
			_box_pending "$left" "$text" "$residue" || return 0
			if [[ $sig == "$sig0" ]]; then
				(( static += 1 ))
				(( static >= idle )) && break
			else
				sig0="$sig"; static=0
			fi
		done
		if (( static < idle )); then
			# Never went quiet: the pane is alive and holding our text, which
			# is redraw lag far more often than a swallowed Enter. Say so and
			# stop, instead of guessing and risking a second real turn.
			APEX_SEND_UNCONFIRMED=1
			print -u2 "tmux-apex: pane $pane still shows the sent text after" \
				"$(printf '%.1f' $(( settle * 0.2 )))s, but has been repainting throughout —"
			print -u2 "  treating it as delivered rather than retyping (issue #24);" \
				"a duplicate turn is worse than an unconfirmed one."
			return 0
		fi
		# The only thing this attempt's clear can tell us about the residue is
		# whether it is gone. It cannot re-derive it: the box read it returns is
		# `<residue><text>` from the attempt before, truncated to the caret line,
		# so for any message wider than the box it ends mid-message. Taking that
		# as the residue would strip our own text out of every later box read —
		# which reads as "our text is gone, so it was submitted" and puts issue
		# #22 straight back for exactly the long relay messages that provoked
		# it. So keep the residue recorded before we ever typed, and let
		# _box_pending's collapse loop see past the copies stacked on it.
		_pane_refuses "$pane" "$agent" && return 2
		if [[ -z $(_clear_pane_input "$pane") ]]; then
			residue=""
		fi
		# A dialog that replaced the box meanwhile reads as cleared.
		_pane_refuses "$pane" "$agent" && return 2
		typed=0
		_pane_type "$pane" "$keys" "$agent" || typed=$?
		# The first try typed it, so a tmux mode here is not "nothing was typed".
		(( typed < 2 )) || return 2
		(( typed == 0 )) || return 1
		# Hazard 2 applies to the retype exactly as it does to the first
		# send: without this gap every retry fires its Enter mid-paste, and
		# the retry loop is systematically less likely to land than the
		# attempt it is retrying.
		sleep 0.2
		_pane_enter "$pane" "$agent" || return $?
	done
	# The Enter above has had no time to land yet — wait before the verdict,
	# or a send that succeeded on the last retry gets reported as a failure.
	sleep 1
	left=$(_pane_input_line "$pane" 2>/dev/null)
	_box_pending "$left" "$text" "$residue" && return 2
	return 0
}

# ─── apex identity ──────────────────────────────────────────────────

# Manager session governing the current session (or itself if it is the manager).
_resolve_manager() {
	local s="${1:-$(_cur_session)}" role
	[[ -z $s ]] && return 1
	role=$(_sopt "$s" @apex_role)
	if [[ $role == manager ]]; then
		printf '%s' "$s"
		return 0
	fi
	local m
	m=$(_sopt "$s" @apex_session)
	[[ -n $m ]] && printf '%s' "$m" && return 0
	return 1
}

# _require_manager — the manager session every apex command's work belongs to,
# or a failure the caller MUST honour.
#
# The `_die` here cannot stop the caller on its own. Every callsite reads this
# through `manager=$(_require_manager)`, and a command substitution is a
# subshell: `exit 1` ends the subshell, the message reaches stderr, and the
# parent carries on with `manager=''` and a zero `$?`. That is how #67 happened
# — `spawn` printed "no apex manager", then went right on to create a tmux
# session and a worktree for an agent registered to nobody: absent from
# `status`, unreachable by `send`, invisible to `reap`, and still burning
# tokens in a worktree that later got pruned out from under it.
#
# So the contract is the callsite's: write `$(_require_manager) || exit 1`,
# never a bare `$(_require_manager)`. And declare the variable on its own line
# first — `local manager=$(_require_manager) || exit 1` satisfies the wording
# above and does nothing, because in zsh a declaration fused with its
# assignment reports `local`'s status, not the command substitution's:
#
#   f() { return 1 }
#   g() { local m; m=$(f) || print fired }   # fired
#   h() { local m=$(f)    || print fired }   # silent
#
# tests/apex-spawn-orphan.test.sh enforces both halves.
_require_manager() {
	local m
	m=$(_resolve_manager) || _die "no apex manager for this session. Run: tmux-apex.sh init"
	printf '%s' "$m"
}

# _cur_member — identity of whichever pane/session a hook or command is
# currently running in: the bare session name for a manager or an untracked
# pane, or "session:pane" for a pane registered as an apex member.
#
# A member whose session was renamed, or whose pane was moved, still has its state
# under the old key. This is where its own hooks and commands find out, and move
# it (_apex_member_current) instead of starting a second record. 1 when there is no
# session, or the record could not be moved to this pane yet (relink).
_cur_member() {
	local session pane key own
	session=$(_cur_session) || return 1
	[[ $(_sopt "$session" @apex_role) == manager ]] && { print -r -- "$session"; return 0; }
	pane="$TMUX_PANE"
	if [[ -n $pane ]] && [[ -n $(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null) ]]; then
		key="${session}:${pane}"
		own=$(tmux show-option -p -t "$pane" -qv @apex_member 2>/dev/null)
		[[ $own == "$key" ]] \
			|| key=$(_apex_member_current "$(tmux show-option -p -t "$pane" -qv @apex_session 2>/dev/null)" "$key" "$pane") \
			|| return 1
		print -r -- "$key"
		return 0
	fi
	print -r -- "$session"
}

# ─── facts about a member session ────────────────────────────────────

# _commits_ahead <worktree> <branch> [--ask-remote] — how many commits HEAD is
# ahead of the remote, or the empty string when that genuinely cannot be
# determined. Never 0 as a stand-in for "could not tell".
#
# The obvious `rev-list --count @{upstream}..HEAD` is right when it works and
# useless when it does not. In an apex worktree the upstream is *configured*
# but frequently has no local remote-tracking ref, because `remote.origin.fetch`
# is narrowed to `main` (the same condition behind #31):
#
#   fatal: upstream branch 'refs/heads/apex-…' not stored as a remote-tracking branch
#
# The old code swallowed that with `|| echo 0`, so the failing form of the check
# returned the passing value — the vacuous pass. 0 then meant any of "fully
# pushed", "unpushed but no tracking ref", or "never pushed at all", and a
# manager reading `commits_ahead=0` off a ping line concluded the first, went
# looking for work that had been "lost", and nearly reported it lost (issue #57).
# Report unknown as unknown instead, and let the callers render it.
#
# `HEAD --not --remotes` is not the fallback: under a narrow refspec no
# origin/<worker-branch> ref ever exists, so it calls every commit on every
# worker branch unpushed forever — the mirror-image lie, argued out at length in
# `_reap_risk`. So ask the remote, the way `_reap_risk` does. That is a network
# round trip per member, which is why it is opt-in: `status` is invoked
# deliberately and can pay for it, while the per-hook path behind
# `_record_status` and `pending` runs constantly and takes the honest `null`.
#
# GIT_TERMINAL_PROMPT=0 so a repo whose remote wants credentials fails fast
# rather than blocking `status` on a prompt nobody will ever see.
_commits_ahead() {
	local wt="$1" branch="$2" ask=false a n="" out="" rc=0 remote_sha=""
	# Declared here, not at the point of use: `local` in an inner block risks
	# re-declaring a name that already exists in scope, which zsh answers by
	# printing the old value to stdout — the leak behind issue #53, and this
	# function's stdout *is* its return value.
	local -a allrefs=() others=()
	for a in "${@[3,-1]}"; do
		[[ $a == --ask-remote ]] && ask=true
	done

	# Order matters, and it is the reverse of the obvious one. `@{upstream}`
	# either fails (no tracking ref — the #57 case) or succeeds against a
	# *local* ref that a narrowed `remote.origin.fetch` never updates. A
	# lingering `refs/remotes/origin/<branch>` therefore makes the cheap query
	# succeed with a number derived from an arbitrarily old ref: too high if the
	# branch has been pushed since, too low if it was force-pushed from
	# elsewhere. Preferring it because it answered first would spend the network
	# round trip and then throw the good answer away — the same quiet-wrong-
	# number failure as #57, reached by a different route.
	#
	# So under --ask-remote the remote wins outright, and `@{upstream}` is only
	# the fallback for when the remote could not be reached at all. Without
	# --ask-remote there is nothing else to consult, so the local ref stands.
	if [[ $ask == true && -n $branch ]]; then
		out=$(GIT_TERMINAL_PROMPT=0 git -C "$wt" ls-remote origin "refs/heads/${branch}" 2>/dev/null) && rc=0 || rc=$?
		if (( rc == 0 )); then
			remote_sha=$(printf '%s' "$out" | cut -f1)
			if [[ -z $remote_sha ]]; then
				# The remote has no such branch, so this branch's own commits
				# genuinely are unpushed. `--not --remotes` subtracts the shared
				# history the branch inherited: a plain `rev-list --count HEAD`
				# counts every commit already sitting on origin/main too, so a
				# worker that made one commit reports the age of the repository
				# — hundreds here. That is the same unactionable number this
				# function exists to stop reporting, merely inverted from
				# understating to wildly overstating.
				#
				# `--remotes` is safe *here* specifically, and the standing
				# argument against it does not apply: we have just confirmed via
				# the remote that this branch is absent there, so `--remotes` is
				# only being used to subtract shared history, never to decide
				# whether anything is pushed. (That decision is what it gets
				# wrong under a narrow refspec — issue #31.)
				#
				# It can still overcount slightly under that same narrow
				# refspec: a commit pushed to some *other* worker branch has no
				# local remote ref to be subtracted by. That residual is bounded
				# by the branch's own divergence and errs toward "look at this",
				# which is the safe direction; the whole-history figure was
				# neither bounded nor informative.
				#
				# One ref must be held out of the subtraction, though: a stale
				# `refs/remotes/origin/<branch>` for the branch being measured.
				# We have just established via the remote that this branch is
				# absent there, so that ref is known-wrong — and a plain
				# `--remotes` would use it to cancel out the branch's own
				# commits and report 0, the one value this whole function exists
				# to stop emitting. Reachable whenever a worktree holds an
				# `origin/<branch>` ref the remote no longer does: a default
				# refspec, or an explicit fetch before the remote branch was
				# deleted.
				#
				# The list is explicit rather than `--exclude=… --remotes`,
				# which silently has no effect after `--not` (checked on git
				# 2.55). Ref names cannot contain `*`, `?` or `[`, so the branch
				# name is safe as a zsh removal pattern.
				allrefs=("${(@f)$(git -C "$wt" for-each-ref --format='%(refname)' refs/remotes 2>/dev/null)}")
				others=(${${allrefs:#refs/remotes/origin/${branch}}:#})
				if (( ${#others} )); then
					n=$(git -C "$wt" rev-list --count HEAD --not "${others[@]}" 2>/dev/null) || n=""
				else
					# Nothing left to subtract means the only count available is
					# the whole reachable history — the unbounded figure. That
					# is not an answer, so say so.
					n=""
				fi
			elif git -C "$wt" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
				n=$(git -C "$wt" rev-list --count HEAD --not "$remote_sha" 2>/dev/null) || n=""
			else
				# The remote answered and its tip is not an object we have, so
				# the ranges are not comparable. That is unknown, and it
				# deliberately does *not* fall through to `@{upstream}`: any
				# tracking ref that could answer here is by construction behind
				# the remote, so the fallback's number would be precisely the
				# misleading one. Unreachable remote falls back;
				# answered-but-incomparable does not.
				return 0
			fi
			printf '%s' "$n"
			return 0
		fi
		# rc != 0: offline, no such remote, auth refused. Fall through.
	fi

	n=$(git -C "$wt" rev-list --count '@{upstream}..HEAD' 2>/dev/null) || n=""
	printf '%s' "$n"
}

# _member_facts <session> [--with-pane-input] — a JSON object of live,
# derived state.
#
# pane_input costs a capture-pane per member and only `status` displays it, so
# it is opt-in: `pending` runs on every agent hook and does not need it.
_member_facts() {
	local session="$1" wt branch pr_number pr_state pr_draft icons ahead dirty alive
	local want_pane_input=false want_remote=false a
	for a in "${@[2,-1]}"; do
		[[ $a == --with-pane-input ]] && want_pane_input=true
		[[ $a == --with-remote ]] && want_remote=true
	done
	alive=false
	{ _member_alive "$session" || _member_alive_elsewhere "${APEX_SESSION:-}" "$session" } && alive=true

	wt=$(apex_member_get "$APEX_SESSION" "$session" worktree 2>/dev/null)
	[[ -z $wt || ! -d $wt ]] && wt=""

	# Empty, not 0: an unset `ahead` means "not knowable" and reaches jq as
	# null. Everything that reads .commits_ahead must handle null (issue #57).
	branch=""; ahead=""; dirty=false
	if [[ -n $wt ]]; then
		branch=$(git -C "$wt" symbolic-ref -q HEAD 2>/dev/null)
		branch=${branch#refs/heads/}
		[[ -n $(git -C "$wt" status --porcelain 2>/dev/null) ]] && dirty=true
		if $want_remote; then
			ahead=$(_commits_ahead "$wt" "$branch" --ask-remote)
		else
			ahead=$(_commits_ahead "$wt" "$branch")
		fi
	fi

	pr_number=""; pr_state=""; icons=""; pr_draft=""
	if [[ -n $wt && -n $branch ]]; then
		local rec
		rec=$(pr_cache_read "$wt" "$branch" 2>/dev/null)
		if [[ -n $rec ]]; then
			pr_number=$(printf '%s' "$rec" | jq -r '.pr_number // ""')
			pr_state=$(printf '%s' "$rec"  | jq -r '.state // ""')
			pr_draft=$(printf '%s' "$rec"  | jq -r '.is_draft // ""')
			icons=$(printf '%s' "$rec"     | jq -r '.icons // ""')
		fi
	fi

	local exited=false pane="" at="$session"
	$alive && pane=$(_member_agent_pane "$APEX_SESSION" "$session")
	[[ -z $pane ]] || at=":$pane"
	$alive && _member_agent_exited "$APEX_SESSION" "$session" "$pane" && exited=true

	local pane_input=""
	if $want_pane_input && $alive && ! $exited; then
		local mpane
		mpane=$(_agent_pane "$at" 2>/dev/null)
		[[ -n $mpane ]] && pane_input=$(_pane_input_line "$mpane" 2>/dev/null)
	fi

	local working attention
	working=$(_sopt "$at" @agent_working)
	attention=$(_sopt "$at" @agent_needs_attention)

	# Why the member wants attention, not just that it does (issue #63).
	# Computed only for members actually in the state, so the extra
	# capture-pane costs nothing on a team that is working — and computed
	# live here rather than stored at notify time, because the dialog can
	# render a beat after the hook fires and a stale snapshot of this field
	# is worse than none.
	#
	# A pi member reports its dialog as a fact (DELTA_AGENT_EVENT, issue #87):
	# when one is recorded, that is the reason, and the pane is not read.
	#
	# Claude Code's hooks report prompts and idling (lib/claude-waiting.sh, issue
	# #111). That does not hang on the flag, which is set six seconds into a
	# prompt and cleared when the human looks at the session. It does hang on
	# the agent: once the pane is back at a shell, whatever asked is gone.
	local attn_reason="" attn_detail="" attn_pair="" apane="" cap="" onscreen=""
	# Nothing is working or waiting where no agent runs, whatever the flags say.
	$exited && working="" attention=""
	if $alive && ! $exited; then
		apane=$(_agent_pane "$at" 2>/dev/null)
		attn_pair=$(_claude_waiting "$APEX_SESSION" "$session" 2>/dev/null)
		if [[ -n $attn_pair ]] && ! _pane_is_agent "$apane"; then attn_pair=""; fi
	fi
	if [[ $attn_pair == (permission-notice|idle)$'\t'* ]]; then
		# What the pane can add: which prompt it is, or that the turn died, after
		# which Claude Code reports idling like after any other.
		cap=$(tmux capture-pane -p -t "$apane" 2>/dev/null) || cap=""
		onscreen=$(_attention_reason_of "$cap" 2>/dev/null)
		case "${attn_pair%%$'\t'*}:${onscreen%%$'\t'*}" in
			permission-notice:permission-prompt|idle:interrupted) attn_pair=$onscreen ;;
			permission-notice:*)
				attn_pair="permission-prompt	${attn_pair#*$'\t'}"
				_claude_input "$cap" && attn_pair="" ;;
		esac
	fi
	case $attn_pair in
		permission-prompt*) attention=1 ;;
		answered*)          attention="" working=1 attn_pair="" ;;
	esac
	# codex's approval dialog is read off the screen: its hook for it need not
	# reach this pane, and no hook says it has been answered.
	local agent_name=""
	agent_name=$(apex_member_get "$APEX_SESSION" "$session" agent 2>/dev/null)
	if [[ $agent_name == codex && -n $apane ]]; then
		local REPLY
		if _pane_codex_dialog "$apane"; then
			attention=1 working="" attn_pair="permission-prompt	$REPLY"
		elif [[ -n $attention ]]; then
			# A list in its output is not a dialog, which _attention_reason_of,
			# made for other agents' screens, could take it for.
			attn_pair=$(_pane_attention_reason "$apane" 2>/dev/null)
			[[ $attn_pair != permission-prompt* ]] || attn_pair="unknown	"
		fi
	fi
	if [[ -n $attention || -n $attn_pair ]] && $alive; then
		[[ -z $attn_pair && $(apex_member_get "$APEX_SESSION" "$session" agent 2>/dev/null) == pi ]] \
			&& attn_pair=$(apex_member_jq "$APEX_SESSION" "$session" -r '.dialog // empty
				| [.title // "", (if (.kind // "") != "" then "(\(.kind))" else empty end)]
				| "dialog\t" + (map(select(. != "")) | join(" "))')
		[[ -n $attn_pair ]] || attn_pair=$(_pane_attention_reason "$apane" 2>/dev/null)
		attn_reason=${attn_pair%%$'\t'*}
		attn_detail=${attn_pair#*$'\t'}
		[[ -z $attn_reason ]] && attn_reason=unknown
	fi

	jq -nc \
		--arg session "$session" --arg wt "$wt" --arg branch "$branch" \
		--arg pr "$pr_number" --arg pr_state "$pr_state" --arg pr_draft "$pr_draft" \
		--arg icons "$icons" --argjson ahead "${ahead:-null}" \
		--argjson dirty "$dirty" --argjson alive "$alive" --argjson exited "$exited" \
		--arg working "$working" --arg attention "$attention" \
		--arg attn_reason "$attn_reason" --arg attn_detail "$attn_detail" \
		--arg pane_input "$pane_input" \
		'{session:$session, alive:$alive, worktree:$wt, branch:$branch,
		  pane_input:$pane_input,
		  attention_reason:$attn_reason, attention_detail:$attn_detail,
		  pr_number:$pr, pr_state:$pr_state, pr_draft:$pr_draft, pr_icons:$icons,
		  commits_ahead:$ahead, dirty:$dirty,
		  agent: (if $exited or ($alive | not) then "exited"
		          elif $attention != "" then "needs-attention"
		          elif $working != "" then "working" else "idle" end)}'
}

# One-line human summary used in pings.
_facts_line() {
	printf '%s' "$1" | jq -r '
		[ (if .branch != "" then "branch=" + .branch else empty end),
		  (if .pr_number != "" then "pr=#" + .pr_number
		     + (if .pr_draft == "true" then "(draft)" else "" end)
		     + (if .pr_state != "" and .pr_state != "OPEN" then "(" + (.pr_state|ascii_downcase) + ")" else "" end)
		   else "pr=none" end),
		  (if .branch == "" then empty
		   elif .commits_ahead == null then "commits_ahead=unknown(unpushed?)"
		   else "commits_ahead=" + (.commits_ahead|tostring) end),
		  (if .dirty then "uncommitted-changes" else empty end),
		  (if .alive|not then "SESSION-DEAD"
		   elif .agent == "exited" then "AGENT-EXITED" else empty end)
		] | join(" ")'
}

# ─── merge authority ─────────────────────────────────────────────────

# _apex_interactive — is there a human at the other end of this run?
#
# Both ends have to be a terminal: init is also run from a Claude Code hook and
# from `relink`, where stdin is closed or a pipe, and a `read` there either
# returns instantly (looking like an answer nobody gave) or blocks a session
# start forever. APEX_ASSUME_NONINTERACTIVE is the escape hatch for tests and
# for anyone scripting init.
_apex_interactive() {
	[[ -z ${APEX_ASSUME_NONINTERACTIVE:-} ]] || return 1
	[[ -t 0 && -t 1 ]]
}

# _apex_grant_allowed — may *this* run hand out authority?
#
# The skill says the grant is the human's to give and that granting it to itself
# is the one move that empties it of meaning. That was only ever wording, and an
# agent with a shell can run `authority --grant` as easily as a human can, so the
# wording now has a mechanism behind it: a grant needs a terminal at both ends,
# which an agent invoking the script from a tool call does not have.
#
# It gates grants only. Revoking needs no ceremony — it moves toward the default,
# and anything that makes taking authority away harder than giving it is backwards.
#
# APEX_AUTHORITY_UNATTENDED_GRANT is the deliberate opt-out for provisioning
# scripts and config management, where the human's decision is in the script.
# Naming it in the refusal keeps the gate honest: it is a speed bump against an
# agent granting itself authority in passing, not a security boundary, and
# pretending otherwise would be the more dangerous claim.
_apex_grant_allowed() {
	_apex_interactive && return 0
	[[ -n ${APEX_AUTHORITY_UNATTENDED_GRANT:-} ]]
}

# _cmd_authority [--grant|--revoke] [--self-review yes|no] [--auto-reap yes|no]
#                [--ask] [--json]
#
# The read-back path the feature needs in order to be usable at all: an authority
# the agent cannot see is one it will forget it does not have. Keys on the repo
# rather than on a manager session, so a worker pane can check it too, and works
# from a linked worktree since every worktree shares the repo's origin.
_cmd_authority() {
	local want="" self="" reap="" ask=false as_json=false
	while (( $# )); do
		case "$1" in
			--grant)   want=yes; shift ;;
			--revoke)  want=no; shift ;;
			# --grant=WORD stays accepted so a script can pass a variable through
			# without branching on its value.
			--grant=*) want=$(apex_authority_normalise "${1#--grant=}" 2>/dev/null) \
				|| _die "authority: --grant takes yes|no (got '${1#--grant=}')"; shift ;;
			--self-review) _need_val authority --self-review $#
				self=$(apex_authority_normalise "$2" 2>/dev/null) \
					|| _die "authority: --self-review takes yes|no (got '$2')"; shift 2 ;;
			--self-review=*) self=$(apex_authority_normalise "${1#--self-review=}" 2>/dev/null) \
				|| _die "authority: --self-review takes yes|no (got '${1#--self-review=}')"; shift ;;
			--auto-reap) _need_val authority --auto-reap $#
				reap=$(apex_authority_normalise "$2" 2>/dev/null) \
					|| _die "authority: --auto-reap takes yes|no (got '$2')"; shift 2 ;;
			--auto-reap=*) reap=$(apex_authority_normalise "${1#--auto-reap=}" 2>/dev/null) \
				|| _die "authority: --auto-reap takes yes|no (got '${1#--auto-reap=}')"; shift ;;
			--grant-self-review)  self=yes; shift ;;
			--revoke-self-review) self=no; shift ;;
			--ask)     ask=true; shift ;;
			--json)    as_json=true; shift ;;
			*) _die "authority: unknown option '$1'" ;;
		esac
	done
	[[ -n $want || -n $self || -n $reap ]] && $ask \
		&& _die "authority: --ask cannot be combined with --grant/--revoke/--self-review/--auto-reap"

	local main rkey
	main=$(_main_tree) || true
	[[ -z $main ]] && _die "authority: not inside a git repository"
	rkey=$(apex_repo_key "$main") || _die "authority: cannot identify this repo"

	local session
	session=$(_cur_session 2>/dev/null) || session=""

	if [[ -n $want || -n $self || -n $reap ]]; then
		# Only grants are gated; any setting moving to `yes` is a grant.
		if [[ $want == yes || $self == yes || $reap == yes ]] && ! _apex_grant_allowed; then
			_die "authority: granting needs a terminal — the grant is the human's to give,\
 and granting it to yourself empties it of meaning. Run this from a shell\
 prompt, or set APEX_AUTHORITY_UNATTENDED_GRANT=1 if a provisioning script\
 is carrying the human's decision. Revoking works from anywhere."
		fi
		# `--self-review` on its own has nothing to attach to until the merge
		# question has been answered, and it must not answer it by implication.
		# Backfilling the merge axis from `apex_authority_get` did exactly that:
		# `get` returns `no` both for "the human declined" and for "nobody has
		# been asked", so `--self-review no` on a fresh repo stored `merge:false`
		# and flipped `apex_authority_answered` to true — turning a pending
		# question into a recorded decline that nobody gave. `init` then stops
		# asking and `doctor` says "declined" instead of "never answered". Nothing
		# gained authority, but a `no` nobody said is indistinguishable from one
		# they did, which is the whole failure this feature exists to avoid.
		if [[ -z $want ]] && ! apex_authority_answered "$rkey"; then
			_die "authority: ${${self:+--self-review}:---auto-reap} needs the merge question answered first —
 nobody has been asked about this repo, and ${${self:+--self-review}:---auto-reap} must not answer for
 them. Run 'authority --ask', or pass --grant/--revoke alongside it."
		fi
		# Caught here rather than left to `apex_authority_set`'s return code, which
		# surfaced a flat contradiction as "could not write <file>" — an I/O error
		# for what is a contradictory request.
		if [[ $self == yes && $want == no ]]; then
			_die "authority: --revoke and --self-review yes contradict each other —
 self-review authorises nothing without merge authority, and revoking merge
 clears it. Pick one."
		fi
		# `--self-review yes` alone is refused rather than silently upgrading the
		# merge axis: self-review is not a way to acquire merge authority.
		if [[ $self == yes && -z $want ]] && ! apex_authority_may_merge "$rkey"; then
			_die "authority: --self-review yes needs merge authority first (it authorises
 nothing on its own). Grant merging too, or pass --grant with it."
		fi
		# An unspecified merge axis keeps its stored answer, so `--self-review no`
		# does not revoke merging as a side effect. Safe to read with `get` now:
		# the guard above established that the answer on record is a real one.
		local wmerge="$want"
		if [[ -z $wmerge ]]; then
			wmerge=$(apex_authority_get "$rkey")
		fi
		local person=""
		! _apex_interactive || person=person
		apex_authority_set "$rkey" "$wmerge" "$session" "$main" "$self" "$reap" "" "$person" \
			|| _die "authority: could not write $(APEX_AUTHORITY_FILE)"
		[[ -n $session ]] && apex_event "$session" \
			"$(jq -nc --arg k "$rkey" --arg a "$wmerge" --arg s "$self" --arg r "$reap" \
				'{event:"merge-authority", repo_key:$k, merge:($a == "yes"),
				  self_review:$s, auto_reap:$r, source:"cli"}')"
	elif $ask; then
		_apex_interactive || _die "authority: --ask needs a terminal (use --grant or --revoke)"
		apex_confirm_ask "$rkey" "$session" "$main" "${CODING_AGENT:-$DELTA_DEFAULT_AGENT}" || true
	fi

	local ans sans rans answered=false confirmed=false
	rans=$(apex_authority_get "$rkey" auto_reap)
	apex_authority_confirmed "$rkey" && confirmed=true
	ans=$(apex_authority_get "$rkey")
	sans=$(apex_authority_get "$rkey" self_review)
	apex_authority_answered "$rkey" && answered=true

	if $as_json; then
		jq -nc --arg k "$rkey" --arg r "$main" --arg f "$(APEX_AUTHORITY_FILE)" \
			--argjson merge "$([[ $ans == yes ]] && print true || print false)" \
			--argjson self_review "$([[ $sans == yes ]] && print true || print false)" \
			--argjson answered "$answered" \
			--argjson auto_reap "$([[ $rans == yes ]] && print true || print false)" \
			--argjson confirmed "$confirmed" \
			'{repo:$r, repo_key:$k, merge:$merge, self_review:$self_review,
			  auto_reap:$auto_reap, answered:$answered, confirmed:$confirmed, file:$f}'
		return 0
	fi

	print -r -- "repo     : $main"
	print -r -- "repo key : $rkey"
	print "authority: $(apex_authority_describe "$ans" "$sans")"
	$answered || print "           (never answered for this repo — the default stands)"
	print "           $(apex_auto_reap_describe "$(apex_authority_reap_state "$rkey")" "$confirmed")"
	print "           $(apex_confirmed_describe "$confirmed")"
	print "change   : ${SELF##*/} authority --ask   (in a shell: every setting at once)"
	print "recorded : $(APEX_AUTHORITY_FILE)"
	if [[ $ans == yes ]]; then
		print "revoke   : ${SELF##*/} authority --revoke"
		if [[ $sans == yes ]]; then
			print "           ${SELF##*/} authority --self-review no   (keep merging, drop self-review)"
		else
			print "self-rev : ${SELF##*/} authority --self-review yes"
		fi
	else
		print "grant    : ${SELF##*/} authority --grant"
	fi
	return 0
}

# _apex_authority_repo <manager> — the repo a manager's authority is keyed on.
#
# Fails rather than falling back to $PWD. The fallback was wrong in the one
# direction that matters: `status`/`doctor` run from an unrelated repo that
# happens to be granted would report the manager as having authority it does not
# have, which is a fail-*open* answer inside a fail-closed feature. Callers
# render the failure as `unknown` and treat it as no authority.
_apex_authority_repo() {
	setopt localoptions no_err_return
	local manager="$1" repo=""
	[[ -n $manager ]] || return 1
	repo=$(jq -r '.repo // empty' "$(apex_file "$manager")" 2>/dev/null) || return 1
	[[ -n $repo && -d $repo ]] || return 1
	print -r -- "$repo"
}

# _apex_status_authority <manager> [axis] — `yes`/`no`/`unknown` for the
# manager's repo. Resolved from the manager's recorded repo, so `status` run
# inside a worker worktree still reports the manager's authority.
_apex_status_authority() {
	setopt localoptions no_err_return
	local manager="$1" axis="${2:-merge}" repo key
	repo=$(_apex_authority_repo "$manager") || { print -r -- unknown; return 0 }
	key=$(apex_repo_key "$repo" 2>/dev/null) || key=""
	[[ -n $key ]] || { print -r -- unknown; return 0 }
	apex_authority_get "$key" "$axis"
}

# _apex_status_confirmed <manager> — `true` or `false`.
_apex_status_confirmed() {
	setopt localoptions no_err_return
	local repo key
	repo=$(_apex_authority_repo "$1") && key=$(apex_repo_key "$repo" 2>/dev/null) \
		&& apex_authority_confirmed "$key" && { print true; return 0 }
	print false
}

# ─── init / stop ─────────────────────────────────────────────────────

_cmd_init() {
	local force=false grant="" raw="" saw_merge=false
	local selfgrant="" selfraw="" saw_self=false
	while (( $# )); do
		case "$1" in
			--force) force=true; shift ;;
			--merge) _need_val init --merge $#; raw="$2"; saw_merge=true; shift 2 ;;
			--merge=*) raw="${1#--merge=}"; saw_merge=true; shift ;;
			--self-review) _need_val init --self-review $#; selfraw="$2"; saw_self=true; shift 2 ;;
			--self-review=*) selfraw="${1#--self-review=}"; saw_self=true; shift ;;
			*) shift ;;
		esac
	done
	# Validated on the flag having been *seen*, not on its value being non-empty:
	# `--merge ''` is a mistake worth naming, and the old guard let it through to
	# be silently treated as "no flag given", i.e. as the default answer.
	if $saw_merge; then
		grant=$(apex_authority_normalise "$raw" 2>/dev/null) \
			|| _die "init: --merge takes yes|no (got '$raw')"
	fi
	if $saw_self; then
		selfgrant=$(apex_authority_normalise "$selfraw" 2>/dev/null) \
			|| _die "init: --self-review takes yes|no (got '$selfraw')"
		# Only reaches storage alongside an explicit --merge, so on its own it was
		# parsed, validated, and then silently dropped — and `--self-review no` on
		# a repo where self-review *is* granted read as a revocation that never
		# happened. Same bug as `--merge ''`, on the sibling flag, and the same
		# rule settles it: a flag that was seen either takes effect or is named as
		# an error. Named here rather than honoured, because standalone axis edits
		# are what `authority --self-review` is for, and doing them from `init`
		# would mean re-deriving the stored merge answer in a second place.
		$saw_merge || _die "init: --self-review needs --merge (change it on its own with
 '${SELF##*/} authority --self-review ${selfgrant}')"
		[[ $selfgrant == yes && $grant != yes ]] \
			&& _die "init: --self-review yes needs --merge yes (it authorises nothing alone)"
	fi
	if [[ $grant == yes || $selfgrant == yes ]] && ! _apex_grant_allowed; then
		_die "init: --merge yes needs a terminal, or APEX_AUTHORITY_UNATTENDED_GRANT=1
 if a provisioning script is carrying the human's decision. Merge authority is
 the human's to give; an init running from a hook is not the human."
	fi

	local session main other
	session=$(_cur_session) || _die "not inside tmux"
	main=$(_main_tree) || true
	[[ -z $main ]] && _die "not inside a git repository (run init from the repo you want to manage)"

	if [[ $force != true ]]; then
		for other in ${(f)"$(tmux list-sessions -F '#{session_name}' 2>/dev/null)"}; do
			[[ $other == "$session" ]] && continue
			[[ $(_sopt "$other" @apex_role) == manager ]] || continue
			[[ $(_sopt "$other" @apex_repo) == "$main" ]] || continue
			_die "session '$other' is already the apex manager for $main (use --force to take over)"
		done
	fi

	tmux set-option -t "$(delta_tmux_arg "$session")" @apex_role manager
	tmux set-option -t "$(delta_tmux_arg "$session")" @apex_repo "$(delta_tmux_arg "$main")"
	# When init is run by the manager agent itself, $TMUX_PANE is that agent's
	# pane — the most reliable way to learn where to deliver pings.
	[[ -n $TMUX_PANE ]] && tmux set-option -t "$(delta_tmux_arg "$session")" @agent_pane "$TMUX_PANE"

	apex_init_dirs "$session"
	# Which agent is managing, and which of its conversations: whatever
	# harness ran `init` (lib/agent-session.sh). The id is what later tells a
	# resumed manager from a cleared one; see _apex_manager_agent_gone.
	local mgr_agent mgr_session
	mgr_agent=$(delta_agent_self) || mgr_agent=""
	mgr_session=$(delta_agent_session_id "$mgr_agent") || mgr_session=""
	apex_write_atomic "$(apex_file "$session")" \
		"$(jq -nc --arg s "$session" --arg r "$main" --arg p "${TMUX_PANE:-}" \
			--arg ag "$mgr_agent" --arg a "$mgr_session" \
			--argjson t "$(date +%s)" \
			'{session:$s, repo:$r, agent_pane:$p, agent:$ag, agent_session:$a, created_at:$t}')"
	apex_event "$session" "$(jq -nc --arg s "$session" '{event:"manager-init", session:$s}')"

	# What apex may do unasked is a per-repo decision (issues #41, #138), and
	# nothing is granted until a person has answered. Asked here because init is
	# where one is most likely to be watching, but it must never *depend* on one:
	# init also runs from an agent's tool call, and a question that hangs it is
	# worse than none. So: an explicit --merge wins, an answered repo is left
	# alone, a terminal is asked right here, and anything else gets a popup on the
	# person's own client, which init does not wait for.
	local rkey rans rself rreap=unset confirmed=false asked=""
	rkey=$(apex_repo_key "$main") || rkey=""
	if [[ -n $rkey ]]; then
		if [[ -n $grant ]]; then
			apex_authority_set "$rkey" "$grant" "$session" "$main" "$selfgrant" \
				|| print -u2 "tmux-apex: warning — could not record the merge grant; it will be asked again"
			apex_event "$session" "$(jq -nc --arg k "$rkey" --arg a "$grant" --arg s "$selfgrant" \
				'{event:"merge-authority", repo_key:$k, merge:($a == "yes"),
				  self_review:$s, source:"flag"}')"
		elif apex_authority_pending "$rkey"; then
			if _apex_interactive; then
				apex_confirm_ask "$rkey" "$session" "$main" "${CODING_AGENT:-$DELTA_DEFAULT_AGENT}" only-pending || true
			elif [[ -z ${APEX_ASSUME_NONINTERACTIVE:-} ]]; then
				asked=$(apex_confirm_popup "$rkey" "$session" "$main" "${CODING_AGENT:-$DELTA_DEFAULT_AGENT}") || true
			fi
		fi
		rans=$(apex_authority_get "$rkey")
		rself=$(apex_authority_get "$rkey" self_review)
		rreap=$(apex_authority_reap_state "$rkey")
		apex_authority_confirmed "$rkey" && confirmed=true
	else
		rans=no
		rself=no
	fi

	tmux refresh-client -S 2>/dev/null
	print "Apex manager active."
	print -r -- "  session : $session"
	print -r -- "  repo    : $main"
	print "  pane    : ${TMUX_PANE:-<unknown>}"
	print -r -- "  state   : $(apex_dir "$session")"
	print "  authority: $(apex_authority_describe "$rans" "$rself")"
	print "             $(apex_auto_reap_describe "$rreap" "$confirmed")"
	print "             $(apex_confirmed_describe "$confirmed")"
	[[ -n $rkey ]] && print -r -- "  repo key : $rkey"
	if [[ -n $rkey && -z $grant ]] && apex_authority_pending "$rkey"; then
		[[ -z $asked ]] || print "  question : $asked"
		print "  (nobody has confirmed this repo's settings yet. Read the answer with"
		print "   ${SELF##*/} authority; in a shell, answer with ${SELF##*/} authority --ask)"
	fi

	# Hooks only fire on the manager's own turns; the watcher is what notices a
	# worker transition in between them. Started before the check below so that
	# doctor's report of it is accurate. See `watch`.
	_apex_watch_start "$session"

	# Loud on stderr if ping delivery isn't wired — a manager with no hooks
	# installed is silently blind to every worker transition. See `doctor`.
	APEX_REPO="$main" _cmd_doctor --quiet || true
}

_cmd_stop() {
	local session
	session=$(_cur_session) || _die "not inside tmux"
	[[ $(_sopt "$session" @apex_role) == manager ]] || _die "this session is not an apex manager"
	tmux set-option -u -t "$(delta_tmux_arg "$session")" @apex_role 2>/dev/null
	tmux set-option -u -t "$(delta_tmux_arg "$session")" @apex_repo 2>/dev/null
	_apex_watch_stop "$session" >/dev/null 2>&1 || true
	apex_event "$session" "$(jq -nc '{event:"manager-stop"}')"
	tmux refresh-client -S 2>/dev/null
	print -r -- "Apex mode off. Member sessions keep running; state kept at $(apex_dir "$session")"
}

# ─── relink (session-restart recovery) ───────────────────────────────

# relink — re-derive @apex_role/@apex_session/@apex_task/@apex_repo for the
# CURRENT session from durable state.
#
# Merge authority (issue #41) needs no re-deriving here, by construction: it is
# keyed on the repo and stored once at $APEX_ROOT/authority.json, and every
# reader resolves it on demand rather than caching it onto a tmux option. So a
# recreated session cannot silently revert to the ungranted default the way a
# lost @apex_role loses a manager — there is nothing session-shaped to lose.
#
# @-options are tmux session options: they never survive a killed-and-
# recreated session (a crash, `claude --continue` picking the session back
# up, the picker reusing a session name). Durable state under $APEX_ROOT
# does survive, but nothing used to re-attach the two — a resumed manager
# lost its pink robot pill and its ability to resolve itself via
# `_require_manager`, and a resumed worker stopped reporting status at all
# (agent-tmux-status.sh gates on @apex_session being set). Same fragility
# class as the manager-ping bug above, one layer down.
#
# Called unconditionally, for every session, at the top of
# scripts/apex-manager-notify.sh (itself wired to every session's own
# UserPromptSubmit/SessionStart hooks) — ahead of that script's `pending`
# call, since determining whether this session is even a manager is the
# whole point. No-op for a session that already has a role, or that matches
# no durable state at all — except for one thing it always does: a manager
# that already has its role still gets its watcher restarted, since relink is
# the one code path that reliably runs in a resumed manager (and on every one
# of its turns), and a watcher can die for reasons a session restart is not —
# a crash, an OOM kill, a stray `kill`. `_apex_watch_start` is a pidfile read
# and a `kill -0` when one is already running, so paying it per hook is fine.
# _apex_manager_expire <session> — drop a manager role whose agent is gone.
#
# Same effect as `stop`, minus the "not a manager" death and the human-facing
# print: used by relink when the pane's agent turns out to be a different
# context than the one that ran `init`. Writes manager-stop so the next relink
# reads the record as ended rather than re-deriving it for that other context.
# Unlike a human `stop` it is not final: its reason lets relink revive the role
# when the conversation that ran `init` comes back (issue #85: pi started on a
# fresh conversation, then /resume'd the manager's).
#
# shortcut: the role is down while the other conversation is in the pane, so
# the watcher is too. Fine for a restart; revisit if two agents share a pane.
_apex_manager_expire() {
	local session="$1"
	tmux set-option -u -t "$(delta_tmux_arg "$session")" @apex_role 2>/dev/null
	tmux set-option -u -t "$(delta_tmux_arg "$session")" @apex_repo 2>/dev/null
	_apex_watch_stop "$session" >/dev/null 2>&1 || true
	apex_event "$session" "$(jq -nc '{event:"manager-stop", reason:"agent-session-changed"}')"
	tmux refresh-client -S 2>/dev/null
}

# _apex_manager_agent_gone <session> <current-agent-session-id>
#
# The manager role is durable state keyed on a tmux *session name*, but apex
# mode itself only exists inside one agent conversation — the skill that ran
# `init`. Those two lifetimes came apart on /clear: the tmux session survives,
# the record survives, so relink kept re-asserting @apex_role (and with it the
# status-bar pill) onto an agent with no apex context loaded at all.
#
# The agent's own session id is what separates the two cases relink has to tell
# apart. `--continue`/`--resume` carries the same id forward, so a genuine
# resume still relinks — which is what relink was written for. /clear and a
# fresh start mint a new one, so the role expires.
#
# Returns 0 (gone) only when both ids are known and differ. Unknown means keep:
# a record written before this field existed adopts the agent it finds, so it
# starts telling the truth from the next /clear onward rather than expiring a
# manager that may well be live.
_apex_manager_agent_gone() {
	local session="$1" cur="$2" f stored
	[[ -z $cur ]] && return 1
	f=$(apex_file "$session")
	[[ -f $f ]] || return 1
	stored=$(jq -r '.agent_session // empty' "$f" 2>/dev/null)
	if [[ -z $stored ]]; then
		apex_write_atomic "$f" "$(jq -c --arg a "$cur" '.agent_session = $a' "$f" 2>/dev/null)" \
			2>/dev/null || true
		return 1
	fi
	[[ $stored == "$cur" ]] && return 1
	return 0
}

# _apex_manager_elsewhere <session> <pane> — is this a codex in another pane of the
# manager's session, with the manager's agent still in its own? Then that one is
# not gone (issue #125). Only for codex: the hooks of the others also deliver at
# points where they do not say which conversation they are in, so there a second
# agent in the session has to end the role, or it would take the events.
_apex_manager_elsewhere() {
	local own
	own=$(_sopt "$1" @agent_pane)
	[[ -n $2 && -n $own && $own != "$2" && $(delta_agent_self) == codex ]] || return 1
	[[ $(tmux display-message -p -t "$own" '#S' 2>/dev/null) == "$1" ]] && _pane_is_agent "$own"
}

# _apex_manager_adopt_pane <session> <pane> <agent-session-id> — point the
# manager's @agent_pane at the pane its agent is running in now.
#
# `init` is the only other writer, so a manager whose agent moved to a new pane
# — restarted in a fresh split, switched harness, the old pane closed — kept an
# @agent_pane naming a pane that no longer exists. The watcher then logs "no
# agent pane" every tick and never nudges, and pings surface only through the
# prompt hook, i.e. when the human types (seen with a pi manager in %130 still
# pointed at a dead %44).
#
# Only with a known conversation id: by the time relink calls this, a known id
# has already been checked against the one `init` recorded, so the caller is
# the manager's own conversation and not some other agent sharing its session.
# A member's pane is never adopted.
_apex_manager_adopt_pane() {
	local session="$1" pane="$2" agent="$3"
	[[ -n $pane && -n $agent ]] || return 0
	[[ -n $(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null) ]] && return 0
	[[ $(_sopt "$session" @agent_pane) == "$pane" ]] && return 0
	tmux set-option -t "$(delta_tmux_arg "$session")" @agent_pane "$pane" 2>/dev/null
	local f; f=$(apex_file "$session")
	[[ -f $f ]] && apex_write_atomic "$f" "$(jq -c --arg p "$pane" '.agent_pane = $p' "$f" 2>/dev/null)" \
		2>/dev/null || true
	apex_event "$session" "$(jq -nc --arg p "$pane" '{event:"manager-pane", agent_pane:$p}')"
}

# _apex_pane_release <pane> — stop a pane being a member, keeping the pane.
_apex_pane_release() {
	local opt
	for opt in @apex_role @apex_session @apex_task @apex_member @agent_present @agent_working @agent_needs_attention @agent_prompt; do
		tmux set-option -u -p -t "$1" "$opt" 2>/dev/null || true
	done
}

# _apex_nested_agent — is the agent running this itself run by an agent, such as
# a `claude -p` in a tool call?
_apex_nested_agent() {
	local pid
	pid=$(delta_agent_pid) || return 1
	delta_agent_self "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" >/dev/null
}

# _apex_member_back <manager> <member> <session-started> — the member's own
# agent is calling from its own pane, so it is not gone. One that has just
# started a conversation has nothing open either: an `attention` on record was
# an earlier agent's (issue #117). Only that status: codex also starts a
# "session" when it compacts, which is mid-turn. seq stays, so an event the
# manager has not seen is still reported, and one it has is not repeated.
_apex_member_back() {
	local manager="$1" member="$2" started="$3" had
	had=$(apex_member_jq "$manager" "$member" -r --argjson s "$started" \
		'if $s and .status == "attention" then "restarted" elif .gone then "back" else empty end')
	[[ -n $had ]] || return 0
	if [[ $had == back ]]; then
		# The watcher drops a death mark too, but cannot see an agent that was
		# started through a shell wrapper.
		apex_member_merge_existing "$manager" "$member" '{}' 'del(.gone, .gone_pinged)' || true
		return 0
	fi
	_apex_nested_agent && return 0
	apex_member_merge_existing "$manager" "$member" "{\"_now\":$(date +%s)}" '
		._now as $t | del(._now, .gone, .gone_pinged)
		| if .status == "attention"
		  then .relinked = {seq: (.seq // 0), was: .status, how: "restart"}
		     | .status = "idle" | .updated_at = $t | .claude = null | .dialog = null
		  else . end' || return 0
	local opt
	for opt in @agent_working @agent_needs_attention @agent_prompt; do
		tmux set-option -u -p -t "${member#*:}" "$opt" 2>/dev/null || true
	done
	tmux set-option -u -t "$(delta_tmux_arg "${member%%:*}")" @agent_needs_attention 2>/dev/null || true
	_refresh_agent_icons "${member%%:*}"
}

# Where the dead member went that had a key _apex_member_move gave to another.
typeset -gA _APEX_SET_ASIDE

# _apex_member_move <manager> <old> <new> [<json-object>] [<jq-filter>] — give a
# member another key, with everything that is kept under the old one: its record
# (merged with the object and run through the filter on the way), its inbox with
# its read position, and what the records of its pair say about it, a deferred
# relay and its timer included. The only way a key changes (issue #119): because
# its session was renamed or its pane moved (_apex_member_current), or because it
# has a new pane (relink, recover). 1 when there is no such member, or no longer, or
# when it could not be moved and is as it was.
#
# A new pane can have the old one's key, after a tmux server restart. Then there
# is nothing to move, but the rest holds: what was typed into the old pane is
# gone (pane_since, see _pair_defer_adjudicate), and so are the server's timers.
#
# A new pane can also have the key that *another* member had before the restart,
# dead and waiting to be recovered. Its record is the only way back to its work,
# so it is set aside under a key of its own, never overwritten.
#
# One move at a time, so that when both halves of a pair move together the second
# finds what the first wrote, and so that what was found under <new> is still what
# is set aside. Without the lock nothing moves (see apex_member_rekey). Only this
# takes the rekey lock, and always before an inbox's or a member's.
_apex_member_move() {
	setopt localoptions no_err_return
	local manager="$1" old="$2" new="$3" patch="${4:-}" filter="${5:-.}"
	local rekey="$(apex_dir "$manager")/.rekey.lock" locked aside p rc=1 taken=false
	# A rename is the one move that keeps the pane.
	[[ ${old%%:*} != "${new%%:*}" ]] || filter="($filter) | .pane_since = $(date +%s)"
	apex_lock_acquire "$rekey" && locked=1 || locked=0
	if (( ! locked )) && [[ $old != "$new" ]]; then
		_apex_move_timeout "$manager" "$old" "$rekey"
		return 1
	fi
	# One that was put back is no member to move or to set aside. When it cannot be
	# removed, the locks this needs cannot be had either.
	_apex_member_sweep "$manager" "$APEX_LOCK_WAIT"
	# Asked under the lock: the record under <new> may be this very member, moved
	# by another hook while this one waited.
	if _apex_member_at "$manager" "$old" && ! _apex_member_put_back "$manager" "$new"; then
		# One of the same registration is this very member, twice after a move that was
		# killed, and is replaced.
		[[ $old == "$new" ]] || ! _apex_registered "$manager" "$new" \
			|| _apex_same_registration "$manager" "$old" "$new" || taken=true
		if $taken; then
			aside="${new}-dead"
			while [[ -f $(apex_member_file "$manager" "$aside") ]]; do aside+=+; done
			if apex_member_rekey "$manager" "$new" "$aside"; then
				taken=false
				_apex_pair_rekey "$manager" "$new" "$aside"
				_APEX_SET_ASIDE[$new]=$aside
				for p in ${(f)"$(_member_panes "$manager" "$new")"}; do
					tmux set-option -p -t "$p" @apex_member "$aside"
				done
				apex_event "$manager" "$(jq -nc --arg s "$aside" --arg o "$new" \
					'{event:"member-set-aside", session:$s, previous_session:$o}')"
			fi
		fi
		# Not over a record that could not be set aside.
		if ! $taken; then
			apex_member_rekey "$manager" "$old" "$new" "$patch" "$filter"
			rc=$?
		fi
		if (( rc == 0 )); then
			_apex_pair_rekey "$manager" "$old" "$new"
			[[ $old == "$new" ]] || apex_event "$manager" "$(jq -nc --arg s "$new" --arg o "$old" \
				'{event:"member-moved", session:$s, previous_session:$o}')"
		fi
	fi
	(( ! locked )) || apex_lock_release "$rekey"
	return $rc
}

# _apex_pair_rekey <manager> <old> <new> — a member has moved from <old> to
# <new>: point every pair record that names the old key at the new one (issue
# #117). The records are searched, not the mover's `pair`, which is out of date
# if its partner moved first. For _apex_member_move, which holds the rekey lock.
#
# pair_defer_target stays, and is looked up when it is needed: see
# _pair_defer_adjudicate. The timer of a deferred relay was armed with its
# sender's key, so only a sender's move needs a new one. It comes first: once the
# record names the new key, the old timer leaves the relay to the new one
# (_cmd_pair_defer_check), and this can be killed in between. Two that both look
# do no harm.
_apex_pair_rekey() {
	local manager="$1" old="$2" new="$3" m
	local patch
	[[ $(apex_member_get "$manager" "$new" pair_defer_from 2>/dev/null) != "$old" ]] \
		|| [[ -z $(apex_member_get "$manager" "$new" pair_defer_target 2>/dev/null) ]] \
		|| _pair_defer_schedule "$manager" "$new"
	patch=$(jq -nc --arg o "$old" --arg n "$new" '{_old:$o, _new:$n}')
	for m in ${(f)"$(apex_members "$manager")"}; do
		jq -e --arg o "$old" '[.pair, .pair_defer_from, .pair_defer_pair] | index($o)' \
			"$(apex_member_file "$manager" "$m")" >/dev/null 2>&1 || continue
		apex_member_merge_existing "$manager" "$m" "$patch" '
			._old as $o | ._new as $n | del(._old, ._new)
			| with_entries(if (.key | IN("pair", "pair_defer_from", "pair_defer_pair"))
			                  and .value == $o then .value = $n else . end)' || true
	done
}

# Returns 3 when this conversation is not the one that manages the session, which
# keeps its manager all the same: events are not for it.
_cmd_relink() {
	local session pane agent="" started=false
	while (( $# )); do
		case "$1" in
			--session-start) started=true; shift ;;
			--agent-session) agent="${2:-}"; shift 2 ;;
			*) shift ;;
		esac
	done
	[[ -z $agent ]] && { agent=$(delta_agent_session_id) || agent=""; }
	session=$(_cur_session) || return 0
	pane="$TMUX_PANE"

	# The most recent manager-init/manager-stop for this session's own state
	# directory, as "manager-init", "manager-stop", or
	# "manager-stop:<reason>" for one relink wrote itself.
	local last="" repo="" stored=""
	if [[ -d "$(apex_dir "$session")" ]]; then
		last=$(jq -rs '[.[] | select(.event=="manager-init" or .event=="manager-stop")] | last
			| if . == null then "" elif .event == "manager-stop" and .reason then "\(.event):\(.reason)" else .event end' \
			"$(apex_events_file "$session")" 2>/dev/null)
		repo=$(jq -r '.repo // empty' "$(apex_file "$session")" 2>/dev/null)
		stored=$(jq -r '.agent_session // empty' "$(apex_file "$session")" 2>/dev/null)
	fi

	# Before anything is re-derived: has the agent that owns this manager role
	# been replaced? Checked ahead of the already-linked return below, because
	# /clear leaves @apex_role set and that return would otherwise never look.
	# Only a live role can expire: once it has ended, every later relink from
	# the other conversation used to log another manager-stop, and after a human
	# `stop` that would have turned it into a revivable one.
	if [[ $last == manager-init ]] && _apex_manager_agent_gone "$session" "$agent"; then
		_apex_manager_elsewhere "$session" "$pane" && return 3
		_apex_manager_expire "$session"
		return 0
	fi

	if [[ $(_sopt "$session" @apex_role) == manager ]]; then
		# Already linked — but the watcher may not be (see the header above),
		# and the agent may have moved panes.
		_apex_manager_adopt_pane "$session" "$pane" "$agent"
		_apex_watch_start "$session"
		return 0
	fi
	local -a matches=()
	local of=""
	if [[ -n $pane ]] && [[ -n $(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null) ]]; then
		# Member already linked, unless the record could not be moved here (below).
		local member
		of=$(tmux show-option -p -t "$pane" -qv @apex_session 2>/dev/null)
		[[ -n $of ]] || return 0
		if member=$(_cur_member); then
			_apex_member_back "$of" "$member" $started
			return 0
		fi
		# Surer than the search below, which needs the folder and the conversation.
		member=$(apex_member_key "$of" "$(tmux show-option -p -t "$pane" -qv @apex_member 2>/dev/null)")
		matches=("$(apex_member_file "$of" "$member")")
	fi

	# Manager? Only if the most recent manager-init/manager-stop event for
	# this session's own state directory is an init — otherwise the human
	# deliberately ran `stop` on it, and resuming the session (e.g.
	# `--continue`) must not silently undo that. The one stop that is undone is
	# relink's own expiry, and only by the conversation that ran `init`.
	# Also cross-check the repo a reused session name could otherwise
	# resurrect the wrong manager.
	if [[ -d "$(apex_dir "$session")" ]]; then
		if [[ ( $last == manager-init ||
		        ( $last == manager-stop:agent-session-changed && -n $agent && $agent == "$stored" ) ) &&
		      ( -z $repo || $repo == "$(_main_tree "$PWD")" ) ]]; then
			tmux set-option -t "$(delta_tmux_arg "$session")" @apex_role manager
			[[ -n $repo ]] && tmux set-option -t "$(delta_tmux_arg "$session")" @apex_repo "$(delta_tmux_arg "$repo")"
			# A revived role is live again, so a later /clear can expire it.
			[[ $last == manager-init ]] ||
				apex_event "$session" "$(jq -nc --arg s "$session" '{event:"manager-init", session:$s, reason:"agent-session-resumed"}')"
			tmux refresh-client -S 2>/dev/null
			_apex_manager_adopt_pane "$session" "$pane" "$agent"
			_apex_watch_start "$session"
			return 0
		fi
	fi

	# Worker/reviewer/monitor? Relink runs inside the member's own pane
	# (triggered by that pane's own hooks), so $TMUX_PANE is exactly the pane
	# needing to be re-linked — but after a session is destroyed and
	# recreated, old pane ids are gone, so a durable record's old
	# "session:oldpane" key can't be found by exact match. Match by
	# session-name prefix instead, and only act when unambiguous: of more than
	# one member previously registered for this session, only the one whose
	# conversation this is. Otherwise it is left for manual recovery (respawn).
	[[ -z $pane ]] && return 0
	local f wt old_key
	(( ${#matches} )) || for f in "$APEX_ROOT"/*/members/"${session}:"*.json(N); do
		wt=$(jq -r '.worktree // empty' "$f" 2>/dev/null)
		# Compare resolved paths: the recorded worktree and $PWD can be the same
		# directory spelled differently (symlinked /tmp, doubled slashes).
		[[ -n $wt && ${wt:A} != ${PWD:A} ]] && continue
		matches+=("$f")
	done
	# Every record counts here, live or not: leaving some out first would make
	# a worker and its reviewer look like one member.
	if (( ${#matches} > 1 )); then
		local -a own=()
		for f in $matches; do
			[[ -n $agent && $(jq -r '.agent_session_id // empty' "$f" 2>/dev/null) == "$agent" ]] \
				&& own+=("$f")
		done
		matches=($own)
	fi
	(( ${#matches} == 1 )) || return 0

	f="${matches[1]}"
	local manager role issue review_pr task new_key
	local -a rec
	manager="${f:h:h:t}"
	# Another hook of this pane may be relinking it just now, and then the file is
	# gone from here. That one does the rest.
	[[ -e $f ]] || return 0
	# A record whose own pane still runs its agent is not looking for one: this
	# is some other pane, such as the shell `recover` left behind.
	old_key="${f:t:r}"
	if [[ ${old_key#*:} != "$pane" ]] && _member_alive "$old_key" \
		&& [[ -n $(tmux show-option -p -t "${old_key#*:}" -qv @apex_role 2>/dev/null) ]] \
		&& ! _member_agent_exited "$manager" "$old_key" "${old_key#*:}"; then
		# Another pane that wanted it was first.
		[[ -z $of ]] || _apex_pane_release "$pane"
		return 0
	fi
	# Read once. jq reads the file itself: a here-string goes through a temp file,
	# and zsh does not fail when that cannot be written, which gave the pane an
	# empty role (issue #153).
	rec=("${(@f)$(jq -r '.role // "worker", .issue // "", .review_pr // ""' "$f" 2>/dev/null)}")
	if [[ -z ${rec[1]} ]]; then
		[[ -e $f ]] || return 0
		# No role to give, but the pane still says whose it is, so that `recover`
		# and `reap` do not take the member for dead (_member_alive_elsewhere).
		tmux set-option -p -t "$pane" @apex_member "$old_key"
		tmux set-option -p -t "$pane" @apex_session "$(delta_tmux_arg "$manager")"
		print -ru2 -- "tmux-apex: relink: could not read $f, so this pane was not linked to it"
		return 1
	fi
	role=${rec[1]} issue=${rec[2]:-} review_pr=${rec[3]:-}
	# One task per member. Concatenating both when a corrupted record carries
	# both is how "issue:12pr:34" got onto a live pane's @apex_task (issue #18);
	# the record is already wrong at that point, so pick one and stay legible.
	if [[ -n $review_pr ]]; then
		task="pr:$review_pr"
	elif [[ -n $issue ]]; then
		task="issue:$issue"
	else
		task=""
	fi

	new_key="${session}:${pane}"
	apex_member_claim "$manager" "$new_key"
	# The key first: from @apex_session on, the pane is asked whose it is. The one
	# its record has until it is moved (_apex_pane_member), and from then on the note
	# there leads here.
	tmux set-option -p -t "$pane" @apex_member "$old_key"
	tmux set-option -p -t "$pane" @apex_session "$(delta_tmux_arg "$manager")"
	tmux set-option -p -t "$pane" @apex_role "$role"
	[[ -n $task ]] && tmux set-option -p -t "$pane" @apex_task "$task"

	# The pane had no role, so the agent that raised a prompt on record is gone.
	# SessionStart drops it too, but may have run before the role was back.
	# The new pane is idle, so a member recorded as waiting or working is too.
	# seq stays: an event the manager has not seen is still reported, and one it
	# has is not repeated.
	_apex_member_move "$manager" "$old_key" "$new_key" \
		"{\"claude\":null,\"dialog\":null,\"_now\":$(date +%s)}" '
		._now as $t | del(._now, .gone, .gone_pinged, .reaping)
		| if .status == "attention" or .status == "working"
		  then .relinked = {seq: (.seq // 0), was: .status} | .status = "idle" | .updated_at = $t
		  else . end' || true
	# Not moved, by another hook of this pane either: no room, or a lock that could
	# not be had. The pane stays marked, so that nothing takes the member for dead
	# (_member_alive_elsewhere), and its next hook or `check` comes back here.
	[[ $(apex_member_key "$manager" "$old_key") == "$new_key" ]] || return 0
	tmux set-option -p -t "$pane" @apex_member "$new_key"
	# One left behind with its agent gone is no longer the member. Without a role it
	# never was: the id is someone else's now.
	[[ $old_key != $new_key ]] && _member_alive "$old_key" \
		&& [[ -n $(tmux show-option -p -t "${old_key#*:}" -qv @apex_role 2>/dev/null) ]] \
		&& _apex_pane_release "${old_key#*:}"

	_refresh_agent_icons "$session"
	tmux refresh-client -S 2>/dev/null
}

# ─── spawn ──────────────────────────────────────────────────────────

# ─── autonomous-mode / permission-mode reconciliation (issue #43) ─────
#
# `spawn` carries two independent knobs that used to be set from different
# places and compared nowhere: `--mode` (autonomous|interactive, defaulting to
# autonomous) and the permission mode / agent flags (`--agent-flags`, or a named
# `--profile`'s `agent_flags`). `--mode autonomous` hands the agent a managed
# prompt telling it to work to completion unattended, while `acceptEdits` — the
# value three shipped profiles use — pauses for approval on every shell command.
# The pair is a contradiction: the worker stalls on its first `git` call and no
# one is watching. Reconcile (or refuse) it where it is created, so a new
# profile or a hand-rolled --agent-flags string cannot reintroduce it.
#
# Note the ceiling on what any of this can promise: claude's own safety
# classifier gates dangerous operations regardless of permission mode, so even
# `bypassPermissions` can sit on a modal prompt. Making a blocked worker
# *visible* is issue #63; this guard only removes the guaranteed-to-block
# combinations.

# _perm_unattended <perm> [agent] — can a run with these agent flags proceed
# without a human at the keyboard?
#   0 = yes, 1 = no (it will prompt), 2 = unknown (agent-native argv we can't judge)
_perm_unattended() {
	local perm="$1" agent="${2:-$DELTA_DEFAULT_AGENT}"

	# Flags are classified per agent, never universally: a marker one agent
	# treats as "skip every gate" is an unknown argument to another, and the
	# agent that rejects it falls back to prompting — the very stall this guard
	# exists to prevent. Only flags this repo documents (README's agent-flags
	# table) are classified at all; everything else is "unknown", not a guess.
	if [[ ${agent:t} == claude ]]; then
		[[ " $perm " == *" --dangerously-skip-permissions "* ]] && return 0
		if [[ $perm == -* ]]; then
			# argv form: only a --permission-mode token is classifiable.
			[[ $perm != *--permission-mode[\ =]* ]] && return 2
			perm="${${perm##*--permission-mode[ =]}%% *}"
		fi
		case "$perm" in
			bypassPermissions)              return 0 ;;
			# Empty means "claude's default", which prompts for every tool use.
			""|default|acceptEdits|plan)    return 1 ;;
			*)                              return 2 ;;
		esac
	fi

	# Non-claude adapters take agent-native argv. Only the flags whose meaning
	# this repo actually documents (README's agent-flags table) are classified;
	# anything else is "unknown" rather than a guess.
	case "${agent:t}" in
		codex)
			[[ " $perm " == *" --dangerously-bypass-approvals-and-sandbox "* ]] && return 0
			[[ " $perm " == *" --ask-for-approval never "* ]] && return 0
			[[ " $perm " == *" -a never "* ]] && return 0
			# on-request/untrusted are documented as asking a human.
			[[ " $perm " == *" --ask-for-approval "* ]] && return 1 ;;
		opencode)
			[[ " $perm " == *" --auto "* ]] && return 0 ;;
	esac
	return 2
}

# _spawn_check_mode <mode> <perm> <agent> <perm_from_profile> — refuse or flag
# the contradiction. Prints a warning for the unknown case; dies for the
# known-bad one. Callers pass the *resolved* values, i.e. after --profile has
# been merged, plus the profile name only when the profile is where `perm`
# actually came from: an explicit --agent-flags wins that merge field-by-field,
# so attributing its value to the named profile would send the caller to edit
# the wrong knob.
_spawn_check_mode() {
	local mode="$1" perm="$2" agent="${3:-$DELTA_DEFAULT_AGENT}" profile="$4"
	local shown="${perm:-<agent default>}"
	local src="--agent-flags ${perm}"
	[[ -z $perm ]] && src="no --agent-flags"
	[[ -n $profile ]] && src="profile '${profile}' (agent_flags=${shown})"

	[[ $mode == autonomous || $mode == interactive ]] || \
		_die "spawn: --mode must be 'autonomous' or 'interactive', got '${mode}'"

	[[ $mode == autonomous ]] || return 0

	_perm_unattended "$perm" "$agent"
	case $? in
		0) return 0 ;;
		2) print -u2 "tmux-apex: spawn: --mode autonomous with ${src} for agent '${agent:t}' — cannot verify these flags run unattended; the worker may stall on an approval prompt (see issue #63)"
		   return 0 ;;
	esac

	_die "spawn: --mode autonomous conflicts with permission mode '${shown}' (from ${src}).
  An autonomous worker is told to work to completion with no human watching, but
  '${shown}' pauses for approval on shell commands — it would stall on its first
  git call. Pick one:
    --agent-flags bypassPermissions   run it unattended (overrides the profile)
    --mode interactive                keep the approval prompts and watch it yourself
  Even bypassPermissions can still block on claude's safety classifier; see issue #63."
}


_cmd_spawn() {
	local issue="" review_pr="" role="worker" model="" perm="" mode="autonomous"
	local switch="no-switch" agent="" profile="" perm_profile=""

	while (( $# )); do
		case "$1" in
			--issue)      _need_val spawn "$1" $#; issue="$2"; shift 2 ;;
			--review-pr)  _need_val spawn "$1" $#; review_pr="$2"; shift 2 ;;
			--role)       _need_val spawn "$1" $#; role="$2"; shift 2 ;;
			--agent)      _need_val spawn "$1" $#; agent="$2"; shift 2 ;;
			--model)      _need_val spawn "$1" $#; model="$2"; shift 2 ;;
			--profile)    _need_val spawn "$1" $#; profile="$2"; shift 2 ;;
			# --agent-flags is the accurate name: only claude calls this a
			# "permission mode". Both spellings feed the same slot.
			--mode)       _need_val spawn "$1" $#; mode="$2"; shift 2 ;;
			--permission-mode|--agent-flags)
			              _need_val spawn "$1" $#; perm="$2"; shift 2 ;;
			--switch)     switch="switch"; shift ;;
			*) _die "spawn: unknown argument '$1'" ;;
		esac
	done

	[[ -n $issue || -n $review_pr ]] || _die "spawn: need --issue N or --review-pr N"
	[[ -n $issue && -n $review_pr ]] && _die "spawn: --issue and --review-pr are mutually exclusive"

	# A named profile fills in whichever of agent/model/agent-flags the caller
	# didn't already set explicitly — explicit flags always win field-by-field.
	# Must run before the bare-token-vs-non-claude-agent guard below, since a
	# profile can supply the very agent/perm values that guard inspects.
	if [[ -n $profile ]]; then
		local pjson rc
		pjson=$(apex_profile_resolve "$profile"); rc=$?
		case $rc in
			0) ;;
			1) _die "spawn: profile file missing: $(apex_profiles_repo_file)" ;;
			2) _die "spawn: malformed JSON in $(apex_profiles_repo_file)" ;;
			3) _die "spawn: malformed JSON in $(apex_profiles_user_file)" ;;
			*) _die "spawn: unknown profile '$profile' (see 'tmux-apex.sh profiles')" ;;
		esac
		# A pipe, not a here-string, which can come up empty (issue #153). And -e,
		# so that a jq that got nothing to read is not a profile without the field.
		local unread="spawn: could not read profile '$profile'; nothing was spawned"
		[[ -n $agent ]] || agent=$(print -r -- "$pjson" | jq -er '.agent // ""') || _die "$unread"
		[[ -n $model ]] || model=$(print -r -- "$pjson" | jq -er '.model // ""') || _die "$unread"
		# perm_profile records whether the profile is what supplied `perm`, so
		# the mode/permission-mode refusal below can name the knob the caller
		# would actually have to change.
		if [[ -z $perm ]]; then
			perm=$(print -r -- "$pjson" | jq -er '.agent_flags // ""') || _die "$unread"
			perm_profile="$profile"
		fi
	fi

	# Resolve the agent now rather than leaving it to the pane: the guards below
	# classify flags per agent, so they must judge the agent that will actually
	# launch, and pinning CODING_AGENT on the session makes sure it is that one.
	[[ -z $agent ]] && agent="${CODING_AGENT:-$DELTA_DEFAULT_AGENT}"

	# Only the claude adapter accepts a bare token here (it prepends
	# --permission-mode). Every other agent gets the value as verbatim argv, so a
	# bare token would arrive as a stray positional and silently derail the
	# spawn. Refuse it loudly instead.
	if [[ -n $perm && $perm != -* && ${agent:t} != claude ]]; then
		_die "spawn: --agent-flags for '${agent}' must be agent-native argv (e.g. --approve, --full-auto), not the claude token '${perm}'"
	fi

	_spawn_check_mode "$mode" "$perm" "$agent" "$perm_profile"

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	local -a envs=(
		"CODING_AGENT_ROLE=${role}"
		"CODING_AGENT_APEX_SESSION=${manager}"
		"CODING_AGENT=${agent}"
	)
	[[ -n $model ]] && envs+=("CODING_AGENT_MODEL=${model}")
	[[ -n $perm  ]] && envs+=("CODING_AGENT_PERMISSION_MODE=${perm}")

	local out
	if [[ -n $issue ]]; then
		out=$("${SCRIPTS}/tmux-picker.sh" --spawn-issue "$issue" "$mode" "$switch" "${envs[@]}") || _die "spawn failed"
	else
		local found branch
		found=$(gh pr view "$review_pr" --json number,isCrossRepository,headRefName \
			--jq '"\(.number)\t\(.isCrossRepository)\t\(.headRefName)"' 2>/dev/null)
		branch=${found#*$'\t'*$'\t'}
		[[ -z $branch ]] && _die "spawn: could not resolve branch for PR #$review_pr"
		# Its branch is not one of this repo: the worktree would hold other code.
		[[ $found != *$'\ttrue\t'* ]] \
			|| _die "spawn: PR #$review_pr is from a fork, so there is no branch of this repository to review it in. That is not supported yet."
		# With the number, as a branch of digits would pass for one.
		out=$("${SCRIPTS}/tmux-picker.sh" --spawn-pr-review "$branch" "$switch" "CODING_AGENT_PR=${found%%$'\t'*}" "${envs[@]}") || _die "spawn failed"
	fi

	local line session worktree
	line=$(printf '%s\n' "$out" | awk -F'\t' '$1=="apex-session"' | tail -1)
	[[ -z $line ]] && { print -r -- "$out"; _die "spawn: picker did not report a session"; }
	session=$(printf '%s' "$line" | cut -f2)
	worktree=$(printf '%s' "$line" | cut -f3)

	# Member registration (pane-scoped @apex_role/@apex_task/@apex_session +
	# apex_member_merge) is no longer done here: the picker only knows a
	# session name at this point, not the agent's actual pane id (the first
	# agent pane in a fresh session is created asynchronously, inside that
	# session, by tmux-dev-layout.sh). Registration happens wherever the
	# pane is actually created — see tmux-apex.sh's `_register-member` and
	# its callers (tmux-dev-layout.sh for a fresh session, tmux-picker.sh's
	# _add_agent_pane for an extra pane in an already apex-tracked session,
	# which registers synchronously and so already reports a full
	# "session:pane" member id in $session here).
	apex_event "$manager" "$(jq -nc --arg s "$session" --arg role "$role" \
		--arg issue "$issue" --arg pr "$review_pr" \
		'{event:"spawn", session:$s, role:$role, issue:$issue, review_pr:$pr}')"

	print -r -- "Spawned ${role}: $session"
	print -r -- "  worktree : $worktree"
	print "  task     : ${issue:+issue #$issue}${review_pr:+PR #$review_pr}"
	print "  profile  : ${profile:-<none>}"
	print "  model    : ${model:-<default>}   permission-mode: ${perm:-<default>}"
	print "  mode     : ${mode}"
}

# ─── register-member (called from wherever an agent pane is actually
#     created — tmux-dev-layout.sh for the first pane in a fresh session,
#     tmux-picker.sh's _add_agent_pane for an extra pane in an existing one)
#
# _register-member <pane_id> <manager> <role> <task> <worktree> [model] [perm] [mode] [agent] [profile] [issue] [pr] [agent_session_id]
_cmd_register_member() {
	local pane_id="$1" manager="$2" role="$3" task="$4" worktree="$5"
	local model="$6" perm="$7" mode="$8" agent="${9:-$DELTA_DEFAULT_AGENT}" profile="${10}"
	local issue="${11}" pr="${12}" agent_session="${13}"
	[[ -z $pane_id || -z $manager ]] && _die "_register-member: need <pane_id> <manager>"

	local session member
	session=$(tmux display-message -p -t "$pane_id" '#S' 2>/dev/null)
	[[ -z $session ]] && _die "_register-member: pane '$pane_id' not found"
	member="${session}:${pane_id}"

	apex_member_claim "$manager" "$member"
	# The key first: from @apex_session on, the pane is asked whose it is.
	tmux set-option -p -t "$pane_id" @apex_member "$member"
	tmux set-option -p -t "$pane_id" @apex_role "${role:-worker}"
	tmux set-option -p -t "$pane_id" @apex_session "$(delta_tmux_arg "$manager")"
	[[ -n $task ]] && tmux set-option -p -t "$pane_id" @apex_task "$task"

	# Pane ids are recycled: a restarted tmux server hands out %0, %1, … again,
	# so a durable member file for "<session>:<pane>" can be a *different*
	# member's record from before the restart. Merging a new registration onto it
	# is what produced the corrupted member reported in issue #18 — role reading
	# `monitor` while `issue` still named the old worker's task, and a task
	# string of "issue:Npr:M". Registration is the birth of a member, so when the
	# record already on that key describes another task, replace it rather than
	# merge into it.
	local stale
	stale=$(apex_member_file "$manager" "$member")
	if [[ -f $stale ]]; then
		local old_issue old_pr
		old_issue=$(jq -r '.issue // ""' "$stale" 2>/dev/null)
		old_pr=$(jq -r '.review_pr // ""' "$stale" 2>/dev/null)
		if [[ $old_issue != "$issue" || $old_pr != "$pr" ]]; then
			print -ru2 -- "tmux-apex: _register-member: replacing a stale record on $member"
			print -u2 "  (was issue='${old_issue}' pr='${old_pr}', now issue='${issue}' pr='${pr}')"
			print -u2 "  — recycled pane id after a tmux restart; see issue #18"
			# Both real callers redirect this to /dev/null (tmux-picker.sh's
			# _add_agent_pane, tmux-dev-layout.sh), so stderr alone means the
			# diagnostic is only ever visible from the test harness. Record it
			# where `status` and the event log can still show it.
			apex_event "$manager" "$(jq -nc --arg s "$member" \
				--arg oi "$old_issue" --arg op "$old_pr" \
				--arg ni "$issue" --arg np "$pr" \
				'{event:"stale-record-replaced", session:$s,
				  was:{issue:$oi, review_pr:$op}, now:{issue:$ni, review_pr:$np}}')"
			apex_member_remove "$manager" "$member"
		fi
	else
		# An inbox an earlier member left here is not for this one.
		apex_member_remove "$manager" "$member"
	fi

	# `agent` is recorded durably (not just as the transient CODING_AGENT env var
	# used to pick an adapter at layout time) so `send` can later tell which
	# agents have a native session-message API — see _send_native.
	#
	# agent_session_id is written unconditionally, empty included. Registration
	# is the birth of a member, so there is nothing legitimate to inherit: a
	# record already sitting on this key belongs to a pane id the tmux server
	# recycled, and merging its conversation id through would point a brand-new
	# agent at a dead agent's conversation — the same class of bug as the stale
	# record above. Writing empty is also how `recover` clears an id it could
	# not resume; _record_agent_session then re-resolves it on the next turn.
	# `claude` likewise: a prompt on record was another agent's. And what was noted
	# about a seq says nothing now that seq starts over (`recover`).
	apex_member_create "$manager" "$member" "$(jq -nc \
		--arg role "${role:-worker}" --arg wt "$worktree" --arg model "$model" \
		--arg perm "$perm" --arg mode "$mode" --arg agent "$agent" \
		--arg profile "$profile" --arg issue "$issue" --arg pr "$pr" \
		--arg sid "$agent_session" \
		--argjson t "$(date +%s)" \
		'{role:$role, worktree:$wt, model:$model, permission_mode:$perm,
		  mode:$mode, agent:$agent, profile:$profile, issue:$issue, review_pr:$pr,
		  status:"starting", seq:0, pinged_seq:-1,
		  spawned_at:$t, updated_at:$t}
		 + {agent_session_id:$sid, claude:null}')" \
		'del(.gone, .gone_pinged, .reaping, .pair_done_seq, .relinked, .dialog,
		     .settled_seq, .attention_escalated_seq)'

	apex_event "$manager" "$(jq -nc --arg s "$member" --arg role "${role:-worker}" \
		--arg issue "$issue" --arg pr "$pr" \
		'{event:"register", session:$s, role:$role, issue:$issue, review_pr:$pr}')"

	_refresh_agent_icons "$session"
	tmux refresh-client -S 2>/dev/null
}

# ─── native message delivery ──────────────────────────────────────────

# _codex_thread_for <worktree> — newest codex session id whose recorded cwd
# matches <worktree>, or nothing if none found. Codex writes a session_meta
# record as the first line of every rollout file under
# $CODEX_HOME/sessions/**, including the cwd it started in — durable state
# that already exists for free, no capture-at-spawn plumbing needed.
_codex_thread_for() {
	local wt="$1" home f
	[[ -z $wt ]] && return 1
	home="${CODEX_HOME:-$HOME/.codex}"
	for f in "$home"/sessions/*/*/*/rollout-*.jsonl(Nom); do
		jq -e --arg wt "$wt" \
			'select(.type=="session_meta" and .payload.cwd==$wt)' \
			<(head -n1 "$f") >/dev/null 2>&1 || continue
		jq -r '.payload.session_id' <(head -n1 "$f")
		return 0
	done
	return 1
}

# _codex_manager_thread <manager> — the codex conversation that is managing, as
# `init` and relink recorded it. 1 when there is none. Not _codex_thread_for then:
# the newest one in the directory may be another codex, which would be told to act
# on the events while they count as delivered. For a member, _codex_member_thread.
_codex_manager_thread() {
	jq -er '.agent_session // "" | select(. != "")' "$(apex_file "$1")" 2>/dev/null
}

# _codex_interrupted <thread> — was that conversation's last turn interrupted, as
# with Esc? Until another one starts codex then runs nothing from its queue, and
# still takes messages for it. 1 also when there is no telling. codex records turns
# in the rollout file, see _codex_last_turn.
_codex_interrupted() {
	local last
	last=$(_codex_last_turn "$1") || last=""
	[[ $last == *'"type":"turn_aborted"'*'"reason":"'(interrupted|budget_limited)'"'* ]]
}

# _codex_queue <thread> <text> — add a message to a codex conversation from
# outside. An idle codex starts a turn for it, a busy one when its turn ends, and
# the input box is left alone. 0 once it is queued, 124 when codex did not answer in
# time, which leaves open whether it took the message; anything else is a failure.
#
# Bounded, because `pending` holds its lock meanwhile, and by a child of our own
# for the reasons given at _git_bounded: a stock macOS has no timeout(1). KILL,
# because a hung process need not heed TERM. That the time was up is taken from the
# watchdog, not from the exit code: codex may handle TERM and exit as it likes.
typeset -g _APEX_CODEX_QUEUE_SECS=8
_codex_queue() {
	local rc=0 fired
	fired=$(mktemp "${TMPDIR:-/tmp}/tmux-apex-codex.XXXXXX") || return 1
	(
		codex queue --thread "$1" --message "$2" &
		pid=$! qrc=0
		{ sleep "$_APEX_CODEX_QUEUE_SECS"; print 1 > "$fired"; kill -TERM $pid; sleep 1; kill -KILL $pid } &
		dog=$!
		wait $pid || qrc=$?
		kill -TERM $dog || true
		exit $qrc
	) >/dev/null 2>&1 || rc=$?
	[[ -s $fired ]] && rc=124
	rm -f -- "$fired"
	return $rc
}

# _claude_project_dirs <worktree> — candidate Claude Code transcript directories
# for <worktree>, most likely first.
#
# Claude Code stores one transcript per conversation as
# ~/.claude/projects/<mangled-cwd>/<session-id>.jsonl, where <mangled-cwd> is the
# absolute path with every non-alphanumeric character replaced by "-"
# (verified against live transcript dirs: "/Users/a.b/.config/x" becomes
# "-Users-a-b--config-x"). That mangling is lossy and not a documented contract,
# so the exact name is only a fast path: a second candidate keeps "_" (in case
# it is preserved), and _claude_session_for verifies the directory it lands in by
# reading the cwd each transcript records for itself.
_claude_project_dirs() {
	local wt="$1" root="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
	[[ -n $wt && -d $root ]] || return 1
	local a="${wt//[^a-zA-Z0-9]/-}" b="${wt//[^a-zA-Z0-9_]/-}"
	[[ -d "$root/$a" ]] && print -r -- "$root/$a"
	[[ $b != "$a" && -d "$root/$b" ]] && print -r -- "$root/$b"
	return 0
}

# _claude_normalize_prompt <first-user-message> — the message as the human typed
# it. Claude Code does not store a slash command verbatim: it records the
# expanded form
#
#   <command-message>delta-review</command-message>
#   <command-name>/delta-review</command-name>
#   <command-args>17</command-args>
#
# so a reviewer's transcript never begins with the literal "/delta-review 17"
# apex launched it with, and every reviewer would fail to match and be recovered
# with a blank context. Fold that shape back into "/name args" here, in one
# place, so the marker stays the string the launcher actually used.
_claude_normalize_prompt() {
	local m="$1" name args
	[[ $m == *"<command-name>"* ]] || { print -r -- "$m"; return 0; }
	name=${${m#*<command-name>}%%</command-name>*}
	if [[ $m == *"<command-args>"* ]]; then
		args=${${m#*<command-args>}%%</command-args>*}
	else
		args=""
	fi
	print -r -- "${name}${args:+ $args}"
}

# _task_marker_match <first-user-message> <markers> — does the message begin
# with one of the newline-separated markers (delta_task_marker)? End of string
# or a space, never a bare prefix: "/delta-review 4" prefixes "/delta-review
# 43", and resuming the wrong PR's review looks like it worked.
_task_marker_match() {
	local first="$1" m
	for m in ${(f)2}; do
		[[ $first == "$m" || $first == "$m "* ]] && return 0
	done
	return 1
}

# _claude_session_for <worktree> <task-marker> — the Claude Code session id of
# the conversation started in <worktree> whose first user message begins with
# <task-marker> (one or more, one per line), newest first; or nothing.
#
# The marker is what makes this usable at all. A worker and its reviewer share a
# worktree (pane-scoped members, a0bcf64), so "newest transcript for this
# directory" is a coin flip between the two — and resuming the wrong one is
# worse than not resuming, because it looks like it worked. The opening prompt is
# the only thing that distinguishes them, and it is a known string: apex spawned
# it (lib/agent-prompts.sh, delta_task_marker). With an empty marker this falls
# back to plain newest-for-this-directory, which is right for a member whose
# prompt apex didn't author.
_claude_session_for() {
	local wt="$1" marker="$2" d f cwd first
	local -a dirs
	dirs=(${(f)"$(_claude_project_dirs "$wt")"})
	(( ${#dirs} )) || return 1
	for d in $dirs; do
		for f in "$d"/*.jsonl(Nom); do
			# Cheapest disqualifier first: the recorded cwd. Transcripts run to
			# megabytes, so every read here is streaming + head, never slurped.
			cwd=$(jq -r 'select(.cwd != null) | .cwd' "$f" 2>/dev/null | head -n1)
			[[ ${cwd:A} == ${wt:A} ]] || continue
			if [[ -n $marker ]]; then
			# gsub before head: an expanded slash command spans three lines,
			# and `head -n1` on raw output would keep only the first of them.
				first=$(jq -r 'select(.type=="user" and (.message.content|type=="string"))
					| (.message.content | gsub("\n"; " "))' "$f" 2>/dev/null | head -n1)
				first=$(_claude_normalize_prompt "$first")
				_task_marker_match "$first" "$marker" || continue
			fi
			print -r -- "${f:t:r}"
			return 0
		done
	done
	return 1
}

# _claude_effective_mode <worktree> <session-id> — the permission mode the
# conversation is actually running in, or nothing.
#
# What apex records is the mode it *asked* for (`--permission-mode` at spawn).
# Claude Code can run a session in another one — managed policy that disables
# bypass mode turned every `bypassPermissions` spawn of one apex run into `auto`,
# whose classifier then blocked the reviewers from posting their findings, while
# the member records still said bypassPermissions. Each transcript entry carries
# the mode that turn ran under, so the last one recorded is the live answer.
# grep, not jq: transcripts run to megabytes and only one field is wanted.
_claude_effective_mode() {
	local wt="$1" sid="$2" d f m
	[[ -n $wt && -n $sid ]] || return 1
	for d in ${(f)"$(_claude_project_dirs "$wt")"}; do
		f="$d/$sid.jsonl"
		[[ -f $f ]] || continue
		m=$(grep -o '"permissionMode":"[^"]*"' "$f" 2>/dev/null | tail -n1)
		m=${${m#*:\"}%\"}
		[[ -n $m ]] || return 1
		print -r -- "$m"
		return 0
	done
	return 1
}

# _pi_session_dir <worktree> — where pi keeps this directory's conversations:
# the path with its leading separator dropped and every /, \ and : turned into
# "-", wrapped in "--" (pi's docs/session-format.md).
_pi_session_dir() {
	local wt="$1" root="${PI_CODING_AGENT_SESSION_DIR:-$HOME/.pi/agent/sessions}" m
	[[ -n $wt ]] || return 1
	# Canonical, as pi sees its own cwd: a "//" or a symlink in the recorded
	# path would otherwise mangle to a directory pi never wrote.
	m="${wt:A}"; m="${m#/}"; m="${m//[\/\\:]/-}"
	print -r -- "$root/--${m}--"
}

# _pi_normalize_prompt <first-user-message> — the message as it was typed. pi
# expands a skill command before storing it: "/skill:delta-review 17" is
# recorded as
#
#   <skill name="delta-review" location="…">…the skill body…</skill>
#
#   17
#
# (agent-session.js, _expandSkillCommand). Fold that back into
# "/skill:name args", the same job _claude_normalize_prompt does for claude.
_pi_normalize_prompt() {
	local m="$1" name args
	[[ $m == '<skill name="'*'</skill>'* ]] || { print -r -- "$m"; return 0; }
	name=${${m#'<skill name="'}%%'"'*}
	args=${m##*'</skill>'}
	args=${args#"${args%%[![:space:]]*}"}
	print -r -- "/skill:${name}${args:+ $args}"
}

# _pi_session_for <worktree> <task-marker> — the pi session id of the
# conversation started in <worktree> whose first user message begins with
# <task-marker>, newest first; or nothing. Same contract, and the same reason
# for the marker, as _claude_session_for. Each file's header line records the
# id and the cwd, so neither is read off the file name.
_pi_session_for() {
	local wt="$1" marker="$2" d f first
	local -a hdr
	d=$(_pi_session_dir "$wt") || return 1
	for f in "$d"/*.jsonl(Nom); do
		# The header is the first value in the file. jq reads it itself: see
		# _cmd_relink on here-strings.
		hdr=("${(@f)$(jq -rn 'input | .cwd // "", .id // ""' "$f" 2>/dev/null)}")
		[[ ${hdr[1]} == "${wt:A}" ]] || continue
		if [[ -n $marker ]]; then
			first=$(jq -r 'select(.type=="message" and .message.role=="user")
				| .message.content | if type=="string" then . else (map(.text? // empty) | join(" ")) end
				| gsub("\n"; " ")' "$f" 2>/dev/null | head -n1)
			first=$(_pi_normalize_prompt "$first")
			_task_marker_match "$first" "$marker" || continue
		fi
		[[ -z ${hdr[2]:-} ]] || print -r -- "${hdr[2]}"
		return 0
	done
	return 1
}

# _agent_session_for <agent> <worktree> <issue> <pr> — the agent-native
# conversation id to resume, for whichever agents expose one.
_agent_session_for() {
	local agent="${1:-$DELTA_DEFAULT_AGENT}" wt="$2" issue="$3" pr="$4"
	case "${agent:t}" in
		claude|pi)
			source "${SCRIPTS}/lib/agent-prompts.sh"
			"_${agent:t}_session_for" "$wt" "$(delta_task_marker "$issue" "$pr" "$agent")"
			;;
		codex)    _codex_thread_for "$wt" ;;
		# opencode's plugin reports the conversation itself. Guessing "the newest in
		# this folder" would mix up a worker and its reviewer.
		*)        return 1 ;;
	esac
}

# _agent_session_exists <agent> <worktree> <id> — does <agent> still hold
# conversation <id> for <worktree>? What `recover` checks a recorded id
# against before resuming it: a pruned conversation handed to --resume is the
# failure that looks like recovery worked.
_agent_session_exists() {
	local agent="$1" wt="$2" id="$3" d
	[[ -n $id && -n $wt ]] || return 1
	case "${agent:t}" in
		claude)
			for d in ${(f)"$(_claude_project_dirs "$wt")"}; do
				[[ -f "$d/$id.jsonl" ]] && return 0
			done
			return 1
			;;
		pi)
			d=$(_pi_session_dir "$wt") || return 1
			local -a hit=("$d"/*_"$id".jsonl(N))
			(( ${#hit} ))
			;;
		codex)
			local -a hit=("${CODEX_HOME:-$HOME/.codex}"/sessions/*/*/*/rollout-*"$id".jsonl(N))
			(( ${#hit} ))
			;;
		opencode)
			# Gone only when opencode says so (it starts its service for that). Any other
			# failure is no reason to run the task a second time. 1.x has no `api`.
			_opencode_too_old >/dev/null && return 0
			[[ $(opencode api get "/api/session/$id" </dev/null 2>/dev/null) != *SessionNotFoundError* ]]
			;;
		*) return 1 ;;
	esac
}

# _record_agent_session <manager> <member> — resolve and durably record this
# member's agent conversation id, once.
#
# Why not at registration time: the id does not exist yet. The pane has only
# just been split, the agent process is still starting, and nothing hands the id
# to the launching process. So this runs from the member's own hooks instead
# (`event`), which is the first moment the answer exists.
#
# Those hooks run inside the member agent's own process tree, so the agent's
# session variable (lib/agent-session.sh) is the live answer, for every
# harness, at the cost of an env read. It is re-checked on every event rather
# than once: a member that starts a new conversation (/new, /clear) must be
# recovered into that one, not the one it left. The member record names the
# agent, which pins the variable read, so one leaked from a parent process
# cannot answer for it.
#
# Only when the agent publishes nothing does this fall back to discovering the
# id from the agent's own session store (_agent_session_for) — once per
# member, since that costs a transcript scan.
_record_agent_session() {
	local manager="$1" member="$2" have agent wt issue pr id
	have=$(apex_member_get "$manager" "$member" agent_session_id 2>/dev/null)
	agent=$(apex_member_get "$manager" "$member" agent 2>/dev/null)
	if id=$(delta_agent_session_id "${agent:-$DELTA_DEFAULT_AGENT}") && [[ -n $id ]]; then
		[[ $id == "$have" ]] && return 0
	else
		[[ -n $have ]] && return 0
		wt=$(apex_member_get "$manager" "$member" worktree 2>/dev/null)
		[[ -n $wt && -d $wt ]] || return 0
		issue=$(apex_member_get "$manager" "$member" issue 2>/dev/null)
		pr=$(apex_member_get "$manager" "$member" review_pr 2>/dev/null)
		id=$(_agent_session_for "$agent" "$wt" "$issue" "$pr") || return 0
		[[ -n $id ]] || return 0
	fi
	apex_member_merge "$manager" "$member" \
		"$(jq -nc --arg id "$id" '{agent_session_id:$id}')"
	apex_event "$manager" "$(jq -nc --arg s "$member" --arg id "$id" \
		'{event:"agent-session", session:$s, agent_session_id:$id}')"
}

# _send_native <agent> <worktree> <text> — deliver via the agent's own
# out-of-band session-message API instead of tmux keystrokes, for the agents
# that have one. Returns 1 (caller falls back to send-keys) for any other agent,
# or when no codex session id can be resolved for <worktree>. 3 when codex may or
# may not have the message. 4 when it cannot be delivered and must not be typed;
# APEX_SEND_BLOCKED says why.
#
# codex: `queue` hands the message to the shared app-server daemon and
# returns immediately — verified live against a running interactive codex
# session: a queued message showed up as a new turn in the same pane and
# was acted on, no keystrokes involved. Runs synchronously with a short
# timeout and reports failure honestly on a non-zero exit.
#
# claude, pi, opencode: stored in the member's inbox (see the header) when its
# pane advertises in-process delivery; the integration injects it (claude via
# apex-claude-wait.sh, pi and opencode from their extensions). A claude that does not
# advertise — started before the hook was installed, or too old for it — is
# typed into. Returns 2, not 1, when the store itself fails: that pane
# must never be typed into, so the caller reports a failed delivery instead of
# falling back to send-keys.
#
# opencode without that advertisement (plugin not installed or not yet loaded, or an
# opencode older than 2) gets nothing: 4. Typed text could land in its permission
# dialog, where Enter allows the command.
_OPENCODE_UNLOADED="the opencode there has not loaded tmux-delta's plugin (it may still be starting; otherwise see 'tmux-apex.sh doctor')"
# Its plugin runs, and leaves messages unread while it is not sure whose conversation
# it shows (extensions/opencode/tmux-status.js).
_OPENCODE_NO_CHAT="the opencode there has no conversation of its own (none was opened yet, or another pane has the one it shows)"
_pane_has_chat() { [[ -n $(tmux show-option -p -t "$1" -qv @opencode_session 2>/dev/null) ]]; }
_NATIVE_INBOX="" # set by _send_native: the message was stored, not handed to the agent
_send_native() {
	local agent="$1" wt="$2" text="$3" manager="${4:-}" target="${5:-}" from="${6:-}" id rc
	_NATIVE_INBOX=""
	case "$agent" in
		claude|pi)
			_send_inbox "$manager" "$target" "$from" "$text" || return $?
			_NATIVE_INBOX=1
			;;
		codex)
			id=$(_codex_member_thread "$manager" "$target" "$wt") || return 1
			# A failure may be typed instead, except that codex may have taken a
			# message it did not answer for in time: typed too, it could arrive twice.
			# codex's own exit code must not get out: one without `queue` exits 2,
			# which here means "never type".
			rc=0
			_codex_queue "$id" "$text" || rc=$?
			(( rc != 124 )) || return 3
			(( ! rc )) || return 1
			;;
		opencode)
			rc=0
			_send_inbox "$manager" "$target" "$from" "$text" || rc=$?
			if (( rc == 0 )); then _NATIVE_INBOX=1; return 0; fi
			(( rc == 2 )) && return 2
			APEX_SEND_BLOCKED=$_OPENCODE_UNLOADED
			return 4
			;;
		*) return 1 ;;
	esac
}

# _send_inbox <manager> <member> <from> <text> — store in the member's inbox
# when its pane advertises in-process delivery. 1: it does not (caller falls
# back); 2: it does but the store failed.
_send_inbox() {
	[[ -n $1 && -n $2 ]] || return 1
	_pane_native_delivery "$(_agent_pane "$2")" || return 1
	_inbox_put "$1" "$2" "$3" "$4" || return 2
}

# _pane_native_delivery <pane> — 0 when a live extension in <pane> takes apex
# delivery in-process (it sets @apex_native_delivery to its pid; see header).
# The pid check keeps a crashed agent's leftover option from muting the pane.
_pane_native_delivery() {
	local pid
	[[ -n ${1:-} ]] || return 1
	pid=$(tmux show-option -p -t "$1" -qv @apex_native_delivery 2>/dev/null)
	[[ $pid == <-> ]] && kill -0 "$pid" 2>/dev/null
}

# _claude_waiter <pane> — pid of the live apex-claude-wait.sh serving <pane>,
# or nothing. Normally absent only for the moment between one firing and the
# next hook starting another.
_claude_waiter() {
	local pid
	pid=$(tmux show-option -p -t "$1" -qv @apex_waiter 2>/dev/null)
	[[ $pid == <-> ]] && kill -0 "$pid" 2>/dev/null && print -r -- "$pid"
}

# _inbox_take <manager> <member> — lock the member's inbox, where it is now: it
# can move while this waits for the lock, so that is looked up again once it is
# held. Sets _INBOX to its path. 1 when the lock timed out.
_INBOX=""
_inbox_take() {
	local key now rc
	key=$(apex_member_key "$1" "$2")
	while true; do
		rc=0
		_INBOX=$(apex_inbox_file "$1" "$key")
		apex_lock_acquire "$_INBOX.lock" || rc=1
		now=$(apex_member_key "$1" "$key")
		[[ $now != "$key" ]] || return $rc
		(( rc )) || apex_lock_release "$_INBOX.lock"
		key=$now
	done
}

# _inbox_append <file> <line> — on a line of its own: a full disk can leave the
# one before without its newline, and both would then be unreadable.
_inbox_append() {
	local last=""
	if [[ -s $1 ]]; then
		# Gone: the member just moved. The append makes it anew, and the caller,
		# seeing the new key, goes round again.
		last=$(tail -c 1 "$1" 2>/dev/null) || [[ ! -e $1 ]] || return 1
	fi
	# A newline, which is all a whole file ends in, is gone from $last.
	[[ -z $last ]] || last=$'\n'
	print -r -- "$last$2" 2>/dev/null >> "$1"
}

# _inbox_put <manager> <member> <from> <text> — append one message to the
# member's inbox. Non-zero when it was not stored, or not where it is read.
_inbox_put() {
	local dir line rc i
	dir=$(apex_inbox_file "$1" "$2")
	mkdir -p "${dir%/*}" 2>/dev/null || return 1
	line=$(jq -nc --arg from "$3" --arg text "$4" --argjson at "$(date +%s)" \
		'{at:$at, from:$from, text:$text}') || return 1
	# Unlocked on timeout rather than dropped, like member writes: a lost
	# message is worse than a racy append. But then the member can have moved just
	# before it, and nobody reads the inbox it left (issue #143). So once more, as
	# twice is better than not at all, though not for ever.
	for i in {1..5}; do
		rc=0
		if _inbox_take "$1" "$2"; then
			_inbox_append "$_INBOX" "$line" || rc=1
			apex_lock_release "$_INBOX.lock"
			return $rc
		fi
		_inbox_append "$_INBOX" "$line" || return 1
		[[ $_INBOX != "$(apex_inbox_file "$1" "$(apex_member_key "$1" "$2")")" ]] || return 0
	done
	return 1
}

# _inbox_stuck <manager> <member> — put on record, once per episode, that the
# member's messages are held back. A full disk may refuse this too; `status`
# looks for itself (_inbox_held).
_inbox_stuck() {
	[[ -z $(apex_member_get "$1" "$2" inbox_stuck) ]] || return 0
	apex_member_merge_existing "$1" "$2" "{\"inbox_stuck\":$(date +%s)}" || return 0
	apex_event "$1" "$(jq -nc --arg s "$2" '{event:"inbox-stuck", session:$s}')"
}

# _inbox_held <manager> <member> — how many unread messages are held back because
# `check` put that on record, the read position cannot be saved, or the
# inbox cannot be locked.
# Nothing when none are.
_inbox_held() {
	local file seen total tmp ok=false
	file=$(apex_inbox_file "$1" "$2")
	[[ -f $file ]] || return 0
	seen=$(cat "$file.handled" 2>/dev/null) || seen=0
	[[ $seen == <-> ]] || seen=0
	total=$(wc -l < "$file")
	(( total > seen )) || return 0
	# `check` could not print them, which nothing here can try for itself.
	if [[ -n $(apex_member_get "$1" "$2" inbox_stuck) ]]; then
		print -r -- $(( total - seen ))
		return 0
	fi
	# A lock that is only busy is writable.
	if [[ ( ! -e $file.lock || -w $file.lock ) ]] \
		&& tmp=$(mktemp "$file.probe.XXXXXX" 2>/dev/null); then
		print -r -- "$total" 2>/dev/null > "$tmp" && ok=true
		rm -f "$tmp"
	fi
	$ok || print -r -- $(( total - seen ))
}

# check [--peek] [--json] <member> — print the member's unread inbox messages,
# oldest first, and mark them handled unless --peek. Plain output is each
# message's text; --json prints the inbox lines (what an extension reads), each
# with its 1-based inbox line number added as `line`. A line that is not a JSON
# object is handed over as a message that says so and quotes its start, so that
# every reader reports it, and once, as it is marked like any other. Empty lines are
# passed over. Exits 0 once they are printed and marked, and 1 with them still
# unread.
_cmd_check() {
	# A reader that has gone makes the write fail, which is reported below,
	# rather than ending this with nobody told.
	setopt localoptions localtraps
	trap '' PIPE
	# zsh would exit 1 on a hangup, which says "unread" even after marking.
	trap 'exit 129' HUP
	local peek=false json=false member="" a
	for a in "$@"; do
		case "$a" in
			--peek) peek=true ;;
			--json) json=true ;;
			-*)     _die "check: unknown option '$a'" ;;
			*)      member="$a" ;;
		esac
	done
	[[ -n $member ]] || _die "check: usage: check [--peek] [--json] <member>"
	local manager
	manager=$(_resolve_manager "$member") || _die "check: no apex manager for '$member'"

	# The member's own integration asks by the name its session has now, possibly
	# before any hook ran under it, or after a relink that could not move the record.
	local asked="$member"
	if ! member=$(_apex_member_current "$manager" "$asked" "${TMUX_PANE:-}") && [[ ${asked#*:} == "${TMUX_PANE:-}" ]]; then
		_cmd_relink >/dev/null 2>&1
		member=$(_apex_member_current "$manager" "$asked" "$TMUX_PANE") \
			|| _die "check: the record of this pane's member could not be moved to it yet"
	fi
	local file seen
	file=$(apex_inbox_file "$manager" "$member")
	[[ -f $file ]] || return 0
	# Fail rather than read unlocked: a racing second reader would hand the
	# same messages over twice, while a failed check leaves them unread.
	if ! _inbox_take "$manager" "$member"; then
		# A lock that will not open holds the messages back like a position
		# that cannot be saved. One that is only busy does not.
		$peek || [[ -z $(_inbox_held "$manager" "$member") ]] \
			|| _inbox_stuck "$manager" "$member"
		_die "check: could not lock $file"
	fi
	file=$_INBOX
	seen=$(cat "$file.handled" 2>/dev/null) || seen=0
	[[ $seen == <-> ]] || seen=0
	# jq reads the inbox itself: a here-string goes through a temp file, and zsh
	# does not fail when that cannot be written. It renders every unread line
	# before any is printed, so that a jq that fails hands nothing over, and ends
	# with how many lines it read, which is what gets marked.
	local render='$m.text' out read total
	$json && render='$m + {line: $n} | tojson'
	if ! out=$(jq -nRr --argjson s "$seen" \
			"foreach (inputs, null) as \$l (0;
			   if \$l == null then . else . + 1 end;
			   if \$l == null then .
			   elif . > \$s and \$l != \"\" then . as \$n
			     | ((\$l | fromjson? // null) | if type == \"object\" then . else
			         {from: \"apex\", text: \"[apex] inbox line \(\$n) is broken, so a message may be missing or cut. Do not act on what it says; ask its sender to repeat it. It begins: \(\$l[0:300] | gsub(\"[[:cntrl:]]\"; \"?\"))\"}
			       end) as \$m
			     | $render
			   else empty end)" "$file") \
		|| [[ ${read::=${out##*$'\n'}} != <-> ]]; then
		apex_lock_release "$file.lock"
		# On record unless it is known that nothing was waiting.
		if ! total=$(wc -l 2>/dev/null < "$file") || (( total > seen )); then
			$peek || _inbox_stuck "$manager" "$member"
		fi
		_die "check: could not read the messages of $file; nothing was marked"
	fi
	if (( read > seen )); then
		# By length: to take off `%$'\n'*`, zsh copies the rest at every newline.
		out=${out[1,-$(( ${#read} + 2 ))]}
		# Before anything is handed over: messages that cannot be marked handled
		# would be handed over again by every call (issue #121), so the old
		# position is saved again first. The new one is saved after, so that dying
		# in between repeats the messages and does not lose them.
		if ! $peek && ! apex_write_atomic "$file.handled" "$seen"; then
			apex_lock_release "$file.lock"
			_inbox_stuck "$manager" "$member"
			_die "check: cannot save the read position of $file (disk full, or ${file:h} not writable); $(( read - seen )) message(s) left unread"
		fi
		# Nothing but empty lines prints nothing.
		if [[ -n $out ]] && ! print -r -- "$out"; then
			apex_lock_release "$file.lock"
			$peek || _inbox_stuck "$manager" "$member"
			_die "check: could not print the messages of $file; they stay unread"
		fi
		if ! $peek; then
			if ! apex_write_atomic "$file.handled" "$read"; then
				apex_lock_release "$file.lock"
				_inbox_stuck "$manager" "$member"
				_die "check: could not save the read position of $file; its messages stay unread"
			fi
			[[ -z $(apex_member_get "$manager" "$member" inbox_stuck) ]] \
				|| apex_member_merge "$manager" "$member" '{}' 'del(.inbox_stuck, .inbox_stuck_pinged)'
		fi
	fi
	# What is marked is marked: the status of a release must not say otherwise.
	apex_lock_release "$file.lock" || true
	return 0
}

# ─── send ────────────────────────────────────────────────────────────

# _deliver <target> <from-label> <text>
#
# The delivery half of `send`, factored out so the paired fix/re-review loop
# (see "pair" below) can relay between two members without going through the
# manager. Prints nothing; returns non-zero with a reason on stderr-free
# failure so callers can decide whether that is fatal.
#
# Sets _DELIVER_VIA to a human-readable channel description on success.
#
# Return codes: 0 delivered; 1 target dead or empty text; 2 no agent pane;
# 3 pane is not running a coding agent; 4 the send itself failed; 5 the text
# was typed into the pane but never confirmed submitted (see _send_to_pane);
# 6 the pane has a dialog open or is in a tmux mode, or a codex one shows no empty
# input box, or an opencode one has not loaded the plugin, so nothing was typed;
# APEX_SEND_BLOCKED says which, but for a dialog outside codex; 7 'codex queue' did
# not answer in time, so codex may have the message and nothing was typed.
# 5 is deliberately distinct from 4: the message *is* sitting in the member's
# input box, so an operator has something to act on, and `send` reports that
# rather than a flat failure. Non-interactive callers (the pair loop) still
# treat it as undelivered — an unsubmitted relay never wakes the partner.
#
# rc 0 has one soft edge: it also covers "typed, submitted, and the box never
# observably drained because the pane stayed busy the whole time" (issue #24),
# which is delivered by inference rather than by observation. Callers that
# cannot tolerate an inference must check APEX_SEND_UNCONFIRMED — _pair_relay
# does, and demotes it to undelivered, because on that path nobody would ever
# read the NOTE `send` prints.
_DELIVER_VIA=""
_deliver() {
	local target="$1" from="$2" text="$3"
	_DELIVER_VIA=""
	# Reset here rather than in each caller: the native path never enters
	# _send_to_pane, so a stale value from an earlier send-keys delivery would
	# otherwise be logged as this delivery's work.
	APEX_SEND_CLEARED=""
	APEX_SEND_SPLICED=""
	APEX_SEND_UNCONFIRMED=""
	APEX_SEND_TEXT=""
	APEX_SEND_BLOCKED=""
	[[ -z $target || -z $text ]] && return 1
	local manager agent wt pane
	manager=$(_resolve_manager "$target" 2>/dev/null)
	_member_reachable "$manager" "$target" || return 1

	local full="[apex from:${from:-manager}] ${text}"
	# What was actually typed, sender tag and all. A caller that needs to
	# recognise its own message in the input box later cannot reconstruct this
	# from the text it passed in — and comparing the untagged text against a
	# tagged box read fails, which reads as "the box drained" (issue #49).
	APEX_SEND_TEXT="$full"

	# Native delivery only applies to a tracked apex member — anything else
	# (a hand-run session, or an agent with no native API) falls straight
	# through to the tmux send-keys path exactly as before.
	local nrc=0
	if [[ -n $manager ]]; then
		agent=$(apex_member_get "$manager" "$target" agent)
		wt=$(apex_member_get "$manager" "$target" worktree)
		_send_native "$agent" "$wt" "$full" "$manager" "$target" "${from:-manager}" || nrc=$?
		if (( nrc == 0 )); then
			# An inbox store is not a read: say which it was.
			[[ -n $_NATIVE_INBOX ]] && _DELIVER_VIA="inbox: $agent" || _DELIVER_VIA="native: $agent"
			return 0
		fi
		(( nrc == 2 )) && return 4
		(( nrc == 3 )) && return 7
	fi

	pane=$(_agent_pane "$target")
	[[ -n $pane ]] || return 2
	_pane_is_agent "$pane" || return 3
	(( nrc == 4 )) && return 6
	# The manager's agent is on its own record. Only for typing: native delivery
	# above is a member's.
	local pane_agent="${agent:-}"
	if [[ -n $manager && $target == "$manager" ]]; then
		pane_agent=$(jq -r '.agent // empty' "$(apex_file "$manager")" 2>/dev/null) || pane_agent=""
	fi
	local src=0
	_send_to_pane "$pane" "$full" "$pane_agent" || src=$?
	(( src == 1 )) && return 4
	(( src == 2 )) && return 5
	(( src == 3 )) && return 6
	_DELIVER_VIA="$pane"
	return 0
}

_cmd_send() {
	local target="$1"; shift
	[[ -z $target ]] && _die "send: usage: send <session> <text>"
	local text="$*"
	[[ -z $text ]] && _die "send: empty message"

	local from rc manager
	# The sender may go by a key the member no longer has. Its old pane, which
	# would name the manager, may be gone; the sender is under the same one then.
	manager=$(_resolve_manager "$target" 2>/dev/null) || manager=$(_resolve_manager 2>/dev/null) || manager=""
	target=$(_apex_member_current "$manager" "$target")
	_member_reachable "$manager" "$target" || _die "send: session '$target' is not running"

	from=$(_cur_session 2>/dev/null)
	# Resolved before delivery, not after: the unconfirmed-send branch below
	# needs somewhere to record what is now sitting in the member's input box.
	manager=$(_resolve_manager "$target" 2>/dev/null)

	_deliver "$target" "${from:-manager}" "$text"; rc=$?
	case $rc in
		0) ;;
		7)
			[[ -n $manager ]] && apex_event "$manager" "$(jq -nc \
				--arg s "$target" --arg from "$from" --arg text "$text" \
				'{event:"send-unanswered", session:$s, from:$from, text:$text}')"
			_die "send: delivery unconfirmed: 'codex queue' did not answer in time. codex may have the message, so it was not typed as well; look at '$target' before sending it again" ;;
		2) _die "send: session '$target' has no @agent_pane (no coding agent split?)" ;;
		3) _die "send: pane $(_agent_pane "$target") of '$target' is not running a coding agent — refusing to send" ;;
		6)
			[[ -z ${APEX_SEND_BLOCKED:-} ]] \
				|| _die "send: nothing was typed into pane $(_agent_pane "$target") of '$target': ${APEX_SEND_BLOCKED}; see to it, then send again"
			_die "send: pane $(_agent_pane "$target") of '$target' has a dialog open — nothing was typed; answer it, then send again" ;;
		5)
			print -u2 "tmux-apex: send: text was typed into $(_agent_pane "$target") but never submitted"
			print -u2 "  (still in the input box after 3 tries, or a dialog or a tmux mode came up before Enter)"
			# Record the text: it *is* in the member's pane now and may yet be
			# submitted by a stray Enter. Without it the log says a send failed
			# but not what is sitting there, which is the one thing an operator
			# needs to decide whether to submit it or clear it.
			[[ -n $manager ]] && apex_event "$manager" "$(jq -nc \
				--arg s "$target" --arg from "$from" --arg text "$text" \
				--arg cleared "${APEX_SEND_CLEARED:-}" \
				--arg spliced "${APEX_SEND_SPLICED:-}" \
				'{event:"send-unsubmitted", session:$s, from:$from, text:$text}
				 + (if $cleared != "" then {cleared_input:$cleared} else {} end)
				 + (if $spliced != "" then {spliced_onto:$spliced} else {} end)')"
			_die "send: delivery unconfirmed"
			;;
		*) _die "send: delivery failed" ;;
	esac

	[[ -z $manager ]] && manager="$from"
	# unconfirmed marks the issue #24 case: the box never drained, but the pane
	# was repainting the whole time, so this reports delivered without ever
	# having retyped. Recorded because it is the only trace that a send was
	# assumed rather than observed — the thing to grep for if a member turns
	# out never to have received an instruction the log says was delivered.
	[[ -n $manager ]] && apex_event "$manager" "$(jq -nc \
		--arg s "$target" --arg from "$from" --arg text "$text" \
		--arg cleared "${APEX_SEND_CLEARED:-}" \
		--arg spliced "${APEX_SEND_SPLICED:-}" \
		--arg unconf "${APEX_SEND_UNCONFIRMED:-}" \
		'{event:"send", session:$s, from:$from, text:$text}
		 + (if $cleared != "" then {cleared_input:$cleared} else {} end)
		 + (if $spliced != "" then {spliced_onto:$spliced} else {} end)
		 + (if $unconf != "" then {unconfirmed:true} else {} end)')"

	if [[ $_DELIVER_VIA == *opencode ]] && ! _pane_has_chat "$(_agent_pane "$target")"; then
		print -r -- "Stored in $target's inbox, but NOT DELIVERED: $_OPENCODE_NO_CHAT."
		print "It arrives once a conversation is started or opened there; do not send it again."
	elif [[ $_DELIVER_VIA == inbox:* ]]; then
		print -r -- "Stored in $target's inbox (${_DELIVER_VIA}); its extension injects it in-process. Not yet confirmed read."
		[[ $_DELIVER_VIA == *claude ]] && ! _claude_waiter "$(_agent_pane "$target")" >/dev/null \
			&& print "NOTE: nothing in its pane is waiting for messages right now; it reads this when its next turn starts or ends."
	else
		print -r -- "Delivered to $target (${_DELIVER_VIA})."
	fi
	if [[ -n ${APEX_SEND_UNCONFIRMED:-} ]]; then
		print "NOTE: the input box never drained, but the pane stayed busy — assumed submitted, not re-sent."
	fi
	if [[ -n ${APEX_SEND_SPLICED:-} ]]; then
		print "WARNING: input box would not clear; this was appended to: ${APEX_SEND_SPLICED}"
	elif [[ -n ${APEX_SEND_CLEARED:-} ]]; then
		print "Cleared unsent input first: ${APEX_SEND_CLEARED}"
	fi
}

# ─── paired worker↔reviewer fix/re-review loop (issue #9) ────────────
#
# Two members already working the same PR (a `worker` on the issue and a
# `monitor` spawned with --review-pr) are, by default, independent records
# keyed by session:pane with no relationship between them. `link` records
# that relationship on both sides, after which every idle transition of
# either one is relayed straight to the other instead of surfacing to the
# manager:
#
#   reviewer idle → verdict says N>0 findings → relay to worker, round++
#   worker   idle → relay "re-review" to reviewer
#   reviewer idle → verdict says 0 findings   → `gh pr ready`, ping manager
#
# The termination signal is a real check, not a text-scrape of the review
# prose: the reviewer is required to record `verdict --findings N` (or
# --none) before it stops. A reviewer that goes idle without recording one
# halts the loop and escalates, because "no verdict" and "no findings" are
# very different states and guessing between them silently flips a PR to
# ready-for-review.
#
# Member fields owned by this section:
#   pair            other member's key ("session:%pane")
#   pair_role       worker | reviewer   (this member's role in the loop)
#   pair_pr         PR number the loop is about
#   pair_round      1-based round counter
#   pair_max_rounds cap; exceeding it escalates as "stuck", never loops on
#   pair_turn       worker | reviewer — whose idle transition relays next
#   pair_state      active | complete | stuck
#   pair_worker_head  remote tip of the worker's branch when its turn began;
#                   unchanged at its idle means it pushed nothing (issue #48)
#   pair_undelivered  on a stuck loop: the worker never got the findings of this
#                   round. "untyped" when nothing was typed, "typed" when they may
#                   be in its input box. `pair-resume` then sends those (issue #184)
#   pair_defer_*    a relay with no outcome yet: see "deferred relays" below
#   pair_message    text for `pending` to surface. Either a terminal
#                   escalation (pair_state complete | stuck), or the
#                   non-terminal no-push advisory of issue #48, which
#                   leaves the loop active and the turn where it was
#   verdict_round / verdict_findings / verdict_note   last recorded verdict
#   verdict_override  "1" iff that verdict bypassed the published-comment guard
#   verdict_channel   "inline" | "issue" | "both" — which comment channel the guard
#                   found that verdict's findings in, so the relay can point
#                   the fixer at that one rather than at both (issue #60)

APEX_PAIR_MAX_ROUNDS=${APEX_PAIR_MAX_ROUNDS:-5}
# Wall-clock bound, in seconds, on the one `ls-remote` the loop makes per
# turn (see `_pair_pushed_head`). Overridable so the tests can exercise the
# timeout path without waiting on it.
#
# Validated, because a set-but-nonsense value is the vacuous pass that
# `_commits_ahead` argues against — the failing form of the check returning
# the passing value. `0` is the conventional spelling of "no timeout" and
# would do the exact opposite: `sleep 0` returns at once, so the watchdog
# TERMs git immediately, every probe reports 124, and the whole issue #48
# branch-moved check fails open on every turn while looking like it is
# running. A non-numeric value fails the same way, via `sleep`'s own error.
#
# The upper bound is the same failure in the other direction: a "bound" past
# the transport's own timeout never fires, so it silently is not a bound.
# 300s is far beyond any honest `ls-remote`.
#
# And validated by falling back rather than by `_die`, because this is read
# on the unattended settle path, where dying is a loop that has silently
# stopped. A nonsense knob should cost the operator their setting, not the
# feature. The warning is unconditional so it is at least visible from any
# foreground command, but it is not fatal to any of them.
if [[ ${APEX_PAIR_HEAD_TIMEOUT-} != <-> ]] || (( APEX_PAIR_HEAD_TIMEOUT < 1 || APEX_PAIR_HEAD_TIMEOUT > 300 )); then
	[[ -n ${APEX_PAIR_HEAD_TIMEOUT-} ]] && print -u2 "tmux-apex: WARNING — ignoring APEX_PAIR_HEAD_TIMEOUT=${APEX_PAIR_HEAD_TIMEOUT} (want an integer 1-300 seconds); using 5"
	APEX_PAIR_HEAD_TIMEOUT=5
fi

# The non-note, non-override branch names *one* channel — the one the guard
# actually found the findings in (issue #60). Naming both let the fixer be
# sent to `pulls/N/comments` on a review that only posted an issue-level
# summary, where that endpoint returns 0: from the fixer's side, identical to
# findings that were never published at all.
_pair_worker_msg() {
	local pr="$1" round="$2" findings="$3" note="$4" override="$5" channel="$6"
	if [[ -n $note ]]; then
		print -r -- "PAIRED REVIEW round ${round}: the reviewer on PR #${pr} recorded ${findings} finding(s) worth addressing, noted inline (no PR comments were required for this verdict): \"${note}\". Fix every BUG/CONCERN finding and push to the PR branch; for anything you disagree with, reply on that review thread saying why rather than silently skipping it. Do NOT message the manager or wait for a human — when your commits are pushed, just stop. The reviewer is re-invoked automatically."
	elif [[ $override == 1 ]]; then
		print -r -- "PAIRED REVIEW round ${round}: the reviewer on PR #${pr} recorded ${findings} finding(s) worth addressing, asserted via --override — the findings were NOT published anywhere and no note was left, so there is nothing to read on the PR. Do not go hunting for comments. Reply on the review thread asking the reviewer to state the findings, or otherwise get them from the reviewer directly, before treating this as actionable. Do NOT message the manager or wait for a human beyond that. The reviewer is re-invoked automatically."
	else
		local where
		case "$channel" in
			inline) where="They are inline review comments, anchored to a file and line: read them with 'gh api repos/{owner}/{repo}/pulls/${pr}/comments'." ;;
			both)   where="Some are inline review comments anchored to a file and line and some are issue-level comments on the PR: read both with 'gh api repos/{owner}/{repo}/pulls/${pr}/comments' and 'gh pr view ${pr} --json comments,reviews'." ;;
			issue)  where="They are issue-level comments on the PR, not inline ones: read them with 'gh pr view ${pr} --json comments,reviews' ('gh api repos/{owner}/{repo}/pulls/${pr}/comments' returns nothing for this round, which is expected)." ;;
			# No channel recorded: a verdict from before verdict_channel
			# existed, i.e. a pair linked across this upgrade. Name both
			# endpoints and say the channel is unknown — `gh pr view
			# --comments` does *not* surface inline review comments (see
			# _pair_comment_counts), so claiming it covers both would
			# relocate the very #60 failure this branch fixes.
			*)      where="Check both 'gh pr view ${pr} --json comments,reviews' and 'gh api repos/{owner}/{repo}/pulls/${pr}/comments' — which channel they are in was not recorded." ;;
		esac
		print -r -- "PAIRED REVIEW round ${round}: the reviewer on PR #${pr} recorded ${findings} finding(s) worth addressing. ${where} If nothing readable turns up, report that back rather than assuming you're looking in the wrong place. Fix every BUG/CONCERN finding and push to the PR branch; for anything you disagree with, reply on that review thread saying why rather than silently skipping it. Do NOT message the manager or wait for a human — when your commits are pushed, just stop. The reviewer is re-invoked automatically."
	fi
}

# <agent> is the reviewer's, so the skill is named in its syntax. Only named:
# every relay is prefixed with the "[apex from:…]" tag (_deliver), so no relay
# can start with a command an agent would expand. Both kinds name it, since a
# `link`ed reviewer may not have been spawned with the skill at all.
_pair_reviewer_msg() {
	local pr="$1" round="$2" kind="$3" agent="$4"
	local lead inv
	source "${SCRIPTS}/lib/agent-prompts.sh"
	inv=$(delta_review_prompt "$agent" "$pr")
	if [[ $kind == initial ]]; then
		lead="PAIRED REVIEW round ${round}: you are now the reviewer half of an automatic fix/re-review loop on PR #${pr}. Review it with the delta-review skill (${inv}) if that is not what you are already running."
	else
		lead="PAIRED REVIEW round ${round}: the worker pushed fixes for PR #${pr}. Re-review it with the delta-review skill (${inv}), covering the findings you raised last round and anything new in the diff. Post findings as PR comments as usual."
	fi
	print -r -- "${lead} Before you stop you MUST record a machine-readable verdict — the loop halts and escalates to a human without one: run 'tmux-apex.sh verdict --findings <count worth addressing>', or 'tmux-apex.sh verdict --none' if nothing is left worth fixing. Count BUG/CONCERN findings, plus any SUGGESTION you genuinely think should be acted on; do not count nits you would not block on. Prefer inline review comments anchored to a file and line over a prose summary — they tell the fixer *where* — but an issue-level comment on the PR is accepted evidence too. Recording --none flips the PR out of draft and hands it to a human, so only do that when you would approve it. Do NOT message the manager."
}

# _pair_relay <manager> <target> <text> — deliver, or halt the loop if the
# partner cannot be reached. A relay that silently fails would strand both
# members idle with nobody notified.
#
# On failure, sets _PAIR_RELAY_WHY to a phrase naming the cause, so the
# escalation says something an operator can act on. An unsubmitted relay
# (_deliver rc 5) is a failure here even though a human `send` treats it as
# recoverable: the text sits in the box unread, so the partner never wakes.
#
# Returns 0 delivered, 1 undelivered (caller escalates), 2 *deferred* — the box
# still holds the relay but the pane is repainting, so delivery is neither
# confirmed nor refuted yet and the caller must arm a re-check rather than
# decide (issue #49), 3 codex may or may not have it (_deliver rc 7), 4 refused
# with nothing typed (_deliver rc 6), for a reason that can pass: the caller has it
# sent again in a while (_pair_defer_hold).
#
# Whatever the box held before the send (APEX_SEND_CLEARED, see _send_to_pane)
# is recorded as cleared_input on the event, the same as `send` does — and on
# the failure path too, since a draft destroyed by a relay that then failed is
# exactly as gone. This is the one delivery path that is both unattended and
# unwatched: it runs from _cmd_settle under `tmux run-shell -b -d`, so
# _send_to_pane's stderr report has no operator reading it, and the event log
# is the only place the discarded text survives.
#
# If clearing did not take, the delivery was appended to whatever was there
# (APEX_SEND_SPLICED) and the event says spliced_onto instead. The distinction
# is the point: a discarded draft is a lost note, but a spliced one means the
# partner agent received `<draft><relay>` as a single garbled instruction, and
# an unattended loop has no other way to say so.
_PAIR_RELAY_WHY=""
# Whatever the box would not clear, so a deferred re-check can strip it before
# asking whether the box still holds our own text (see _box_pending).
_PAIR_RELAY_RESIDUE=""
# The text as it went into the box, sender tag included — see APEX_SEND_TEXT.
_PAIR_RELAY_SENT=""
# "untyped" when the relay failed without a key typed, "typed" when that is not sure.
_PAIR_RELAY_LEFT=""
_pair_relay() {
	local manager="$1" target="$2" text="$3" rc=0
	_PAIR_RELAY_WHY=""
	_PAIR_RELAY_RESIDUE=""
	_PAIR_RELAY_SENT=""
	_PAIR_RELAY_LEFT=typed
	# `send`'s confirmation ceiling (APEX_SEND_SETTLE_TICKS, 25 ticks = 5s) is
	# tuned for a human at a terminal: give up quickly and let them look at the
	# pane themselves. Here nobody is going to look, and the thing being waited
	# for — the box draining — is exactly the difference between continuing the
	# loop and disarming it. So watch for a lot longer before giving up.
	#
	# This buys more *observation*, not more typing. The retype is still gated
	# on the pane having gone completely quiet (issue #24), so a longer ceiling
	# cannot turn into a duplicate turn; it can only turn a give-up into a
	# confirmed delivery. That is what most of issue #29 was: a worker that had
	# received the relay and was busy acting on it, reported as unreachable
	# because 5s of redraw lag ran out.
	# An explicitly-set APEX_SEND_SETTLE_TICKS still wins: it is the more
	# specific knob, and silently overriding a ceiling someone tuned on purpose
	# would make the delivery path behave differently here than everywhere else
	# for no visible reason.
	local APEX_SEND_SETTLE_TICKS=${APEX_SEND_SETTLE_TICKS:-${APEX_PAIR_SETTLE_TICKS:-150}}
	# Looked up here and not only by the caller, which may have asked git and
	# GitHub things since.
	target=$(_apex_member_current "$manager" "$target")
	_deliver "$target" "apex-pair" "$text" || rc=$?
	local ev
	ev=$(jq -nc --arg s "$target" --arg text "$text" \
		--arg cleared "${APEX_SEND_CLEARED:-}" \
		--arg spliced "${APEX_SEND_SPLICED:-}" --argjson rc "$rc" \
		--arg unconf "${APEX_SEND_UNCONFIRMED:-}" \
		'{session:$s, text:$text}
		 + (if $rc != 0 then {rc:$rc} else {} end)
		 + (if $cleared != "" then {cleared_input:$cleared} else {} end)
		 + (if $spliced != "" then {spliced_onto:$spliced} else {} end)
		 + (if $unconf != "" then {unconfirmed:true} else {} end)')
	# An unconfirmed send (_send_to_pane returned 0 without ever seeing the box
	# drain, because the pane stayed busy) is delivered-enough for a human at a
	# terminal: `send` prints a NOTE and they can look. Here there is nobody to
	# look — and this used to be reported as undelivered and escalated, on the
	# fail-safe argument that a loop waiting on a partner nobody woke is a
	# silent deadlock nothing recovers from.
	#
	# That argument is right about the deadlock and wrong about the deadline.
	# The confirmation window is racing the work the relay itself triggered:
	# hand a worker N findings and the pane stays busy for as long as fixing
	# them takes, so the more substantial the review the more certain the false
	# alarm, and no fixed ceiling can outrun a quantity that scales with the
	# message's own effect (issue #49; #36 raised it 5s → 30s and it still lost
	# every race).
	#
	# So this is not a verdict, it is an unfinished observation: return 2 and
	# let the caller re-check when the pane has something new to say. The
	# fail-safe survives as a bound on the *deferral* — see _pair_defer_arm,
	# which escalates the moment the pane goes quiet with our text still in the
	# box (the reading that does mean undelivered) and, failing that, after a
	# bounded number of re-checks.
	if (( rc == 0 )) && [[ -n ${APEX_SEND_UNCONFIRMED:-} ]]; then
		_PAIR_RELAY_RESIDUE="${APEX_SEND_SPLICED:-}"
		_PAIR_RELAY_SENT="${APEX_SEND_TEXT:-$text}"
		apex_event "$manager" \
			"$(print -r -- "$ev" | jq -c '{event:"pair-relay-deferred"} + .')"
		return 2
	fi
	# 'codex queue' was not answered in time (see _send_native): codex may have the
	# message or not. Neither delivered nor failed, so the caller returns 3.
	if (( rc == 7 )); then
		apex_event "$manager" \
			"$(print -r -- "$ev" | jq -c '{event:"pair-relay-unanswered"} + .')"
		return 3
	fi
	# Without the text, as this comes again on every try.
	if (( rc == 6 )); then
		_PAIR_RELAY_LEFT=untyped
		_PAIR_RELAY_WHY="nothing was typed into that pane: ${APEX_SEND_BLOCKED:-a dialog is open there}"
		apex_event "$manager" "$(print -r -- "$ev" | jq -c --arg why "$_PAIR_RELAY_WHY" \
			'{event:"pair-relay-refused", reason:$why} + del(.text)')"
		return 4
	fi
	if (( rc )); then
		(( rc > 3 )) || _PAIR_RELAY_LEFT=untyped
		if [[ -z $_PAIR_RELAY_WHY ]]; then
			case $rc in
				5) _PAIR_RELAY_WHY="the relay was typed into that pane but never submitted; it is sitting unsent in the input box" ;;
				2|3) _PAIR_RELAY_WHY="no reachable coding agent in that pane" ;;
				*) _PAIR_RELAY_WHY="delivery to that pane failed" ;;
			esac
		fi
		apex_event "$manager" \
			"$(print -r -- "$ev" | jq -c '{event:"pair-relay-failed"} + .')"
		return 1
	fi
	apex_event "$manager" \
		"$(print -r -- "$ev" | jq -c '{event:"pair-relay"} + .')"
	return 0
}

# _pair_unanswered <manager> <sender> <target> <pr> [<what happened>] — tell the
# manager about a relay that the target may or may not have (_pair_relay's 3). The
# loop stays armed with the turn passed on, so it carries on by itself if the target
# did get it. If not, no transition will ever say so, which is why this does.
_pair_unanswered() {
	local what="${5:-}"
	[[ -n $what ]] || what="'codex queue' did not answer while relaying to $3 on PR #$4. codex may have the message, so it was not typed as well"
	apex_member_merge "$1" "$2" "$(jq -nc --arg m \
		"PAIRED REVIEW UNCONFIRMED: ${what}, and the loop stays armed. If $3 is working, nothing is needed. If it is idle, send it the message, which the event log has as pair-relay-unanswered." \
		'{pair_message:$m, pinged_seq:-1}')"
}

# _pair_rollback <manager> <member> <pair> <round> <turn> [untyped]
#
# Undo the pair state written ahead of a relay that then failed to deliver.
# The pre-write is deliberate (it must not race the wake-up it causes), so the
# undelivered case is the one that has to clean up after it.
#
# Back to the reviewer's turn, it was the findings that the worker did not get.
# pair_undelivered says so to `pair-resume`, which sends those: "untyped", or
# "typed" if they may be in the worker's input box.
_pair_rollback() {
	local manager="$1" round="$4" turn="$5" m
	for m in "$2" "$3"; do
		[[ -n $m ]] || continue
		apex_member_merge "$manager" "$m" "$(jq -nc \
			--argjson r "$round" --arg t "$turn" --arg left "${6:-typed}" \
			'{pair_round:$r, pair_turn:$t, pair_undelivered:(if $t == "reviewer" then $left else "" end)}')"
	done
}

# _pair_undelivered <manager> <sender> <target> <round> <turn> [<since>] — a relay
# did not get through, for the reason in _PAIR_RELAY_WHY: take back the state that
# was written ahead of it, and hand the loop over. <round> and <turn> are those from
# before it, <since> when it was first tried.
_pair_undelivered() {
	local manager="$1" from="$2" pair="$3" round="$4" turn="$5" why="$_PAIR_RELAY_WHY" msg pr
	local -i mins=0
	[[ -z ${6:-} ]] || mins=$(( ($(date +%s) - $6) / 60 ))
	(( ! mins )) || why+=" (tried again for ${mins} min)"
	_pair_rollback "$manager" "$from" "$pair" "$round" "$turn" "$_PAIR_RELAY_LEFT"
	pr=$(apex_member_get "$manager" "$from" pair_pr)
	if [[ $turn == reviewer ]]; then
		msg="could not deliver the reviewer's $(apex_member_get "$manager" "$from" verdict_findings) finding(s) on PR #${pr} to the worker ($pair) — ${why}. Once that is seen to, 'tmux-apex.sh pair-resume ${from}' sends them again, without another review."
	else
		msg="the reviewer ($pair) could not be reached for round ${round} on PR #${pr} — ${why}."
	fi
	_pair_escalate "$manager" "$from" stuck "PAIRED REVIEW STUCK: $msg"
}

# ─── deferred relays (issue #49) ─────────────────────────────────────
#
# "The box still holds our relay" is two different facts wearing one face, and
# only one of them is worth waking a human for:
#
#   box holds our text + pane has gone quiet     → nobody took it. Escalate.
#   box holds our text + pane still repainting   → an agent is working on what
#                                                  we just sent, and the box is
#                                                  simply behind. Look again.
#
# The send path already tells them apart (it will not retype into a repainting
# pane — issue #24), but the relay used to collapse both into "undelivered"
# because it had nowhere to put an unfinished observation. This is that place.
#
# A deferral is recorded on *both* halves rather than only on the sender, so
# either member's next idle transition can settle it (see _cmd_settle) — the
# cheap version of #29's proposed watcher, riding transitions the loop already
# gets instead of adding a poller. A timer is armed as well, because the case
# that matters most produces no transitions at all: if the relay really was
# never submitted, the partner never runs a turn, and a deferral waiting on its
# transition would wait forever. Between them the bound is real, which is the
# fail-safe argument #36 made, honoured with a deadline measured in "the pane
# went quiet" rather than in seconds.
#
# A relay that was refused with nothing typed (issue #184) is kept in the same
# record and looked at by the same triggers, as pair_defer_kind "untyped". There is
# no box to read then: each look sends it again (_pair_defer_resend).
APEX_PAIR_DEFER_SECS=${APEX_PAIR_DEFER_SECS:-30}
APEX_PAIR_DEFER_MAX_CHECKS=${APEX_PAIR_DEFER_MAX_CHECKS:-20}
APEX_PAIR_DEFER_IDLE_TICKS=${APEX_PAIR_DEFER_IDLE_TICKS:-10}
# How many times a transition may be handed back because another trigger held
# the decision. The chain does terminate on its own in the cases contention
# actually creates — a clamped section, a killed holder whose flock the kernel
# drops, a member that takes another turn and fails the seq guard — but a lock
# held by a process that is alive and wedged has none of those, and this file
# argues the case for a bound at length. The deferral got one; the retry that
# rides it should too, and running out should say so rather than go quiet.
APEX_SETTLE_LOCK_RETRIES=${APEX_SETTLE_LOCK_RETRIES:-5}

# _pair_defer_knobs — clamp the four knobs that bound the deferral, into
# _PAIR_DEFER_SECS, _PAIR_DEFER_MAX, _PAIR_DEFER_TICKS and _PAIR_DEFER_RETRIES.
#
# None of them is trusted, for the reason _send_to_pane spells out for its own ticks:
# a knob that silently switches off the bound it exists to tune is worse than a
# knob that is ignored. `SECS=0` fires `run-shell -d 0` immediately and burns
# the whole re-check budget in seconds; a non-numeric value makes `run-shell`
# error, and the `|| true` there swallows it, so there is no timer at all —
# which removes the bound on precisely the case the header calls the important
# one, a relay that was never submitted and so generates no transitions to ride.
# `MAX_CHECKS=0` makes the first re-check the last, i.e. the feature off.
# Warn rather than _die: this runs on the relay path, and a defaulted bound
# beats refusing to adjudicate.
_pair_defer_knobs() {
	_PAIR_DEFER_SECS=${APEX_PAIR_DEFER_SECS}
	_PAIR_DEFER_MAX=${APEX_PAIR_DEFER_MAX_CHECKS}
	if [[ $_PAIR_DEFER_SECS != <-> ]] || (( _PAIR_DEFER_SECS < 1 )); then
		print -u2 "tmux-apex: APEX_PAIR_DEFER_SECS='${APEX_PAIR_DEFER_SECS}' is not a positive integer; using 30"
		_PAIR_DEFER_SECS=30
	fi
	if [[ $_PAIR_DEFER_MAX != <-> ]] || (( _PAIR_DEFER_MAX < 1 )); then
		print -u2 "tmux-apex: APEX_PAIR_DEFER_MAX_CHECKS='${APEX_PAIR_DEFER_MAX_CHECKS}' is not a positive integer; using 20"
		_PAIR_DEFER_MAX=20
	fi
	# The sample length gets the same treatment, and defaults *up*: clamping a
	# bad value to 1 leaves a single 0.2s frame deciding "nobody took the
	# relay", so one quiet gap between tokens rolls the round back and
	# escalates — the failure this whole path removes, reintroduced by the
	# guard meant to prevent it.
	_PAIR_DEFER_TICKS=${APEX_PAIR_DEFER_IDLE_TICKS}
	if [[ $_PAIR_DEFER_TICKS != <-> ]] || (( _PAIR_DEFER_TICKS < 1 )); then
		print -u2 "tmux-apex: APEX_PAIR_DEFER_IDLE_TICKS='${APEX_PAIR_DEFER_IDLE_TICKS}' is not a positive integer; using 10"
		_PAIR_DEFER_TICKS=10
	fi
	# The sample runs inside the lock, so its length has to stay under the wait
	# a second trigger is willing to serve: at five 0.2s frames per second a
	# sample of APEX_LOCK_WAIT × 5 ticks or more guarantees the waiter times
	# out, which is the "an idle threshold above the ceiling can never be
	# reached" relationship _send_to_pane clamps for its own two ticks. A
	# timeout is recoverable now (see _cmd_settle), but a knob that makes it
	# the certain outcome is still a knob that switches the loop off.
	local -i wait_ceiling
	wait_ceiling=${APEX_LOCK_WAIT:-5}
	(( wait_ceiling < 1 )) && wait_ceiling=1
	(( wait_ceiling = wait_ceiling * 5 - 1 ))
	if (( _PAIR_DEFER_TICKS > wait_ceiling )); then
		print -u2 "tmux-apex: APEX_PAIR_DEFER_IDLE_TICKS='${APEX_PAIR_DEFER_IDLE_TICKS}' would outlast APEX_LOCK_WAIT='${APEX_LOCK_WAIT:-5}'; using ${wait_ceiling}"
		_PAIR_DEFER_TICKS=$wait_ceiling
	fi
	# And the hand-back bound, which is read into arithmetic where a
	# non-numeric, empty or negative value all evaluate as 0 — making the
	# *first* contention, the ordinary sub-five-second kind, spend the
	# transition and report a wedged lock. That is this comment's own argument
	# turned on the newest member of the family.
	_PAIR_DEFER_RETRIES=${APEX_SETTLE_LOCK_RETRIES}
	if [[ $_PAIR_DEFER_RETRIES != <-> ]] || (( _PAIR_DEFER_RETRIES < 1 )); then
		print -u2 "tmux-apex: APEX_SETTLE_LOCK_RETRIES='${APEX_SETTLE_LOCK_RETRIES}' is not a positive integer; using 5"
		_PAIR_DEFER_RETRIES=5
	fi
}

# _pair_defer_write <manager> <from> <pair> <target> <prev-round> <prev-turn> <text> <residue> <checks> [<kind>]
#
# Write the record to both halves. Shared by the arm and the re-arm so the two
# cannot disagree about which fields make up a deferral, and so a re-check that
# defers again updates the same set of members the arm wrote.
#
# pair_defer_at is when the text was typed, or first refused, so only the arm
# (<checks> 0) sets it.
_pair_defer_write() {
	local manager="$1" from="$2" pair="$3" target="$4"
	local prev_round="$5" prev_turn="$6" text="$7" residue="$8" checks="$9" kind="${10:-}"
	local rec
	rec=$(jq -nc --arg t "$target" --arg text "$text" --arg res "$residue" \
		--arg from "$from" --arg pair "$pair" --arg pt "$prev_turn" --arg kind "$kind" \
		--argjson pr "${prev_round:-1}" --argjson n "${checks:-0}" \
		--argjson now "$(date +%s)" \
		'{pair_defer_target:$t, pair_defer_text:$text, pair_defer_residue:$res,
		  pair_defer_from:$from, pair_defer_pair:$pair,
		  pair_defer_prev_round:$pr, pair_defer_prev_turn:$pt,
		  pair_defer_checks:$n, pair_defer_kind:$kind}
		 + (if $n == 0 then {pair_defer_at:$now} else {} end)')
	_pair_defer_mark "$manager" "$from" "$pair" "$rec"
}

# _pair_defer_mark <manager> <from> <pair> <json> — change the record on both halves.
_pair_defer_mark() {
	local m
	for m in "$2" "$3"; do
		[[ -n $m ]] || continue
		apex_member_merge "$1" "$m" "$4"
	done
}

# _pair_defer_arm <manager> <from> <pair> <target> <prev-round> <prev-turn> <text> [residue]
#
# Record an unconfirmed relay for later adjudication and schedule the first
# re-check. The pair state stays *advanced*: on the evidence available the
# relay most likely landed, and rolling the round back here would undo a round
# that is probably running. The rollback belongs on the path that concludes it
# did not land — _pair_defer_settle, which is why the pre-relay round and turn
# are carried in the record.
_pair_defer_arm() {
	local manager="$1" from="$2" pair="$3" target="$4"
	local prev_round="$5" prev_turn="$6" text="$7" residue="${8:-}"
	# Match what actually reached the box, not what the caller composed:
	# _send_to_pane collapses newlines to spaces before typing, and a
	# re-check that compares the box against the uncollapsed message never
	# recognises its own text — so every deferral would resolve as "the box
	# drained", which is the false confirmation this whole path exists to avoid.
	text=${text//$'\n'/ }
	text=${text//$'\r'/ }

	_pair_defer_write "$manager" "$from" "$pair" "$target" \
		"$prev_round" "$prev_turn" "$text" "$residue" 0
	apex_event "$manager" "$(jq -nc --arg s "$from" --arg t "$target" \
		'{event:"pair-relay-deferred-armed", session:$s, target:$t}')"
	_pair_defer_schedule "$manager" "$from"
}

# _pair_defer_hold <manager> <from> <pair> <prev-round> <prev-turn> <text>
#
# Keep a relay that was refused with nothing typed (_pair_relay's 4), to be sent
# again (_pair_defer_resend). The pair state stays advanced here too: the turn of
# the half that sent it is over either way.
_pair_defer_hold() {
	_pair_defer_write "$1" "$2" "$3" "$3" "$4" "$5" "$6" "" 0 untyped
	_pair_defer_schedule "$1" "$2"
}

# _pair_held_note <what> — tell who ran the command about a relay that is held.
_pair_held_note() {
	local _PAIR_DEFER_SECS _PAIR_DEFER_MAX _PAIR_DEFER_TICKS _PAIR_DEFER_RETRIES
	_pair_defer_knobs
	print -ru2 -- "tmux-apex: ${_PAIR_RELAY_WHY}."
	print -ru2 -- "  Nothing is lost: $1 will be sent once that has passed. It is tried for"
	print -ru2 -- "  $(( (_PAIR_DEFER_SECS * _PAIR_DEFER_MAX + 59) / 60 )) min, and then the loop is reported as stuck."
}

# _pair_defer_schedule <manager> <member> — next re-check, deferred inside the
# tmux server the way _record_status defers _settle, so nothing here has to
# outlive a hook process or hold a sleeping watcher open.
_pair_defer_schedule() {
	local manager="$1" member="$2" attempt="${3:-0}"
	local _PAIR_DEFER_SECS _PAIR_DEFER_MAX _PAIR_DEFER_TICKS _PAIR_DEFER_RETRIES
	_pair_defer_knobs
	tmux run-shell -b -d "$_PAIR_DEFER_SECS" "$(_apex_quiet "$manager" _pair-defer-check \
		"${(q-)SELF} _pair-defer-check ${(q-)member} ${(q-)manager} ${attempt}")" 2>/dev/null || true
}

# _pair_defer_clear <manager> <member> — drop the record from every half.
#
# The record names its own members, so clear by those rather than by which half
# happened to call: pair_defer_pair is the *target*, identical in both files, so
# deriving "the other one" from it clears the caller twice and leaves the sender
# armed — and a sender still armed after its relay was confirmed goes on to
# re-check a resolved relay and can roll back a round that landed.
_pair_defer_clear() {
	local manager="$1" member="$2" m x
	local -a members
	# Read each name into a variable and append it explicitly. Letting an
	# unquoted substitution drop the empties would also split on IFS, and a
	# member id is `<session>:<pane>` with no validation anywhere — a tmux
	# session name with a space in it would split into two ids that both miss
	# the file guard below, which is round 1's symptom for a legal input.
	members=("$member")
	for x in pair_defer_from pair_defer_pair pair; do
		m=$(apex_member_get "$manager" "$member" "$x" 2>/dev/null)
		[[ -n $m ]] || continue
		(( ${members[(Ie)$m]} )) && continue
		members+=("$m")
	done
	for m in "${members[@]}"; do
		apex_member_merge "$manager" "$m" \
			'{"pair_defer_target":"","pair_defer_text":"","pair_defer_residue":"",
			  "pair_defer_from":"","pair_defer_pair":"","pair_defer_prev_turn":"",
			  "pair_defer_prev_round":0,"pair_defer_checks":0,"pair_defer_kind":""}'
	done
}

# _pair_defer_lock <manager> <member> — the lock that a deferral is decided under.
# Keyed on the deferral's sender, which both halves carry identically, so it
# excludes the two triggers of *this* deferral and no others: with one lock per
# manager an unrelated pair's re-check would queue behind a sample it has no stake
# in, and every added pair would widen _pair_defer_settle's timeout window for all.
_pair_defer_lock() {
	local key
	key=$(apex_member_get "$1" "$2" pair_defer_from 2>/dev/null)
	[[ -n $key ]] || key="$2"
	print -r -- "$APEX_ROOT/$1/.pair-defer-${key//[^A-Za-z0-9_-]/_}.lock"
}

# _pair_defer_cancel <manager> <member> [<kind>] — drop the record for a command that
# decides the loop anew, such as `pair-resume`. Under the lock, as its relay may be on
# its way at this moment. 1 when that could not be had, and 2 when the record is not
# of <kind> any more: then nothing was dropped.
_pair_defer_cancel() {
	setopt localoptions no_err_return
	local lock rc=0
	[[ -n $(apex_member_get "$1" "$2" pair_defer_target) ]] || return 0
	lock=$(_pair_defer_lock "$1" "$2")
	apex_lock_acquire "$lock" || return 1
	if (( $# < 3 )) || [[ $(apex_member_get "$1" "$2" pair_defer_kind) == "$3" ]]; then
		_pair_defer_clear "$1" "$2"
	else
		rc=2
	fi
	apex_lock_release "$lock"
	return $rc
}

# _pair_defer_sender <manager> <member> — who sent the relay deferred on
# <member>, or <member> itself once the sender's record is gone: the PR number
# and the message have to come from, and go to, a record that is there.
_pair_defer_sender() {
	local from
	from=$(apex_member_get "$1" "$2" pair_defer_from 2>/dev/null)
	[[ -n $from ]] && apex_member_exists "$1" "$from" || from="$2"
	print -r -- "$from"
}

# _pair_defer_wedged <manager> <member> <attempts> — the hand-back bound ran out.
#
# Every other way a deferral runs out ends in _pair_escalate, and this one has
# to as well: an events.jsonl line is not something `pending` hands a human in
# words, and on the timer side nothing else was left armed at all, so the loop
# read as one that simply went quiet. The message names the lock rather than the
# pane, because that is the whole distinction — nobody ever got to look at the
# pane. The round is left where it is for the same reason the MAX_CHECKS
# hand-over leaves it: nothing here observed the target, so there is no evidence
# a round is not running. The record is cleared because no trigger will look at
# it again once the chain has stopped.
_pair_defer_wedged() {
	setopt localoptions no_err_return
	local manager="$1" member="$2" attempts="$3" from pr
	from=$(_pair_defer_sender "$manager" "$member")
	pr=$(apex_member_get "$manager" "$from" pair_pr 2>/dev/null)
	apex_event "$manager" "$(jq -nc --arg s "$member" --argjson n "$attempts" \
		'{event:"pair-defer-lock-wedged", session:$s, attempts:$n}')" 2>/dev/null
	_pair_defer_clear "$manager" "$member"
	_pair_escalate "$manager" "$from" stuck \
		"PAIRED REVIEW STUCK: a deferred relay on PR #${pr} could not be adjudicated after ${attempts} attempts, because another check held its lock every time. This is a stuck lock, not a stuck pane — nothing ever got to look at the pane, so the round was left as it is. Read the panes to see where the loop actually got to, then 'pair-resume' this member."
}

# _pair_defer_settle <manager> <member> [timer]
#
# Adjudicate the deferred relay recorded on <member>, if any. `timer` when its own
# timer asks, and not the end of a member's turn.
#
# Returns 0 when there is nothing outstanding — no record, or one this call
# resolved as delivered — so the caller can carry on with the normal loop; 1
# when the deferral consumed the moment, by deferring again or by escalating;
# and 3 when another trigger holds the decision, which the caller must hand
# back rather than treat as either.
#
# The whole adjudication runs under one lock, not just the read. A deferral has
# two independent triggers by design — the timer and either half's idle
# transition — and deciding one is a read-modify-write across a sampling window
# the target finishing its relayed work is exactly likely to land inside. The
# record therefore stays in state until a terminal decision is written, which
# is what makes it durable: hook processes are killed freely (see the threat
# model in apex-state.sh), and a claim held only in shell variables would take
# the deferral with it, leaving the round advanced and no timer pending — the
# silent deadlock the bound exists to prevent. A second trigger that cannot get
# the lock returns 1 and skips its turn rather than falling through to
# _pair_advance, because "relay and flip the turn while the holder is about to
# roll the round back" is worse than the double escalation the lock removes.
_pair_defer_settle() {
	setopt localoptions no_err_return
	local manager="$1" member="$2" lock rc
	# Nothing to serialise if there is no record; the recheck under the lock is
	# what decides, so this only keeps the uncontended common path cheap.
	[[ -n $(apex_member_get "$manager" "$member" pair_defer_target 2>/dev/null) ]] || return 0
	lock=$(_pair_defer_lock "$manager" "$member")
	if ! apex_lock_acquire "$lock"; then
		# Recorded rather than silent, the way _apex_authority_set records its
		# own: an unexplained skip here reads as a lost deferral, and if this
		# ever falls through to an unlocked write the duplicate escalation that
		# follows needs something in the log pointing at why.
		apex_event "$manager" "$(jq -nc --arg s "$member" \
			'{event:"lock_timeout", file:"pair-defer.lock", session:$s}')" 2>/dev/null
		# 3, not 1: the caller has to be able to tell "another trigger is
		# deciding, hand this transition back" from "decided, nothing to
		# advance on". Dropping it outright would leave nothing driving the
		# loop, since the lock holder's own re-check chain is the only other
		# thing armed and a sample that outlasts the wait makes the timeout the
		# rule rather than the exception.
		return 3
	fi
	_pair_defer_adjudicate "$manager" "$member" "${3:-}"
	rc=$?
	apex_lock_release "$lock"
	return $rc
}

# _pair_pr_over <manager> <member> <pr> — "merged" or "closed" when the PR is. 1 when
# it is open, or when that cannot be told: an outage is not to stop the loop.
_pair_pr_over() {
	local wt state
	wt=$(apex_member_get "$1" "$2" worktree)
	[[ -n $3 && -n $wt && -d $wt ]] || return 1
	state=$(cd "$wt" && _bounded "$APEX_PAIR_HEAD_TIMEOUT" gh pr view "$3" --json state --jq .state) || return 1
	[[ $state == (MERGED|CLOSED) ]] && print -r -- "${(L)state}"
}

# _pair_defer_resend <manager> <member> [timer] — _pair_defer_adjudicate for a relay
# that was refused with nothing typed: send it, once, if it is still wanted. Same
# return contract.
#
# Only the looks of the timer count towards the limit, and arm the next one. A
# member's idle looks in between, with that timer still to come.
#
# The record says "sending" from before the first key until the outcome is known.
# One that is found like that is from a process that was killed in between, or that
# lost the lock. Whether its message arrived cannot be told, so it is not sent again.
_pair_defer_resend() {
	setopt localoptions no_err_return
	local manager="$1" member="$2" timer="${3:-}"
	local from pair sender prev_round prev_turn text since pr over seq m other gone="" reaping=""
	local turn=worker what="the reviewer's findings"
	local -i round checks rrc=0
	seq=$(apex_member_get "$manager" "$member" seq)
	# As recorded, unlike the sender: one that was reaped is a reason not to send.
	from=$(apex_member_get "$manager" "$member" pair_defer_from)
	pair=$(apex_member_get "$manager" "$member" pair_defer_pair)
	sender=$(_pair_defer_sender "$manager" "$member")
	prev_round=$(apex_member_get "$manager" "$member" pair_defer_prev_round)
	[[ $prev_round == <-> ]] || prev_round=1
	prev_turn=$(apex_member_get "$manager" "$member" pair_defer_prev_turn)
	text=$(apex_member_get "$manager" "$member" pair_defer_text)
	since=$(apex_member_get "$manager" "$member" pair_defer_at)
	checks=$(apex_member_get "$manager" "$member" pair_defer_checks)
	pr=$(apex_member_get "$manager" "$member" pair_pr)
	# The state that was written ahead of it.
	round=$prev_round
	if [[ $prev_turn == reviewer ]]; then
		(( round += 1 ))
	else
		turn=reviewer what="the request for a review"
	fi

	if [[ $(apex_member_get "$manager" "$member" pair_defer_kind) == sending ]]; then
		_pair_defer_clear "$manager" "$member"
		apex_event "$manager" "$(jq -nc --arg s "$pair" --arg text "$text" \
			'{event:"pair-relay-unanswered", session:$s, text:$text, interrupted:true}')"
		_pair_unanswered "$manager" "$sender" "$pair" "$pr" \
			"apex was interrupted while it sent $what on PR #$pr to $pair. It may have arrived, so it is not sent again"
		return 1
	fi

	if over=$(_pair_pr_over "$manager" "$member" "$pr"); then
		_pair_defer_clear "$manager" "$member"
		_pair_escalate "$manager" "$sender" complete \
			"PAIRED REVIEW OVER: PR #${pr} was ${over} while ${what} waited until something could be typed into the pane of ${pair}. Nothing was sent, and the loop has ended."
		return 1
	fi

	_pair_defer_mark "$manager" "$from" "$pair" '{"pair_defer_kind":"sending"}'
	# Only now, so that what changes from here on is seen after the relay.
	for m other in "$from" "$pair" "$pair" "$from"; do
		if ! apex_member_exists "$manager" "$m"; then
			gone=$m
		elif [[ $(apex_member_key "$manager" "$(apex_member_get "$manager" "$m" pair)") \
				!= "$(apex_member_key "$manager" "$other")" \
			|| $(apex_member_get "$manager" "$m" pair_state) != active \
			|| $(apex_member_get "$manager" "$m" pair_round) != "$round" \
			|| $(apex_member_get "$manager" "$m" pair_turn) != "$turn" ]]; then
			_pair_defer_clear "$manager" "$member"
			apex_event "$manager" "$(jq -nc --arg s "$pair" --arg text "$text" \
				'{event:"pair-relay-dropped", session:$s, text:$text, reason:"the loop has moved on"}')"
			return 0
		elif jq -e "$_APEX_REPORTABLE_JQ"'reaping' "$(apex_member_file "$manager" "$m")" >/dev/null 2>&1; then
			reaping=$m
		fi
	done
	if [[ -n $gone ]]; then
		_pair_defer_clear "$manager" "$member"
		_pair_rollback "$manager" "$from" "$pair" "$prev_round" "$prev_turn" untyped
		_pair_escalate "$manager" "$sender" stuck \
			"PAIRED REVIEW STUCK: ${what} on PR #${pr} waited until something could be typed into the pane of ${pair}, and ${gone} is no longer a member. Nothing was sent, and the loop cannot continue on its own."
		return 1
	fi

	if [[ -n $reaping ]]; then
		_PAIR_RELAY_WHY="${reaping} is being reaped" _PAIR_RELAY_LEFT=untyped rrc=4
	elif [[ $(apex_member_get "$manager" "$member" pair_defer_kind) != sending ]]; then
		_PAIR_RELAY_WHY="the record of ${member} cannot be written" _PAIR_RELAY_LEFT=untyped rrc=4
	else
		_pair_relay "$manager" "$pair" "$text" || rrc=$?
		# Unlinked or resumed meanwhile, which has decided it.
		[[ $(apex_member_get "$manager" "$member" pair_defer_kind) == sending ]] || return 1
	fi
	[[ -z $timer ]] || (( checks += 1 ))
	if (( rrc == 4 && checks < _PAIR_DEFER_MAX )); then
		_pair_defer_mark "$manager" "$from" "$pair" \
			"{\"pair_defer_kind\":\"untyped\",\"pair_defer_checks\":$checks}"
		[[ -z $timer ]] || _pair_defer_schedule "$manager" "$member"
	elif (( rrc == 2 )); then
		_pair_defer_arm "$manager" "$from" "$pair" "$pair" \
			"$prev_round" "$prev_turn" "$_PAIR_RELAY_SENT" "$_PAIR_RELAY_RESIDUE"
	else
		_pair_defer_clear "$manager" "$member"
		if (( rrc == 3 )); then
			_pair_unanswered "$manager" "$from" "$pair" "$pr"
			return 1
		elif (( rrc )); then
			# Any other failure _pair_relay has logged.
			(( rrc != 4 )) || apex_event "$manager" "$(jq -nc --arg s "$pair" --arg text "$text" \
				--arg why "$_PAIR_RELAY_WHY" '{event:"pair-relay-failed", session:$s, text:$text, reason:$why}')"
			_pair_undelivered "$manager" "$from" "$pair" "$prev_round" "$prev_turn" "$since"
			return 1
		fi
	fi
	# A half that went idle while the loop goes on is no news for the manager. What it
	# has done since is: the relay may have woken it, and it may be at a question.
	[[ -n $timer || -z $seq ]] \
		|| apex_member_merge_cas "$manager" "$member" "{\"pinged_seq\":$seq}" seq "$seq" || true
	return 1
}

# _pair_defer_adjudicate <manager> <member> [timer] — _pair_defer_settle's body, run
# with the pair-defer lock held. Same return contract.
_pair_defer_adjudicate() {
	setopt localoptions no_err_return
	local manager="$1" member="$2"
	local target text residue from pair prev_round prev_turn
	local _PAIR_DEFER_SECS _PAIR_DEFER_MAX _PAIR_DEFER_TICKS _PAIR_DEFER_RETRIES
	_pair_defer_knobs

	target=$(apex_member_get "$manager" "$member" pair_defer_target 2>/dev/null)
	[[ -n $target ]] || return 0
	if [[ -n $(apex_member_get "$manager" "$member" pair_defer_kind 2>/dev/null) ]]; then
		_pair_defer_resend "$manager" "$member" "${3:-}"
		return
	fi
	text=$(apex_member_get "$manager" "$member" pair_defer_text 2>/dev/null)
	residue=$(apex_member_get "$manager" "$member" pair_defer_residue 2>/dev/null)
	from=$(_pair_defer_sender "$manager" "$member")
	pair=$(apex_member_get "$manager" "$member" pair_defer_pair 2>/dev/null)
	prev_round=$(apex_member_get "$manager" "$member" pair_defer_prev_round 2>/dev/null)
	prev_turn=$(apex_member_get "$manager" "$member" pair_defer_prev_turn 2>/dev/null)
	local -i checks
	checks=$(apex_member_get "$manager" "$member" pair_defer_checks 2>/dev/null)
	[[ $prev_round == <-> ]] || prev_round=1

	local pr; pr=$(apex_member_get "$manager" "$from" pair_pr 2>/dev/null)

	# A partner that has gone away answers the question outright, and it is the
	# one answer that cannot improve by waiting.
	# So does one that was given a new pane since (`recover`, `relink`): the text
	# was typed into the old one, and the new one's empty box would read as
	# "submitted". One that was only renamed is still in the pane it was typed into.
	target=$(_apex_member_current "$manager" "$target")
	local since typed
	since=$(apex_member_get "$manager" "$target" pane_since 2>/dev/null)
	typed=$(apex_member_get "$manager" "$member" pair_defer_at 2>/dev/null)
	if ! _member_reachable "$manager" "$target" || ! apex_member_exists "$manager" "$target" \
		|| [[ -n $since && $since -ge ${typed:-0} ]]; then
		_pair_defer_clear "$manager" "$member"
		_pair_rollback "$manager" "$from" "$pair" "$prev_round" "$prev_turn"
		_pair_escalate "$manager" "$from" stuck \
			"PAIRED REVIEW STUCK: a relay on PR #${pr} was left unconfirmed while its target pane ($target) was busy, and that session has since gone or moved to a new pane. Whatever it was working on is not coming back to this loop."
		return 1
	fi

	local pane; pane=$(_agent_pane "$target" 2>/dev/null)
	if [[ -z $pane ]]; then
		_pair_defer_clear "$manager" "$member"
		_pair_rollback "$manager" "$from" "$pair" "$prev_round" "$prev_turn"
		_pair_escalate "$manager" "$from" stuck \
			"PAIRED REVIEW STUCK: a relay on PR #${pr} was left unconfirmed, and ${target} no longer has a reachable agent pane to re-check."
		return 1
	fi

	# One capture answers both halves of the question about the same instant,
	# for the reason _box_line_of exists. The first capture is iteration 0 of
	# the sample rather than a block of its own: "the box drained" is the same
	# conclusion whether it is true on arrival or two ticks in, and stating it
	# once is what stops the two readings drifting apart.
	local -i ticks=$_PAIR_DEFER_TICKS static=0 j
	local sig sig0 box
	sig0=$(_pane_activity_sig "$pane" 2>/dev/null)
	box=$(_box_line_of "$sig0")
	for (( j = 0; j <= ticks; j++ )); do
		if (( j > 0 )); then
			sleep 0.2
			sig=$(_pane_activity_sig "$pane" 2>/dev/null)
			box=$(_box_line_of "$sig")
		fi
		if ! _box_pending "$box" "$text" "$residue"; then
			# The box drained. The relay was submitted after all — which is what
			# the busy pane was weak evidence for all along — so this is an
			# ordinary delivery that took longer to prove than the window allowed.
			_pair_defer_clear "$manager" "$member"
			apex_event "$manager" "$(jq -nc --arg s "$target" --arg text "$text" \
				--argjson n "$checks" \
				'{event:"pair-relay", session:$s, text:$text,
				  confirmed_late:true, defer_checks:$n}')"
			return 0
		fi
		if (( j > 0 )); then
			if [[ $sig == "$sig0" ]]; then
				(( static += 1 ))
			else
				sig0="$sig"; static=0
			fi
		fi
	done

	if (( static >= ticks )); then
		# Our text in the box and not one cell changed for the whole sample:
		# this is the reading that means something. Nobody took the relay.
		_pair_defer_clear "$manager" "$member"
		_pair_rollback "$manager" "$from" "$pair" "$prev_round" "$prev_turn"
		_pair_escalate "$manager" "$from" stuck \
			"PAIRED REVIEW STUCK: the relay on PR #${pr} is still sitting unsent in ${target}'s input box, and that pane has now been completely idle with it there — so it was never submitted and the partner was never woken. Read the pane, submit or clear the box, then 'pair-resume' this member."
		return 1
	fi

	(( checks += 1 ))
	if (( checks >= _PAIR_DEFER_MAX )); then
		# Still busy, but a deferral with no floor is the silent deadlock #36
		# refused to allow. Hand it over saying exactly that, and say which of
		# the two readings ran out — a pane that never stopped working is a
		# different thing to explain than a pane that stalled.
		_pair_defer_clear "$manager" "$member"
		_pair_escalate "$manager" "$from" stuck \
			"PAIRED REVIEW STUCK: a relay on PR #${pr} has been unconfirmed for ${checks} re-checks — ${target}'s pane has been busy with our text in its input box the whole time and never went quiet. It is most likely working on the relay and the box is just stale, so read the pane before doing anything: if it is working, let it finish and push, then 'pair-resume'. The round was not rolled back, because a round is most likely running."
		return 1
	fi

	# Still busy: count the re-check on the same two halves the arm wrote to,
	# through the same writer, so the record cannot mean one thing here and
	# another there.
	_pair_defer_write "$manager" "$from" "$pair" "$target" \
		"$prev_round" "$prev_turn" "$text" "$residue" "$checks"
	apex_event "$manager" "$(jq -nc --arg s "$target" --argjson n "$checks" \
		'{event:"pair-relay-still-deferred", session:$s, defer_checks:$n}')"
	_pair_defer_schedule "$manager" "$member"
	# Consume the ping on the way out. A deferral that is still deferring is
	# nothing for the manager to act on — waking it once per re-check would be
	# the same per-round tax as the false escalations, paid in a different
	# currency. The durable record is the pair-relay-still-deferred event.
	local seq
	seq=$(apex_member_get "$manager" "$member" seq); [[ -n $seq ]] || seq=0
	apex_member_merge "$manager" "$member" \
		"$(jq -nc --argjson s "$seq" '{pinged_seq:$s}')"
	return 1
}

# _pair-defer-check <member> <manager> — internal, fired by run-shell -d and by
# `_settle` on either half's idle transition.
_cmd_pair_defer_check() {
	local member="$1" manager="$2"
	local -i attempt=${3:-0}
	[[ -n $member && -n $manager ]] || return 0
	APEX_SESSION="$manager"
	local now m
	now=$(apex_member_key "$manager" "$member")
	if [[ $now != "$member" ]]; then
		# The sender got a timer under its new key when it moved (_apex_pair_rekey).
		[[ $(apex_member_get "$manager" "$now" pair_defer_from) != "$now" ]] || return 0
		member=$now
	elif ! apex_member_exists "$manager" "$member"; then
		# Its record was removed (`reap`), and this timer is all that is left to
		# decide the relay it sent: the half that was to get it may be idle, and
		# would then never come to it. So go on from that one.
		for m in ${(f)"$(apex_members "$manager")"}; do
			[[ $(apex_member_get "$manager" "$m" pair_defer_from) == "$member" ]] && now=$m && break
		done
		[[ $now != "$member" ]] || return 0
		member=$now
	fi
	local rc=0
	_pair_defer_settle "$manager" "$member" timer || rc=$?
	# Contended: the timer chain is one of the two triggers, so returning here
	# would end it and leave the deferral riding transitions alone. Re-arm it,
	# under the same bound as _cmd_settle's hand-back and for the same reason —
	# these attempts observed nothing, so pair_defer_checks deliberately does
	# not count them and cannot serve as the bound. A re-check that gets the
	# lock re-arms with the count reset, since that chain is bounded by
	# APEX_PAIR_DEFER_MAX_CHECKS instead.
	if (( rc == 3 )); then
		(( attempt += 1 ))
		local _PAIR_DEFER_SECS _PAIR_DEFER_MAX _PAIR_DEFER_TICKS _PAIR_DEFER_RETRIES
		_pair_defer_knobs
		if (( attempt > _PAIR_DEFER_RETRIES )); then
			_pair_defer_wedged "$manager" "$member" "$attempt"
		else
			_pair_defer_schedule "$manager" "$member" "$attempt"
		fi
	fi
	return 0
}

# _pair_escalate <manager> <member> <state> <message>
#
# Terminal state for the loop: mark both halves, then make the *worker* the
# member the manager is told about (it owns the PR) with pinged_seq reset so
# `pending` is guaranteed to surface it once, even if this member's current
# seq was already delivered.
_pair_escalate() {
	local manager="$1" member="$2" state="$3" msg="$4"
	local pair worker other
	member=$(apex_member_key "$manager" "$member")
	# The message never goes only to a record that is gone (reaped): a half that
	# still names it takes its place. With none left, the event below is all there
	# is.
	if ! apex_member_exists "$manager" "$member"; then
		for other in ${(f)"$(apex_members "$manager")"}; do
			if [[ $(apex_member_get "$manager" "$other" pair) == "$member" ]]; then
				member=$other
				break
			fi
		done
	fi
	pair=$(apex_member_get "$manager" "$member" pair) || pair=""
	if [[ $(apex_member_get "$manager" "$member" pair_role) == worker ]]; then
		worker="$member"
	else
		worker="$pair"
	fi
	# A half whose record is gone is not
	# created again, and the message goes to the one that is left.
	[[ -n $worker ]] && apex_member_exists "$manager" "$worker" || worker="$member"

	local m
	for m in "$member" "$pair"; do
		[[ -n $m ]] || continue
		apex_member_merge_existing "$manager" "$m" \
			"$(jq -nc --arg st "$state" '{pair_state:$st}')" || true
	done

	apex_member_merge "$manager" "$worker" "$(jq -nc \
		--arg msg "$msg" --arg st attention --argjson p -1 \
		'{pair_message:$msg, status:$st, pinged_seq:$p}')"

	# Escalate once, about the PR — not twice, once per pane. The half that
	# is not carrying the message has its own ping consumed so `pending`
	# does not also emit a bare "reviewer went idle" line beside it.
	local seq
	for m in "$member" "$pair"; do
		[[ -n $m && $m != "$worker" ]] || continue
		seq=$(apex_member_get "$manager" "$m" seq); [[ -n $seq ]] || seq=0
		apex_member_merge_existing "$manager" "$m" "$(jq -nc --argjson s "$seq" '{pinged_seq:$s}')" || true
	done

	# A finished pair's members may go without that being news. Tied to seq, so
	# anything a member does afterwards counts again.
	if [[ $state == complete ]]; then
		for m in "$member" "$pair"; do
			[[ -n $m ]] || continue
			apex_member_merge_existing "$manager" "$m" '{}' '.pair_done_seq = (.seq // 0)' || true
		done
	fi

	apex_event "$manager" "$(jq -nc --arg s "$worker" --arg st "$state" --arg msg "$msg" \
		'{event:"pair-" + $st, session:$s, message:$msg}')"
}

_pair_finish() {
	local manager="$1" member="$2" round="$3"
	local pair worker pr wt ready_note=""
	pair=$(apex_member_get "$manager" "$member" pair)
	if [[ $(apex_member_get "$manager" "$member" pair_role) == worker ]]; then
		worker="$member"
	else
		worker="$pair"
	fi
	pr=$(apex_member_get "$manager" "$member" pair_pr)
	wt=$(apex_member_get "$manager" "$worker" worktree)

	if [[ -n $pr ]]; then
		if [[ -n $wt && -d $wt ]] && ( cd "$wt" && gh pr ready "$pr" >/dev/null 2>&1 ); then
			ready_note="PR #${pr} flipped out of draft to ready-for-review."
		else
			ready_note="Could not flip PR #${pr} out of draft automatically ('gh pr ready ${pr}' failed) — do it by hand."
		fi
	fi

	# What happens next is not a fixed fact about the loop, it is this repo's
	# answer to the merge-authority question (#41/#46). The message used to
	# assert "nothing is left for an agent to do — this needs the human's merge
	# decision", which predates the grant existing at all and now contradicts
	# the skill on any repo where merging *is* granted (issue #49). Read the
	# grant and say the true thing; `unknown` and `no` are the same instruction
	# here, which is what fail-closed means.
	local auth next_step
	auth=$(_apex_status_authority "$manager")
	if [[ $auth == yes ]]; then
		next_step="Merge authority is granted for this repo, so this is yours to finish: check the PR against the merge criteria in the apex skill and merge it if they all hold, or report why they do not. It is an independent reviewer's sign-off, so it does not need the self-review axis."
	else
		next_step="Merge authority is NOT granted for this repo, so do not merge: report the PR as ready-and-ineligible and leave the merge decision to the human."
	fi

	_pair_escalate "$manager" "$member" complete \
		"READY FOR HUMAN REVIEW: the paired reviewer found no further findings worth addressing on PR #${pr} after ${round} round(s). ${ready_note} ${next_step}"
}

# _git_bounded <secs> <git-args...> — `git "$@"` under a hard wall-clock bound.
_git_bounded() { _bounded "$1" git "${@:2}"; }

# _bounded <secs> <command> [<args...>] — run it under that bound. Written for git,
# which the rest of this is about, and the same for gh.
#
# On success prints its stdout and returns 0. On failure prints nothing and
# returns git's exit status, or 124 when the bound was hit rather than reached.
# GIT_TERMINAL_PROMPT=0 throughout: a call worth bounding is by definition one
# nobody is watching, so a credential prompt is only ever a stall.
#
# `timeout(1)` is not shelled out to on purpose. It is GNU coreutils, absent
# from a stock macOS base system, and this plugin does not otherwise require
# coreutils — so on the very platform it is developed on the bound would
# silently not exist. A watchdog child needs nothing that is not already here.
#
# git's stdout goes to that file rather than up the caller's command
# substitution, and this is load-bearing, not tidiness. Over a real transport
# git spawns a helper (ssh, git-remote-https) that inherits stdout, so TERMing
# git alone leaves the helper holding the write end of the substitution's pipe
# — the caller then blocks on EOF for exactly as long as the stall it was
# trying to bound, and the ceiling quietly does nothing. Verified: with a
# transport that accepts and then says nothing, the pipe form runs past a 2s
# bound indefinitely while this form returns 124 at 2s.
#
# Two processes are deliberately left running past the TERM, and both are
# harmless rather than merely unnoticed:
#
#   - the transport helper. It is the whole reason stdout is a file, so of
#     course it survives killing git; it goes on writing into a file that was
#     unlinked before git ever started, and exits when its own timeout
#     expires — after which the kernel reclaims the blocks. It is not
#     killed as a process group because there is no job control here, so the
#     group is tmux-apex's own — a group TERM would take the caller with it.
#   - the watchdog's `sleep`. It is orphaned by the TERM aimed at its parent,
#     and the `kill` it would have gone on to run died with that parent.
#
# The temp file is unlinked the moment it exists, and the probe then works
# through the two descriptors already open on it. Nothing can leak it, on any
# path, because after those three lines there is no name left to clean up:
# not a signal, not a `_die`, not SIGKILL.
#
# That is why there is no trap here, and the distinction matters. An EXIT trap
# was the obvious form and does not actually hold: zsh does not run TRAPEXIT
# for an *untrapped* fatal signal, and `_settle` — the entry point this whole
# bound exists for — arms nothing, so the file survived a TERM mid-probe. Only
# `watch` arms INT/TERM, which is why the trap looked correct when tested
# there. Adding INT/TERM/HUP with a re-raise fixes the leak and breaks
# something worse: measured, the re-raise reaches the default disposition
# rather than the handler `localtraps` has shadowed, so `watch` exits 143 with
# its pidfile still on disk. Not owning the name at all beats both.
#
# The one honest gap is the few instructions between `mktemp` and `rm`, which
# fork nothing and cannot block.
_bounded() {
	local secs="$1"; shift
	local tmp rc=0 wfd rfd
	tmp=$(mktemp "${TMPDIR:-/tmp}/tmux-apex-git.XXXXXX") || return 1
	exec {wfd}>"$tmp" {rfd}<"$tmp"
	rm -f "$tmp"
	(
		export GIT_TERMINAL_PROMPT=0
		"$@" >&$wfd 2>/dev/null &
		gitpid=$!
		{ sleep "$secs"; kill -TERM $gitpid 2>/dev/null; } >/dev/null 2>&1 &
		dogpid=$!
		wait $gitpid
		gitrc=$?
		kill -TERM $dogpid 2>/dev/null
		exit $gitrc
	) || rc=$?
	# A watchdog TERM surfaces as 143. Report the conventional 124 instead, so
	# a caller can tell "the bound was hit" from "git answered, negatively".
	(( rc == 143 )) && rc=124
	(( rc == 0 )) && cat <&$rfd
	exec {wfd}>&- {rfd}<&-
	return $rc
}

# _pair_pushed_head <worktree> — what the remote currently reports for this
# worktree's branch, as the loop's answer to "did the work actually move?"
#
# Prints the tip SHA, or the literal `-` when the remote answers and has no
# such branch (nothing pushed yet). Returns 1, printing nothing, when the
# answer is not knowable — no worktree, detached HEAD, or a remote that could
# not be reached. The three outcomes must stay distinct: callers relay on
# unknown and hold on unchanged, and collapsing them turns one into the other.
#
# Pushed, not committed, is the question — the reviewer reads the PR, so a
# local commit the remote has never seen is no more reviewable than no commit
# at all.
#
# The same two shortcuts are unavailable here as in `_commits_ahead`, for the
# same reason (issue #31): an apex worktree's `remote.origin.fetch` is narrowed
# to `main`, so `@{upstream}` resolves against a local ref nothing updates and
# `--not --remotes` has no `origin/<branch>` ref to consult at all. Both would
# answer confidently and wrongly. Ask the remote.
#
# This is a network round trip, which `_commits_ahead` makes opt-in rather than
# automatic. That rule is not being quietly crossed here — it is about *where*
# the round trip lands. `_commits_ahead` declines to pay on the per-hook path
# behind `_record_status` and `pending`, which runs constantly for every member
# and whose answer is a cosmetic number on a ping line, so the honest `null`
# costs nothing. This probe runs at most twice per round of a single linked
# pair, and its answer is not cosmetic: without it the loop takes the wrong
# branch, which is the whole of issue #48. The deliberately-invoked callers
# (`status --ask-remote`, `_reap_risk`) pay for the same trip already.
#
# Bounded, though, because unlike those two this one has no human watching it:
# it runs from `_cmd_settle` under `tmux run-shell -b -d`. GIT_TERMINAL_PROMPT=0
# only covers a remote that *asks* for something; a remote that accepts the
# connection and then says nothing stalls for the transport's own timeout,
# which is minutes, and stalls the settle callback with it. Hitting the bound
# is a non-zero exit, so it lands in the existing unknown case and fails open.
_pair_pushed_head() {
	local wt="$1" branch out rc=0 sha
	[[ -n $wt && -d $wt ]] || return 1
	branch=$(git -C "$wt" symbolic-ref -q HEAD 2>/dev/null) || return 1
	branch=${branch#refs/heads/}
	[[ -n $branch ]] || return 1
	out=$(_git_bounded "$APEX_PAIR_HEAD_TIMEOUT" \
		-C "$wt" ls-remote origin "refs/heads/${branch}") || rc=$?
	(( rc == 0 )) || return 1
	sha=$(printf '%s' "$out" | head -1 | cut -f1)
	print -r -- "${sha:--}"
}

# _pair_advance <manager> <member> [last]
#
# Returns 0 if this idle transition was consumed by the loop (so the caller
# must not surface it to the manager), 1 if it should fall through to normal
# reporting, and 3 when the partner's agent is there but relink could not move its
# record to it yet: nothing was done, and the caller must hand the transition back.
# With `last` that is a loop that is stuck, like any other.
_pair_advance() {
	local manager="$1" member="$2" last="${3:-}"
	local pair role state turn round max pr pane
	pair=$(apex_member_get "$manager" "$member" pair)
	[[ -n $pair ]] || return 1
	state=$(apex_member_get "$manager" "$member" pair_state)
	[[ $state == active ]] || return 1

	role=$(apex_member_get "$manager" "$member" pair_role)
	turn=$(apex_member_get "$manager" "$member" pair_turn)
	[[ $turn == "$role" ]] || return 1     # not this half's move (e.g. the
	                                       # worker idling before the first
	                                       # review) — let the manager see it

	round=$(apex_member_get "$manager" "$member" pair_round); [[ -n $round ]] || round=1
	max=$(apex_member_get "$manager" "$member" pair_max_rounds); [[ -n $max ]] || max=$APEX_PAIR_MAX_ROUNDS
	pr=$(apex_member_get "$manager" "$member" pair_pr)

	# Its session may have been renamed, and an idle partner sends no hook.
	pair=$(_apex_member_current "$manager" "$pair")
	# A pane that outlives its record is no partner.
	if ! _member_reachable "$manager" "$pair" || ! apex_member_exists "$manager" "$pair"; then
		pane=$(_member_agent_pane "$manager" "$pair")
		if [[ -n $pane ]] && apex_member_exists "$manager" "$pair" \
			&& ! _member_agent_exited "$manager" "$pair" "$pane"; then
			[[ -n $last ]] || return 3
			_pair_escalate "$manager" "$member" stuck \
				"PAIRED REVIEW STUCK: the ${role} on PR #${pr} finished round ${round}, but the record of its partner ($pair) could not be moved to pane $pane, where that agent is now. Its next turn does that. Then: tmux-apex.sh pair-resume ${member}"
			return 0
		fi
		_pair_escalate "$manager" "$member" stuck \
			"PAIRED REVIEW STUCK: the ${role} on PR #${pr} finished round ${round}, but its partner session ($pair) is gone. The loop cannot continue on its own."
		return 0
	fi

	if [[ $role == reviewer ]]; then
		local vround findings note voverride vchannel
		vround=$(apex_member_get "$manager" "$member" verdict_round)
		findings=$(apex_member_get "$manager" "$member" verdict_findings)
		note=$(apex_member_get "$manager" "$member" verdict_note)
		voverride=$(apex_member_get "$manager" "$member" verdict_override)
		vchannel=$(apex_member_get "$manager" "$member" verdict_channel)

		if [[ $vround != "$round" || -z $findings ]]; then
			_pair_escalate "$manager" "$member" stuck \
				"PAIRED REVIEW STUCK: the reviewer on PR #${pr} went idle after round ${round} without recording a verdict ('tmux-apex.sh verdict --findings N' / '--none'), so whether findings remain is unknown. Read the review yourself, or re-run the round: tmux-apex.sh pair-resume ${member}"
			return 0
		fi

		if (( findings == 0 )); then
			_pair_finish "$manager" "$member" "$round"
			return 0
		fi

		if (( round >= max )); then
			_pair_escalate "$manager" "$member" stuck \
				"PAIRED REVIEW STUCK: round ${round} of ${max} on PR #${pr} still has ${findings} open finding(s) — the loop cap is reached, so worker and reviewer are not converging. This needs a human call, not another round."
			return 0
		fi

		local next=$(( round + 1 ))
		# Record what the worker's branch looks like on the remote *now*, so
		# its own idle transition can tell "pushed the fixes" from "stopped
		# without pushing" (issue #48). Written unconditionally, empty when
		# unknowable: a stale baseline from an earlier round would compare
		# against the wrong tip, and an absent one is the fail-open case the
		# worker side already handles.
		local whead=""
		whead=$(_pair_pushed_head "$(apex_member_get "$manager" "$pair" worktree)") || whead=""
		# Write the partner's pair state *before* delivering, not after.
		# Delivery wakes the partner agent, whose own `event set` merges
		# {status,seq} into the same member file. apex_member_merge now holds
		# the record's mutex, so neither write can lose the other's fields;
		# the ordering is kept anyway because it is the cheaper guarantee —
		# the partner's write blocks rather than racing.
		local turn_worker
		turn_worker=$(jq -nc --argjson r "$next" --arg h "$whead" \
			'{pair_round:$r, pair_turn:"worker", pair_worker_head:$h, pair_undelivered:""}')
		apex_member_merge "$manager" "$member" "$turn_worker"
		apex_member_merge "$manager" "$pair" "$turn_worker"
		local msg rrc=0
		msg=$(_pair_worker_msg "$pr" "$next" "$findings" "$note" "$voverride" "$vchannel")
		_pair_relay "$manager" "$pair" "$msg" || rrc=$?
		if (( rrc == 3 )); then
			# `pending` takes the note to the manager.
			_pair_unanswered "$manager" "$member" "$pair" "$pr"
			return 1
		elif (( rrc == 2 )); then
			# Deferred, not failed: the worker's pane is busy holding our text,
			# which is far more often the work this relay just started than a
			# swallowed Enter. Leave the round bumped and the turn passed —
			# both are right if it landed — and let the re-check decide.
			_pair_defer_arm "$manager" "$member" "$pair" "$pair" \
				"$round" reviewer "$_PAIR_RELAY_SENT" "$_PAIR_RELAY_RESIDUE"
		elif (( rrc == 4 )); then
			# Refused, by a dialog or copy mode, which passes: try again for a while
			# before calling the loop stuck (issue #184).
			_pair_defer_hold "$manager" "$member" "$pair" "$round" reviewer "$msg"
		elif (( rrc )); then
			# Roll the pre-written state back: nobody performed round
			# $next, and leaving it bumped spends one of the cap's
			# attempts on a round that never happened — which now costs
			# more, since `pair-resume` refuses to resume at the cap
			# without a raised --max-rounds.
			_pair_undelivered "$manager" "$member" "$pair" "$round" reviewer
			return 0
		fi
	else
		# Relay only when the branch actually moved (issue #48). Idle is the
		# only signal this transition carries, and a worker goes idle for three
		# different reasons: it pushed the round's fixes, it stopped to await a
		# human decision exactly as its prompt instructs, or it stopped early
		# for some other reason. Relaying all three spends a round of the cap
		# on a re-review of unchanged code, which produces a duplicate finding
		# set the reviewer cannot even recognise as duplicate without comparing
		# SHAs by hand.
		#
		# Unknown baseline or unknown current tip means relay: the check exists
		# to catch a specific, recognisable non-event, and a check that cannot
		# see is not entitled to stop a loop that would otherwise run.
		local head_base head_now=""
		head_base=$(apex_member_get "$manager" "$member" pair_worker_head)
		if [[ -n $head_base ]]; then
			head_now=$(_pair_pushed_head "$(apex_member_get "$manager" "$member" worktree)") || head_now=""
		fi
		if [[ -n $head_base && -n $head_now && $head_now == "$head_base" ]]; then
			# Do not consume the round, and have the ping delivered. This is a
			# worker that stopped without doing the work — a manager-shaped
			# problem, not a reviewer-shaped one — so let the transition fall
			# through to `pending` the way an unlinked member's idle does, with
			# a line saying why rather than a bare "worker went idle". That idle
			# has most likely been delivered by now, this running APEX_QUIET_SECS
			# after it, hence pinged_seq.
			#
			# The turn stays with the worker and the loop stays active, so a
			# later push and idle relays normally with no operator action. Only
			# pair_message and pinged_seq are written; `pending` delivers the
			# message once and then clears it: a worker parked on a human
			# decision must not re-interrupt the manager on every subsequent
			# transition.
			local stall
			stall=$(print -r -- "PAIRED REVIEW WAITING: the worker on PR #${pr} went idle in round ${round} without pushing anything — the branch tip on the remote is unchanged since the findings were relayed. No re-review was requested and no round was spent. Read the worker's pane and its PR body: it has most likely stopped on a decision only you or the human can make. Once it is unblocked and has pushed, its next idle continues the loop on its own.")
			apex_member_merge "$manager" "$member" \
				"$(jq -nc --arg m "$stall" '{pair_message:$m, pinged_seq:-1}')"
			apex_event "$manager" "$(jq -nc --arg s "$member" --arg pr "$pr" \
				--argjson r "$round" --arg h "$head_base" \
				'{event:"pair-no-push", session:$s, review_pr:$pr, round:$r, head:$h}')"
			return 1
		fi

		# Stamp this round's comment baseline on the reviewer before waking
		# it: verdict compares against this, so a stale comment left over
		# from an earlier round cannot keep satisfying the "findings were
		# published" guard forever (issue #47 follow-up). Best-effort — if
		# GitHub cannot be queried right now, leave the prior baseline in
		# place rather than block the relay on it; verdict's own query will
		# fail closed on the same outage if it matters.
		# Both channel baselines come from the same query and are stamped
		# together or not at all (issue #60): a fresh count for one channel
		# next to a stale one for the other is the same "two different things
		# by the same number" hazard _pair_comment_counts refuses to create.
		local wt counts baseline inline
		wt=$(apex_member_get "$manager" "$member" worktree)
		if [[ -n $wt && -d $wt ]]; then
			counts=$(_pair_comment_counts "$wt" "$pr" 2>/dev/null) || counts=""
		else
			counts=""
		fi

		apex_member_merge "$manager" "$member" '{"pair_turn":"reviewer"}'
		if [[ -n $counts ]]; then
			baseline=${counts%% *}; inline=${counts##* }
			apex_member_merge "$manager" "$pair" \
				"$(jq -nc --argjson b "$baseline" --argjson bi "$inline" \
					'{pair_turn:"reviewer", pair_comment_baseline:$b, pair_inline_baseline:$bi}')"
		else
			apex_member_merge "$manager" "$pair" '{"pair_turn":"reviewer"}'
		fi
		local msg rrc=0
		msg=$(_pair_reviewer_msg "$pr" "$round" rereview "$(apex_member_get "$manager" "$pair" agent)")
		_pair_relay "$manager" "$pair" "$msg" || rrc=$?
		if (( rrc == 3 )); then
			_pair_unanswered "$manager" "$member" "$pair" "$pr"
			return 1
		elif (( rrc == 2 )); then
			_pair_defer_arm "$manager" "$member" "$pair" "$pair" \
				"$round" worker "$_PAIR_RELAY_SENT" "$_PAIR_RELAY_RESIDUE"
		elif (( rrc == 4 )); then
			_pair_defer_hold "$manager" "$member" "$pair" "$round" worker "$msg"
		elif (( rrc )); then
			_pair_undelivered "$manager" "$member" "$pair" "$round" worker
			return 0
		fi
	fi

	# Consume the ping: the whole point of the loop is that the manager is
	# not woken at every idle transition.
	local seq
	seq=$(apex_member_get "$manager" "$member" seq); [[ -n $seq ]] || seq=0
	apex_member_merge "$manager" "$member" "$(jq -nc --argjson s "$seq" '{pinged_seq:$s}')"
	return 0
}

_cmd_link() {
	local worker="" reviewer="" pr="" max="$APEX_PAIR_MAX_ROUNDS"
	while (( $# )); do
		case "$1" in
			--worker)     _need_val link "$1" $#; worker="$2"; shift 2 ;;
			--reviewer)   _need_val link "$1" $#; reviewer="$2"; shift 2 ;;
			--pr)         _need_val link "$1" $#; pr="$2"; shift 2 ;;
			--max-rounds) _need_val link "$1" $#; max="$2"; shift 2 ;;
			*) _die "link: unknown argument '$1'" ;;
		esac
	done
	[[ -n $worker && -n $reviewer ]] || _die "link: usage: link --worker <session:%pane> --reviewer <session:%pane> [--pr N] [--max-rounds N]"
	[[ $worker == "$reviewer" ]] && _die "link: worker and reviewer must be different members"
	[[ $max == <-> ]] && (( max >= 1 )) || _die "link: --max-rounds must be a positive integer"

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	worker=$(_apex_member_current "$manager" "$worker")
	reviewer=$(_apex_member_current "$manager" "$reviewer")

	local m
	for m in "$worker" "$reviewer"; do
		apex_member_exists "$manager" "$m" || _die "link: '$m' is not a member of $manager (see 'status')"
		_member_alive "$m" || _die "link: '$m' is not running"
	done

	if [[ -z $pr ]]; then
		pr=$(_member_facts "$worker" | jq -r '.pr_number // ""')
		[[ -z $pr ]] && pr=$(apex_member_get "$manager" "$reviewer" review_pr)
	fi
	[[ -n $pr ]] || _die "link: could not determine the PR number — pass --pr N"

	# Stamp round 1's baseline too — otherwise a PR that already has
	# comments on it (e.g. from a human, or a prior unrelated pairing)
	# satisfies the verdict guard on round 1 without the reviewer having
	# published anything, which is issue #47's failure mode relocated
	# rather than fixed. Best-effort like the round-2+ stamp in
	# _pair_advance: if GitHub cannot be queried right now, fall back to
	# an empty baseline (0) rather than block the link.
	local rwt rcounts rbaseline rinline
	rwt=$(apex_member_get "$manager" "$reviewer" worktree)
	if [[ -n $rwt && -d $rwt ]]; then
		rcounts=$(_pair_comment_counts "$rwt" "$pr" 2>/dev/null) || rcounts="0 0"
	else
		rcounts="0 0"
	fi
	rbaseline=${rcounts%% *}; rinline=${rcounts##* }

	# A relay that still waits belongs to the loop they were in before.
	for m in "$worker" "$reviewer"; do
		_pair_defer_cancel "$manager" "$m" || _pair_defer_clear "$manager" "$m"
	done
	apex_member_merge "$manager" "$worker" "$(jq -nc \
		--arg pair "$reviewer" --arg pr "$pr" --argjson max "$max" \
		'{pair:$pair, pair_role:"worker", pair_pr:$pr, pair_round:1,
		  pair_max_rounds:$max, pair_turn:"reviewer", pair_state:"active",
		  pair_message:"", pair_worker_head:"", pair_undelivered:""}')"
	apex_member_merge "$manager" "$reviewer" "$(jq -nc \
		--arg pair "$worker" --arg pr "$pr" --argjson max "$max" \
		--argjson b "$rbaseline" --argjson bi "$rinline" \
		'{pair:$pair, pair_role:"reviewer", pair_pr:$pr, pair_round:1,
		  pair_max_rounds:$max, pair_turn:"reviewer", pair_state:"active",
		  pair_message:"", pair_worker_head:"", pair_undelivered:"", verdict_round:"",
		  verdict_findings:"", verdict_note:"", verdict_override:"",
		  verdict_channel:"",
		  pair_comment_baseline:$b, pair_inline_baseline:$bi}')"

	apex_event "$manager" "$(jq -nc --arg w "$worker" --arg r "$reviewer" \
		--arg pr "$pr" --argjson max "$max" \
		'{event:"pair-link", session:$w, reviewer:$r, review_pr:$pr, max_rounds:$max}')"

	# The reviewer is already running with its own review prompt and knows
	# nothing about the verdict protocol until told.
	local brief_rc=0 brief
	brief=$(_pair_reviewer_msg "$pr" 1 initial "$(apex_member_get "$manager" "$reviewer" agent)")
	_pair_relay "$manager" "$reviewer" "$brief" || brief_rc=$?
	if (( brief_rc == 0 )); then
		print "Linked pair on PR #${pr} (max ${max} rounds); reviewer briefed on the verdict protocol."
	elif (( brief_rc == 2 )); then
		# Deferring is for the unattended loop; `link` is run by a human who is
		# looking at the terminal, so say what was and was not observed.
		print "Linked pair on PR #${pr} (max ${max} rounds); the briefing is in the reviewer's input box."
		print -u2 "tmux-apex: WARNING — the reviewer's pane repainted throughout, so the briefing's"
		print -u2 "  submission could not be confirmed. Check the pane; if it never took, re-send it"
		print -u2 "  or the loop will escalate as stuck for want of a verdict."
	elif (( brief_rc == 3 )); then
		print "Linked pair on PR #${pr} (max ${max} rounds); the briefing may or may not have reached the reviewer."
		print -u2 "tmux-apex: WARNING — 'codex queue' did not answer in time. codex may have the briefing,"
		print -u2 "  so it was not typed as well. Check the reviewer's pane; if it is idle, send it again."
	elif (( brief_rc == 4 )); then
		_pair_defer_hold "$manager" "$worker" "$reviewer" 1 worker "$brief"
		print "Linked pair on PR #${pr} (max ${max} rounds); the reviewer has yet to get its briefing."
		_pair_held_note "the briefing"
	else
		print -ru2 -- "tmux-apex: WARNING — linked, but could not brief the reviewer ($reviewer)."
		print -u2 "  it will not know to record a verdict, and the loop will escalate as stuck."
	fi
	print -r -- "  worker   : $worker"
	print -r -- "  reviewer : $reviewer"
}

_cmd_unlink() {
	local member="$1"
	[[ -n $member ]] || _die "unlink: usage: unlink <session:%pane>"
	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	member=$(_apex_member_current "$manager" "$member")
	local pair m
	pair=$(apex_member_get "$manager" "$member" pair)
	# One that is being sent now is let finish, so that none goes out after this. What
	# that does not get to, the merge below drops.
	_pair_defer_cancel "$manager" "$member" || true
	for m in "$member" "$pair"; do
		[[ -n $m ]] || continue
		apex_member_merge "$manager" "$m" \
			'{"pair":"","pair_role":"","pair_state":"","pair_turn":"","pair_message":"",
			  "pair_defer_target":"","pair_defer_text":"","pair_defer_residue":"",
			  "pair_defer_from":"","pair_defer_pair":"","pair_defer_prev_turn":"",
			  "pair_defer_prev_round":0,"pair_defer_checks":0,"pair_defer_kind":"",
			  "pair_worker_head":"","pair_undelivered":""}'
	done
	apex_event "$manager" "$(jq -nc --arg s "$member" '{event:"pair-unlink", session:$s}')"
	print -r -- "Unlinked ${member}${pair:+ and $pair}."
}

# pair-resume — hand a stuck loop back to the agents after a human has
# unstuck whatever it was stuck on.
_cmd_pair_resume() {
	local member="" extend="" force=""
	while (( $# )); do
		case "$1" in
			--max-rounds) _need_val pair-resume "$1" $#; extend="$2"; shift 2 ;;
			--force)      force=1; shift ;;
			-*) _die "pair-resume: unknown argument '$1'" ;;
			*)  member="$1"; shift ;;
		esac
	done
	[[ -n $member ]] || _die "pair-resume: usage: pair-resume <session:%pane> [--max-rounds N] [--force]"
	[[ -z $extend || $extend == <-> ]] || _die "pair-resume: --max-rounds must be a positive integer"

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	member=$(_apex_member_current "$manager" "$member")
	local pair pr role round max reviewer worker
	pair=$(apex_member_get "$manager" "$member" pair)
	[[ -n $pair ]] || _die "pair-resume: '$member' is not linked to a partner"
	pair=$(_apex_member_current "$manager" "$pair")
	pr=$(apex_member_get "$manager" "$member" pair_pr)
	role=$(apex_member_get "$manager" "$member" pair_role)
	[[ $role == reviewer ]] && reviewer="$member" || reviewer="$pair"
	[[ $role == worker ]] && worker="$member" || worker="$pair"
	round=$(apex_member_get "$manager" "$member" pair_round); [[ -n $round ]] || round=1
	max=$(apex_member_get "$manager" "$member" pair_max_rounds); [[ -n $max ]] || max=$APEX_PAIR_MAX_ROUNDS

	# The worker never got the findings, or they wait for their next try: then those
	# are what is missing, not another review of the same commit (issue #184). If it
	# has pushed since, that is to be reviewed.
	local undelivered findings kind head_base head_now=""
	undelivered=$(apex_member_get "$manager" "$reviewer" pair_undelivered)
	kind=$(apex_member_get "$manager" "$member" pair_defer_kind)
	if [[ $kind == untyped && $(apex_member_get "$manager" "$member" pair_defer_prev_turn) == reviewer ]]; then
		undelivered=untyped
		round=$(apex_member_get "$manager" "$member" pair_defer_prev_round)
	fi
	if [[ -n $undelivered ]]; then
		findings=$(apex_member_get "$manager" "$reviewer" verdict_findings)
		[[ $(apex_member_get "$manager" "$reviewer" verdict_round) == "$round" \
			&& $findings == <1-> ]] || undelivered=""
		head_base=$(apex_member_get "$manager" "$worker" pair_worker_head)
		[[ -z $undelivered || -z $head_base ]] \
			|| head_now=$(_pair_pushed_head "$(apex_member_get "$manager" "$worker" worktree)") || head_now=""
		[[ -z $head_now || $head_now == "$head_base" ]] || undelivered=""
	fi

	# Resuming a cap-stuck loop without raising the cap re-invokes the
	# reviewer at round == max, so the moment it reports any finding the cap
	# check fires again: a wasted review turn, duplicate PR comments, and the
	# same escalation. Refuse rather than pretend to have resumed.
	if [[ -n $extend ]]; then
		(( extend > max )) || _die "pair-resume: --max-rounds ${extend} is not above the current cap (${max})"
		max="$extend"
	elif (( round >= max )); then
		_die "pair-resume: round ${round} is already at the cap (${max}), so the loop would escalate again on the reviewer's first finding. Raise it: pair-resume ${(q)member} --max-rounds $(( max + 2 ))"
	fi

	# A resume re-invokes the reviewer *now*, against whatever is on the branch
	# now. That is what a human wants after fixing whatever the loop was stuck
	# on, and wrong while the worker is still mid-change: the reviewer re-reads
	# code that has not moved, spends one of the cap's rounds, and posts the
	# findings it already posted.
	#
	# This is not a hypothetical ordering. The unconfirmed-relay escalation can
	# fire while the worker is provably still working on the relay it just
	# received (issue #29), and that escalation names `pair-resume` as the
	# remedy — so the remedy has to refuse the state it is most often reached
	# from, rather than warn about it in prose that goes unread.
	#
	# Findings of which nothing was typed are not in its pane, whatever it is doing.
	if [[ -z $force && $undelivered != untyped ]]; then
		local wstatus wdirty why=""
		wstatus=$(apex_member_get "$manager" "$worker" status 2>/dev/null)
		wdirty=$(_member_facts "$worker" 2>/dev/null | jq -r '.dirty // false')
		[[ $wstatus == working ]] && why="its pane is still active"
		if [[ $wdirty == true ]]; then
			why="${why:+${why} and }its worktree is dirty"
		fi
		[[ -n $why && -n $undelivered ]] && _die "pair-resume: the worker ($worker) is still mid-change (${why}), so it may have the findings after all. Wait for it to finish and push, then resume. To send them again anyway: pair-resume ${(q)member} --force"
		[[ -n $why ]] && _die "pair-resume: the worker ($worker) is still mid-change (${why}), so re-invoking the reviewer now would re-review unchanged code and spend a round doing it. Wait for it to finish and push, then resume. To resume anyway: pair-resume ${(q)member} --force"
	fi

	# A human has now adjudicated whatever the loop was stuck on, so any relay
	# still awaiting a verdict of its own is moot — and left armed it would fire
	# a re-check against a pane the resume is about to make busy again, and
	# escalate the loop straight back out of the state this command just put it
	# in (issue #49). Under its lock: one that is being sent at this moment is not
	# to be sent a second time.
	local crc=0
	_pair_defer_cancel "$manager" "$member" "$kind" || crc=$?
	(( crc != 1 )) || _die "pair-resume: a relay of this pair is being sent or checked right now. Try again in a minute"
	(( crc != 2 )) || _die "pair-resume: the loop has just gone on by itself. See 'status' before you resume it"

	local m
	for m in "$member" "$pair"; do
		# Do not resurrect a reaped partner as a phantom member — `status`
		# and `pending` would then report a pane that no longer exists.
		apex_member_exists "$manager" "$m" || continue
		apex_member_merge "$manager" "$m" "$(jq -nc --argjson max "$max" --argjson r "$round" \
			'{pair_state:"active", pair_turn:"reviewer", pair_message:"",
			  pair_round:$r, pair_max_rounds:$max, pair_undelivered:""}')"
	done

	# As when the reviewer went idle with this verdict, which is still there.
	if [[ -n $undelivered ]]; then
		apex_event "$manager" "$(jq -nc --arg s "$member" --argjson max "$max" \
			'{event:"pair-resume", session:$s, max_rounds:$max, findings_only:true}')"
		_pair_advance "$manager" "$reviewer" last || true
		[[ $(apex_member_get "$manager" "$reviewer" pair_state) == active ]] \
			|| _die "pair-resume: the worker ($worker) still did not get the findings${_PAIR_RELAY_WHY:+ — $_PAIR_RELAY_WHY}"
		if [[ $(apex_member_get "$manager" "$reviewer" pair_defer_kind) == untyped ]]; then
			print "Resumed the loop on PR #${pr}; the worker has yet to get the ${findings} finding(s) of round ${round}."
			_pair_held_note "the findings"
		elif [[ -n $(apex_member_get "$manager" "$reviewer" pair_defer_target)$(apex_member_get "$manager" "$reviewer" pair_message) ]]; then
			print "Resumed the loop on PR #${pr}; whether the worker got the ${findings} finding(s) of round ${round} is not confirmed yet."
		else
			print "Resumed the loop on PR #${pr}; the worker was sent the ${findings} finding(s) of round ${round}, without another review."
		fi
		return 0
	fi

	# Clear the reviewer's verdict. A resume re-invokes the reviewer for the
	# *same* round, and the freshness check only compares verdict_round to
	# pair_round — so a verdict recorded before the loop got stuck would be
	# accepted as this round's, relaying stale findings and skipping the
	# no-verdict escalation entirely. Resuming is a request for a fresh
	# verdict; the old one must not satisfy it.
	if apex_member_exists "$manager" "$reviewer"; then
		apex_member_merge "$manager" "$reviewer" \
			'{"verdict_round":"","verdict_findings":"","verdict_note":"","verdict_override":"","verdict_channel":""}'
	fi

	local resume_rc=0 request
	request=$(_pair_reviewer_msg "$pr" "$round" rereview "$(apex_member_get "$manager" "$reviewer" agent)")
	_pair_relay "$manager" "$reviewer" "$request" || resume_rc=$?
	# rc 2 is "the box still holds it and the pane is busy" — for the unattended
	# loop that is a deferral, but a human ran this command and can look at the
	# pane, so report it rather than either dying or claiming confirmation.
	if (( resume_rc == 2 )); then
		print -ru2 -- "tmux-apex: pair-resume: the re-review request is in ${reviewer}'s input box but the pane was"
		print -u2 "  repainting throughout, so submission could not be confirmed. It is most likely"
		print -u2 "  working on it — check the pane before resuming again."
	elif (( resume_rc == 3 )); then
		print -u2 "tmux-apex: pair-resume: 'codex queue' did not answer in time. codex may have the re-review"
		print -ru2 -- "  request, so it was not typed as well. Check ${reviewer}'s pane; if it is idle, resume again."
	elif (( resume_rc == 4 )); then
		_pair_defer_hold "$manager" "$worker" "$reviewer" "$round" worker "$request"
		_pair_held_note "the request for a review"
	elif (( resume_rc )); then
		_die "pair-resume: could not reach the reviewer ($reviewer)"
	fi
	apex_event "$manager" "$(jq -nc --arg s "$member" --argjson max "$max" \
		'{event:"pair-resume", session:$s, max_rounds:$max}')"
	if (( resume_rc == 3 || resume_rc == 4 )); then
		print "Resumed the loop on PR #${pr} for round ${round} of ${max}."
	else
		print "Resumed the loop on PR #${pr}; reviewer re-invoked for round ${round} of ${max}."
	fi
}

# _pair_comment_counts <worktree> <pr> — the two *separate* channels a fixer
# can read findings from, printed as "<issue> <inline>":
#
#   issue   issue-level PR comments plus non-empty review bodies — what
#           `gh pr view N --json comments,reviews` surfaces
#   inline  inline review comments anchored to a file and line —
#           `gh api repos/{owner}/{repo}/pulls/N/comments`
#
# They are kept apart rather than summed because the verdict guard and the
# relay have to agree about *where* the findings are (issue #60). A summed
# count let a reviewer satisfy the guard with a single issue-level summary
# and still have the fixer pointed at the inline endpoint, which returns 0 —
# indistinguishable, from the fixer's side, from the unpublished-findings
# failure the guard was built to eliminate (issue #47).
#
# `gh pr view --json comments,reviews` cannot see inline comments at all:
# posting one creates a COMMENTED review with an *empty* body, which the
# reviews filter drops. Hence the second query.
#
# Prints both counts and returns 0, or prints nothing and returns 1 if
# either query failed. Both must succeed: a baseline taken while one
# endpoint was down is not comparable to a later count taken with it up, so
# a partial failure would silently mean two different things by the same
# number, false-blocking or (worse) false-passing a stale round.
_pair_comment_counts() {
	local wt="$1" pr="$2" c1 c2 rc1=0 rc2=0
	c1=$(cd "$wt" && gh pr view "$pr" --json comments,reviews \
		--jq '(.comments | length) + ([.reviews[] | select(.body != "")] | length)' 2>/dev/null) || rc1=$?
	c2=$(cd "$wt" && gh api "repos/{owner}/{repo}/pulls/${pr}/comments" --jq 'length' 2>/dev/null) || rc2=$?
	(( rc1 == 0 && rc2 == 0 )) || return 1
	print -r -- "${c1:-0} ${c2:-0}"
}

# verdict — run by the *reviewer* in its own pane. This is the loop's only
# termination signal, and deliberately a structured one.
_cmd_verdict() {
	local findings="" note="" override=0
	while (( $# )); do
		case "$1" in
			--findings) _need_val verdict "$1" $#; findings="$2"; shift 2 ;;
			--none)     findings=0; shift ;;
			--note)     _need_val verdict "$1" $#; note="$2"; shift 2 ;;
			--override) override=1; shift ;;
			*) _die "verdict: unknown argument '$1'" ;;
		esac
	done
	[[ -n $findings ]] || _die "verdict: usage: verdict --findings N | --none [--note TEXT] [--override]"
	[[ $findings == <-> ]] || _die "verdict: --findings must be a non-negative integer"

	local member manager
	member=$(_cur_member) || _die "verdict: not inside a tmux pane, or the record of its member could not be moved to it yet"
	manager=$(_sopt "$member" @apex_session)
	[[ -n $manager ]] || _die "verdict: this pane is not an apex member"
	APEX_SESSION="$manager"

	local role round
	role=$(apex_member_get "$manager" "$member" pair_role)
	[[ $role == reviewer ]] || _die "verdict: only the reviewer half of a linked pair records verdicts (this member's pair_role is '${role:-<unlinked>}')"
	round=$(apex_member_get "$manager" "$member" pair_round); [[ -n $round ]] || round=1

	# `verdict --findings N` with N>0 used to be trusted on its word: nothing
	# checked that the findings were ever posted somewhere the fixer (or
	# anyone outside this pane) could actually read them. A reviewer could
	# run --findings 3 having only thought about the findings, and the relay
	# would send the fixer to read comments that don't exist (issue #47).
	# So: if there are findings and no --note, require at least one PR
	# comment *since this round started* as evidence the findings are
	# readable outside this pane. This does not try to match the count —
	# one comment can carry three findings — it only checks that
	# *something new* was posted. Comparing against a per-round baseline
	# (not just "any comment ever") matters from round 2 onward: without
	# it, a stale round-1 comment would keep satisfying every later round's
	# guard even though nothing new was ever published.
	# --override exists for the reviewer's own genuine can't-publish case
	# (no network, PR closed) — not as a routine substitute for --note.
	# Reaching for it is common under pressure (an unpublished-finding
	# verdict is exactly the failure this guard exists to catch), so a
	# bypass must never be silent: `bypassed` below is recorded in member
	# state and emitted as its own event, and the worker relay is told
	# the findings were asserted rather than published, so it stops
	# there instead of hunting for comments that were never posted.
	#
	# The two channels are counted *separately* and either one is accepted as
	# evidence (issue #60). Summing them meant a reviewer who posted a single
	# issue-level summary and no inline comments passed the guard, while the
	# relay still sent the fixer to `pulls/N/comments` — an endpoint that
	# returns 0 for exactly that reviewer. From the fixer's side that is
	# indistinguishable from the #47 failure this guard exists to catch. So
	# the channel that actually grew is recorded in `verdict_channel` and the
	# relay points the fixer at that one.
	local bypassed=0 channel=""
	if (( findings > 0 )) && [[ -z $note ]]; then
		if (( override )); then
			bypassed=1
		else
			local pr wt counts base_issue base_inline pub_issue pub_inline
			pr=$(apex_member_get "$manager" "$member" pair_pr)
			wt=$(apex_member_get "$manager" "$member" worktree)
			if [[ -z $pr || -z $wt || ! -d $wt ]]; then
				_die "verdict: refusing --findings ${findings} — could not determine the PR or worktree to check for published comments (pair_pr='${pr}', worktree='${wt}'); nothing recorded. Pass --note TEXT to record the findings inline instead"
			fi
			counts=$(_pair_comment_counts "$wt" "$pr") || \
				_die "verdict: refusing --findings ${findings} — could not confirm findings were published on PR #${pr} (failed to query GitHub); nothing recorded. Post the findings first, or pass --note TEXT to record them inline. (--override exists only for a genuine can't-publish case — e.g. no network — and is recorded as a bypass, visible to the human, not a quiet way past this)"
			pub_issue=${counts%% *}; pub_inline=${counts##* }
			base_issue=$(apex_member_get "$manager" "$member" pair_comment_baseline); [[ $base_issue == <-> ]] || base_issue=0
			# An *absent* inline baseline is not a zero one. Unlike
			# pair_comment_baseline, which `link` has always stamped, this
			# field is new: a pair linked before it existed has no value to
			# compare against, and defaulting to 0 would let inline comments
			# from *earlier* rounds pass this round's guard — the #47
			# false-pass, reintroduced for the length of the upgrade window.
			# So treat unmeasurable as not-grown, and let only the channel
			# with a real baseline satisfy the guard. A non-numeric value is
			# corruption rather than absence and still clamps to 0.
			base_inline=$(apex_member_get "$manager" "$member" pair_inline_baseline)
			if [[ -z $base_inline ]]; then
				base_inline=$pub_inline
			elif [[ $base_inline != <-> ]]; then
				base_inline=0
			fi
			# When both grew, say so: naming only one would leave the fixer
			# unaware of half the findings, which is the same
			# guard-and-relay disagreement in the other direction.
			if (( pub_inline > base_inline && pub_issue > base_issue )); then
				channel=both
			elif (( pub_inline > base_inline )); then
				channel=inline
			elif (( pub_issue > base_issue )); then
				channel=issue
			else
				_die "verdict: refusing --findings ${findings} — PR #${pr} has no comments published since this round started (inline ${base_inline}→${pub_inline}, issue-level ${base_issue}→${pub_issue}); nothing recorded. The fixer would be sent to read nothing. Post the findings as PR comments first — inline comments anchored to a file and line are preferred — or pass --note TEXT to record them inline. (--override exists only for a genuine can't-publish case — e.g. no network — and is recorded as a bypass, visible to the human, not a quiet way past this)"
			fi
		fi
	fi

	apex_member_merge "$manager" "$member" "$(jq -nc \
		--arg r "$round" --arg f "$findings" --arg n "$note" --argjson o "$bypassed" --arg c "$channel" \
		'{verdict_round:$r, verdict_findings:$f, verdict_note:$n, verdict_override:(if $o == 1 then "1" else "" end), verdict_channel:$c}')"
	apex_event "$manager" "$(jq -nc --arg s "$member" --arg r "$round" \
		--argjson f "$findings" --arg n "$note" --argjson o "$bypassed" --arg c "$channel" \
		'{event:"pair-verdict", session:$s, round:$r, findings:$f, note:$n, override:($o == 1), channel:$c}')"
	if (( bypassed )); then
		apex_event "$manager" "$(jq -nc --arg s "$member" --arg r "$round" --argjson f "$findings" \
			'{event:"pair-verdict-override", session:$s, round:$r, findings:$f}')"
	fi

	if (( findings == 0 )); then
		print "Verdict recorded for round ${round}: no findings worth addressing."
		print "When you stop, the PR is flipped to ready-for-review and the human is pinged."
	else
		print "Verdict recorded for round ${round}: ${findings} finding(s) worth addressing."
		print "When you stop, the worker is asked to address them; you will be re-invoked after it pushes."
	fi
}

# ─── event reporting (called from agent-tmux-status.sh hooks) ────────

# _record_status <manager> <session> <status>
#
# Durable log entry only — this never touches the manager's pane. Delivery
# into the manager's own context is pull-based: see `pending` below and
# scripts/apex-manager-notify.sh, wired to the manager's own
# UserPromptSubmit/SessionStart hooks. That split is the fix for the
# manager-pane collision bug (issue #5) — a keystroke injected here could
# splice into a human's in-flight input (or ghost autosuggestion text) with
# no way to tell the two apart from outside the pane, so nothing here ever
# writes to one.
_record_status() {
	local manager="$1" session="$2" st="$3"
	local role task facts summary
	role=$(_sopt "$session" @apex_role); [[ -z $role ]] && role=worker
	task=$(_sopt "$session" @apex_task)
	facts=$(_member_facts "$session")
	summary=$(_facts_line "$facts")

	apex_event "$manager" "$(jq -nc --arg s "$session" --arg st "$st" --arg sum "$summary" \
		'{event:"status", session:$s, status:$st, summary:$sum}')"
}

# DELTA_AGENT_EVENT (issue #87): an agent that sees its own lifecycle as
# events (the pi extension) hands the fact behind a set/notify/clear over as
# JSON, so the manager reads it instead of scraping the pane. Maps it to
# {log: the events.jsonl entry, rec: the member-record patch}, or nothing for
# an unknown shape. One per agent run and per dialog, never per tool call.
_APEX_AGENT_EVENT_JQ='
	((.title // "") | tostring | gsub("[[:cntrl:]]+"; " ") | .[0:220]) as $title
	| ((.kind // "") | tostring | .[0:20]) as $kind
	| if .event == "turn_start" then {log:{event:"turn_start"}, rec:{turn_started_at:$t, dialog:null}}
	  elif .event == "turn_end" then {log:{event:"turn_end"}, rec:{turn_ended_at:$t, dialog:null}}
	  elif .event == "dialog" then {log:{event:"dialog", kind:$kind, title:$title},
	                                rec:{dialog:{kind:$kind, title:$title, since:$t}}}
	  elif .event == "dialog_end" then {log:{event:"dialog_end"}, rec:{dialog:null}}
	  else empty end'

# _claude_event <manager> <member> <verb> <event> — record what a Claude Code
# hook reported (lib/claude-waiting.sh) and work out what it means. Sets REPLY to
# the verb to carry on with, "" for none. Prints, for agent-tmux-status.sh,
# "prompt=open" while a prompt is, and "pill=<verb>" when the pill should show
# something other than what <verb> alone says. 1 for a member that is not Claude
# Code: codex hooks send the same payloads, but not the events that clear them.
_claude_event() {
	local manager="$1" session="$2" verb="$3" ev="$4"
	local -a had
	# status, open prompts, those of the main conversation
	had=(${=$(apex_member_jq "$manager" "$session" -r '(.claude.prompts // []) as $p
		| select((.agent // "") == "" or .agent == "claude")
		| "\(.status // "-") \($p | length) \([$p[] | select(.agent == "")] | length)"')})
	(( ${#had} )) || return 1
	REPLY=$verb
	# Nothing to settle: the caller records the event along with the status.
	[[ $verb == (set|notify|clear) ]] && (( ! ${had[2]:-0} )) && return 0

	apex_member_merge "$manager" "$session" "{\"_event\":$ev}" "$_APEX_CLAUDE_EVENT_JQ"
	case $verb in
		notify)             return 0 ;;
		permission|session) REPLY=""; return 0 ;;
	esac
	# A subagent's prompt outlives what the main conversation does meanwhile.
	if [[ $(_claude_waiting "$manager" "$session") == permission-prompt* ]]; then
		print prompt=open
		if [[ ${had[1]:-} == attention ]]; then
			REPLY=""
			print pill=notify
		else
			# Not reported yet, so nothing to hold on to.
			[[ $verb == (set|clear) ]] || REPLY=""
		fi
		return 0
	fi
	case $verb in
		batch)
			REPLY=""
			[[ ${had[1]:-} == attention ]] && REPLY=set ;;
		interrupt)
			# Declining ends the turn, and no Stop follows.
			REPLY=""
			[[ ${had[1]:-} == attention ]] || (( ${had[3]:-0} )) && REPLY=clear ;;
	esac
	[[ -n $REPLY && $REPLY != "$verb" ]] && print pill=$REPLY
	return 0
}

# _claude_nested <manager> <member> — is this the hook of a Claude Code that the
# member's own agent runs, such as a `claude -p` in a tool call? It inherits
# TMUX_PANE, so its events arrive as the member's. The process tree tells, as in
# apex-claude-wait.sh, but is only walked for a conversation that is not the one
# on record: this runs for every tool call.
_claude_nested() {
	local have pid
	[[ ${DELTA_AGENT_EVENT:-} == *'"from":"claude"'* ]] || return 1
	have=$(apex_member_get "$1" "$2" agent_session_id 2>/dev/null)
	[[ -n $have && $have != "${DELTA_AGENT_SESSION_ID:-}" ]] || return 1
	pid=$(delta_agent_pid) || return 1
	delta_agent_self "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" >/dev/null
}

# event <set|notify|clear> — invoked in the member session's own context.
# event <permission|batch|interrupt|session> — Claude Code's PermissionRequest,
# PostToolBatch, Interrupt and SessionStart; see _claude_event.
# event injected <line> — the agent put its inbox up to <line> into its
# conversation (pi). Recorded only; not a status transition.
_cmd_event() {
	local verb="$1"
	local session manager
	# relink could not move the record here: once more.
	session=$(_cur_member) || { _cmd_relink >/dev/null 2>&1; session=$(_cur_member) } || return 0
	manager=$(_sopt "$session" @apex_session)
	[[ -n $manager ]] || return 0            # not an apex member; nothing to do
	APEX_SESSION="$manager"

	if _claude_nested "$manager" "$session"; then
		# Not the member's news. agent-tmux-status.sh has already set the pill, so
		# put that back.
		print prompt=open
		[[ $verb == (set|notify|clear) ]] \
			&& case $(apex_member_get "$manager" "$session" status 2>/dev/null) in
				working)   print pill=set ;;
				attention) print pill=notify ;;
				idle)      print pill=clear ;;
			esac
		return 0
	fi

	# A member without a record by now (_cur_member has brought along that of a
	# renamed one) was removed, and stays so: nothing below creates one.

	# First chance to learn this member's agent conversation id — see
	# _record_agent_session. Cheap after the first success, and it has to happen
	# here rather than at registration because the id does not exist yet then.
	_record_agent_session "$manager" "$session"

	if [[ $verb == injected ]]; then
		[[ ${2:-} == <1-> ]] || return 0
		apex_member_merge "$manager" "$session" "$(jq -nc --argjson l "$2" --argjson t "$(date +%s)" \
			'{inbox_injected_line:$l, inbox_injected_at:$t}')"
		apex_event "$manager" "$(jq -nc --arg s "$session" --argjson l "$2" \
			'{event:"inbox_injected", session:$s, line:$l}')"
		return 0
	fi

	local seq st claude_ev="" filter=. REPLY
	if [[ ${DELTA_AGENT_EVENT:-} == *'"from":"claude"'* ]] \
		&& _claude_event "$manager" "$session" "$verb" "$DELTA_AGENT_EVENT"; then
		claude_ev=$DELTA_AGENT_EVENT verb=$REPLY
	fi
	case "$verb" in
		set)    st=working ;;
		notify) st=attention ;;
		clear)  st=idle ;;
		*)      return 0 ;;
	esac

	local fact="" rec='{}'
	[[ -n ${DELTA_AGENT_EVENT:-} ]] && fact=$(printf '%s' "$DELTA_AGENT_EVENT" \
		| jq -c --argjson t "$(date +%s)" "$_APEX_AGENT_EVENT_JQ" 2>/dev/null | head -n 1)
	[[ -n $fact ]] && rec=$(printf '%s' "$fact" | jq -c .rec)
	if [[ -n $claude_ev ]]; then
		# Applying an event a second time changes nothing.
		filter=$_APEX_CLAUDE_EVENT_JQ
		rec="{\"_event\":$claude_ev}"
		[[ $verb == notify ]] || rec="{\"_event\":$claude_ev,\"claude\":{\"notice\":null}}"
	fi

	# Increment and claim seq in the same critical section as the status write:
	# reading it first, then merging, let two concurrent hook processes claim the
	# same number, and _settle below arms a callback keyed on it. The fact's
	# record patch rides in the same write, so _record_status below sees it.
	seq=$(apex_member_merge_bump "$manager" "$session" "$(jq -nc \
		--arg st "$st" --argjson t "$(date +%s)" --argjson rec "$rec" \
		'{status:$st, updated_at:$t} + $rec')" "$filter") || seq=""
	[[ -n $fact ]] && apex_event "$manager" "$(printf '%s' "$fact" \
		| jq -c --arg s "$session" '.log + {session:$s}')"

	case "$verb" in
		notify)
			# Blocked and waiting on input — record it now. The manager isn't
			# pushed this; it picks it up via `pending` on its next turn or on
			# resume (see scripts/apex-manager-notify.sh).
			_record_status "$manager" "$session" attention
			;;
		clear)
			# Stop fires at the end of EVERY assistant turn. Only record once the
			# session has actually settled: re-check the sequence number after a
			# quiet window. run-shell -d defers inside the tmux server, so this
			# outlives the short-lived hook process without a sleeping watcher.
			#
			# No seq means the bump above failed outright, and a callback keyed
			# on nothing has nothing to confirm: skip it rather than arm it
			# blank and rely on _cmd_settle's comparisons falling through.
			[[ -n $seq ]] && tmux run-shell -b -d "$APEX_QUIET_SECS" "$(_apex_quiet "$manager" _settle \
				"${(q-)SELF} _settle ${(q-)session} ${(q-)manager} ${seq}")" 2>/dev/null
			;;
	esac
}

# _settle <session> <manager> <seq> — internal, fired by run-shell -d.
#
# settled_seq dedupes this specific durable write (avoids one events.jsonl
# entry per settle callback if several were scheduled back to back). It is
# deliberately a separate field from pinged_seq: pinged_seq now tracks what
# the manager has actually pulled via `pending`, not what this function has
# attempted to record.
_cmd_settle() {
	local session="$1" manager="$2" seq="$3" armed="$1"
	local -i attempt=${4:-0}
	APEX_SESSION="$manager"
	session=$(_apex_member_current "$manager" "$armed")
	[[ $(apex_member_get "$manager" "$session" seq) == "$seq" ]] || return 0
	# Under another key the same seq can be a different turn: `recover` starts
	# over. Then only a member that is idle has anything to settle.
	[[ $session == "$armed" || $(apex_member_get "$manager" "$session" status) == idle ]] || return 0
	[[ $(apex_member_get "$manager" "$session" settled_seq) == "$seq" ]] && return 0
	apex_member_merge "$manager" "$session" "$(jq -nc --argjson seq "$seq" '{settled_seq:$seq}')"
	_record_status "$manager" "$session" idle

	# An outstanding deferred relay gets first refusal on this transition. It is
	# the cheapest moment to settle one: something in the pair has just stopped
	# working, which is precisely the new information a deferral is waiting for
	# (issue #49). Either it resolves as delivered — and the loop carries on
	# below, which is the common case when the *target* is the one settling,
	# having just finished the relayed work — or it consumed the transition, by
	# escalating or by deferring again, and there is nothing for the loop to
	# advance on top of.
	local drc=0 waits=false
	_pair_defer_settle "$manager" "$session" || drc=$?
	if (( ! drc )); then
		# A linked pair relays this idle transition to its partner and marks the
		# ping consumed, so the manager is not woken once per round-trip. The
		# status event above is still written either way — the durable log stays
		# complete whether or not the loop swallowed the ping.
		_pair_advance "$manager" "$session" || drc=$?
		waits=true
	fi
	if (( drc == 3 )); then
		# Another trigger is mid-decision, or the partner's record has yet to move to
		# its pane (issue #158). Give the transition back rather than
		# spending it: put settled_seq back so this seq is eligible again, and
		# re-arm the callback. Without that the transition is gone for good —
		# nothing else re-derives it — and the loop would sit still waiting on a
		# partner it never relayed to. The cost is one extra idle status event
		# per retry, which is the honest record of what happened.
		(( attempt += 1 ))
		local _PAIR_DEFER_SECS _PAIR_DEFER_MAX _PAIR_DEFER_TICKS _PAIR_DEFER_RETRIES
		_pair_defer_knobs
		if (( attempt > _PAIR_DEFER_RETRIES )); then
			if $waits; then
				_pair_advance "$manager" "$session" last || true
			else
				_pair_defer_wedged "$manager" "$session" "$attempt"
			fi
			return 0
		fi
		apex_member_merge "$manager" "$session" '{"settled_seq":""}'
		tmux run-shell -b -d "$APEX_QUIET_SECS" "$(_apex_quiet "$manager" _settle \
			"${(q-)SELF} _settle ${(q-)session} ${(q-)manager} ${seq} ${attempt}")" 2>/dev/null || true
	fi
	return 0
}

# ─── status ──────────────────────────────────────────────────────────

_cmd_status() {
	local as_json=false a
	for a in "$@"; do [[ $a == --json ]] && as_json=true; done

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	local -a rows=()
	local s facts stored merged eff unclear n
	local -a unclears=()
	for s in ${(f)"$(apex_members "$manager")"}; do
		[[ -z $s ]] && continue
		unclear=$(_member_unclear "$manager" "$s") && unclears+=("  $s  — $unclear") || unclear=""
		facts=$(_member_facts "$s" --with-pane-input --with-remote)
		stored=$(apex_member_jq "$manager" "$s" -c .) || stored=""
		[[ -z $stored ]] && stored='{}'
		# Only claude records a mode per turn; for any other agent
		# permission_mode holds its own argv and there is nothing to compare.
		# No transcript is the common case, not an error — `|| eff=""` keeps
		# it from ending status under err_return.
		eff=""
		if [[ $(printf '%s' "$stored" | jq -r '.agent // ""') == (claude|) ]]; then
			eff=$(_claude_effective_mode \
				"$(printf '%s' "$stored" | jq -r '.worktree // ""')" \
				"$(printf '%s' "$stored" | jq -r '.agent_session_id // ""')") || eff=""
		fi
		merged=$(printf '%s\n%s\n' "$stored" "$facts" \
			| jq -s --arg eff "$eff" --arg unclear "$unclear" '.[0] * .[1] + {effective_permission_mode:$eff}
				| if $unclear != "" then .unclear = $unclear else . end
				| if .claude then .claude |= {prompts, notice} else . end')
		# Looked for here as well as recorded: a full disk takes no record.
		n=$(_inbox_held "$manager" "$s")
		[[ -z $n ]] || merged=$(printf '%s' "$merged" | jq --argjson n "$n" '. + {inbox_held:$n}')
		rows+=("$merged")
	done

	if $as_json; then
		local events
		events=$(tail -n 40 "$(apex_events_file "$manager")" 2>/dev/null | jq -sc '.' 2>/dev/null)
		[[ -z $events ]] && events='[]'
		printf '%s\n' "${rows[@]}" \
			| jq -s --arg m "$manager" --argjson ev "$events" \
				--arg auth "$(_apex_status_authority "$manager")" \
				--arg selfrev "$(_apex_status_authority "$manager" self_review)" \
				--arg reap "$(_apex_status_authority "$manager" auto_reap)" \
				--argjson confirmed "$(_apex_status_confirmed "$manager")" \
				'{manager:$m, merge_authority:$auth, self_review_authority:$selfrev,
				  auto_reap:$reap, confirmed:$confirmed,
				  members:., recent_events:$ev}'
		return
	fi

	print -r -- "Apex manager: $manager"
	print -r -- "State: $(apex_dir "$manager")"
	print "Authority: $(apex_authority_describe "$(_apex_status_authority "$manager")" \
		"$(_apex_status_authority "$manager" self_review)")"
	local confirmed
	confirmed=$(_apex_status_confirmed "$manager")
	local repo rreap=unknown
	repo=$(_apex_authority_repo "$manager") && rreap=$(apex_authority_reap_state "$(apex_repo_key "$repo" 2>/dev/null)")
	print "           $(apex_auto_reap_describe "$rreap" "$confirmed")"
	print "           $(apex_confirmed_describe "$confirmed")"
	_apex_blocked_line "$manager"
	if (( ${#rows} == 0 )); then
		print "\nNo members yet. Spawn one with: ${SELF##*/} spawn --issue N"
		return
	fi
	print ""
	# AGENT is wide because "needs-attention" now carries its reason inline —
	# the boolean on its own was the defect (issue #63), so the reason travels
	# in the column the manager already reads rather than in a footnote it
	# might not.
	printf '%-34s %-8s %-34s %-12s %s\n' SESSION ROLE AGENT TASK STATE
	local r
	for r in "${rows[@]}"; do
		printf '%s' "$r" | jq -r '
			[ .session,
			  (.role // "?"),
			  (if .unclear then "UNCLEAR"
			    elif .alive|not then "dead"
			    elif .agent == "exited" then "agent-exited"
			    elif .agent == "needs-attention" then
			      "needs-attention(" + (if (.attention_reason // "") != "" then .attention_reason else "unknown" end) + ")"
			    else (.agent // "?") end),
			  ((if .issue != "" and .issue != null then "issue#" + .issue
			    elif .review_pr != "" and .review_pr != null then "pr#" + .review_pr
			    else "-" end)),
			  ([ (if .branch != "" then .branch else empty end),
			     (if .pr_number != "" then "PR#" + .pr_number
			        + (if .pr_draft == "true" then " draft" else "" end)
			        + (if .pr_state != "" and .pr_state != "OPEN" then " " + (.pr_state|ascii_downcase) else "" end)
			      else empty end),
			     (if .branch == "" then empty
			      elif .commits_ahead == null then "unpushed?"
			      elif .commits_ahead > 0 then (.commits_ahead|tostring) + " ahead"
			      else empty end),
			     (if .dirty then "dirty" else empty end) ] | join(", "))
			] | @tsv' \
		| while IFS=$'\t' read -r c1 c2 c3 c4 c5; do
			printf '%-34s %-8s %-34s %-12s %s\n' "$c1" "$c2" "$c3" "$c4" "$c5"
		done
	done
	(( ! ${#unclears} )) || print -rl -- "" $unclears
	# An agent pane can show text sitting unsent in its input box. That text is
	# very often Claude Code's own autosuggestion — it predicts a plausible next
	# input and paints it into the idle box — and from outside the pane it is
	# indistinguishable from something having been typed or injected there
	# (issue #10). Name that ambiguity here so nobody spends an hour chasing a
	# delivery bug that isn't one, and nobody submits a guess by accident.
	local unsent=()
	local u
	for r in "${rows[@]}"; do
		# Not for a member at a permission dialog: the dialog is drawn in the
		# same box as the prompt, so `_pane_input_line` reads its selected
		# choice ("1. Yes") as pending input. Reporting that as unsent text is
		# worse than saying nothing — it invites submitting it, which is
		# answering a safety prompt by accident.
		u=$(printf '%s' "$r" | jq -r '
			if .attention_reason == "permission-prompt" or .attention_reason == "dialog" then empty
			else "\(.session)\t\(.pane_input // "")" end')
		[[ ${u#*$'\t'} == "" ]] || unsent+=("$u")
	done
	if (( ${#unsent} )); then
		print "\nUnsent text in member input boxes:"
		for r in "${unsent[@]}"; do
			printf '  %-32s %s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
		done
		print "  This is usually the agent's OWN autosuggestion (Claude Code predicts a"
		print "  next input into the empty box), not an instruction that failed to send"
		print "  and not stray injected text. 'send' clears it before delivering, so you"
		print "  do not need to; do not submit it by hand unless you actually want it."
		local -a kept=()
		for r in "${unsent[@]}"; do
			[[ $(apex_member_get "$manager" "${r%%$'\t'*}" agent) == codex && ${r#*$'\t'} != '[apex from:'* ]] \
				&& kept+=("${r%%$'\t'*}")
		done
		(( ${#kept} )) && print -rl -- "  Not so for codex: 'send' leaves the box of ${(j:, :)kept} alone and types nothing" \
			"  until someone has cleared it in the pane."
	fi

	# The reason alone says which of the three situations a member is in; the
	# dialog's own text says what the answer should be. In the seven-hour case
	# this was written for, the correct answer was *decline*, and nothing short
	# of the command text could have told the manager that — so print it here
	# rather than making it a second `tmux capture-pane` the manager only runs
	# once it already suspects something.
	local blocked=()
	# Declared outside the render loop below — see _attention_reason_of on why
	# a repeated bare `local` inside a loop starts printing itself.
	local bs="" rest=""
	for r in "${rows[@]}"; do
		u=$(printf '%s' "$r" | jq -r '
			if .alive and .agent == "needs-attention"
			   and (.attention_reason // "") != ""
			   and .attention_reason != "idle"
			then "\(.session)\t\(.attention_reason)\t\(.attention_detail // "")"
			else empty end')
		[[ -n $u ]] && blocked+=("$u")
	done
	if (( ${#blocked} )); then
		print "\nMembers waiting on a decision:"
		for r in "${blocked[@]}"; do
			bs=${r%%$'\t'*}; rest=${r#*$'\t'}
			printf '  %-32s %s\n' "$bs" "${rest%%$'\t'*}"
			[[ -n ${rest#*$'\t'} ]] && printf '  %-32s %s\n' "" "${rest#*$'\t'}"
		done
		print "  A permission-prompt member is blocked until someone answers it and will"
		print "  not transition again, so it will not ping again either. So is a dialog"
		print "  (pi) member. Read the text, then answer in its pane — declining is often"
		print "  the right call. An"
		print "  interrupted member is alive but done responding: '${SELF##*/} send' it."
	fi

	local gone=()
	for r in "${rows[@]}"; do
		u=$(printf '%s' "$r" | jq -r '
			if .alive|not then "\(.session)\tits pane is gone"
			elif .agent == "exited" then "\(.session)\tits pane is still there, with no agent in it"
			else empty end')
		[[ -n $u ]] && gone+=("$u")
	done
	if (( ${#gone} )); then
		print "\nMembers with no running agent:"
		for r in "${gone[@]}"; do
			printf '  %-32s %s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
		done
		print "  They will not answer or move on by themselves. '${SELF##*/} recover' lists"
		print "  what it can restart, and 'recover --yes' does it."
	fi

	local stuck=()
	for r in "${rows[@]}"; do
		u=$(printf '%s' "$r" | jq -r 'if .inbox_held then "\(.session)\t\(.inbox_held) unread" else empty end')
		[[ -n $u ]] && stuck+=("$u")
	done
	if (( ${#stuck} )); then
		print "\nMessages held back:"
		for r in "${stuck[@]}"; do
			printf '  %-32s %s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
		done
		print -r -- "  'check' cannot hand them over and mark them (disk full, $(apex_dir "$manager")/inbox"
		print "  or a lock file in it not writable, jq failing, or its reader gone). They arrive once it can."
	fi

	# Said here, not only in --json, because a member in a stricter mode than
	# it was spawned in does not look broken: it stalls on denials, and the
	# spawn flag in its record argues the opposite (see _claude_effective_mode).
	local drift=()
	for r in "${rows[@]}"; do
		u=$(printf '%s' "$r" | jq -r '
			if .alive and (.permission_mode // "") != ""
			   and .effective_permission_mode != ""
			   and .effective_permission_mode != .permission_mode
			then "\(.session)\t\(.effective_permission_mode)\t\(.permission_mode)"
			else empty end')
		[[ -n $u ]] && drift+=("$u")
	done
	if (( ${#drift} )); then
		print "\nMembers running in a different permission mode than they were spawned with:"
		for r in "${drift[@]}"; do
			bs=${r%%$'\t'*}; rest=${r#*$'\t'}
			printf '  %-32s running %s, spawned %s\n' "$bs" "${rest%%$'\t'*}" "${rest#*$'\t'}"
		done
		print "  Policy or a mode switch in the pane can override the spawn flag. In auto"
		print "  mode any command no allow rule matches goes to a classifier that can deny"
		print "  it — PR comments included — so expect denials rather than prompts."
	fi

	print "\nRecent events:"
	tail -n 8 "$(apex_events_file "$manager")" 2>/dev/null \
		| jq -r '"  " + (.at|todate) + "  " + .event + "  " + (.session // "")' 2>/dev/null
}

# ─── pending ─────────────────────────────────────────────────────────

# pending [--mark-delivered] — one summary line per member whose current
# idle/attention status hasn't been delivered to the manager yet.
#
# This is the entire delivery mechanism for manager pings (see `_record_status`
# above): scripts/apex-manager-notify.sh calls this from the manager's own
# UserPromptSubmit/SessionStart hooks and hands the output to Claude as
# context, so a human can run it by hand for the same view the manager gets.
# Read-only unless --mark-delivered is passed, in which case each reported
# member's pinged_seq is advanced to its current seq so it isn't reported
# again next time. What cannot be marked is not printed, or every later call
# would hand it over again; the status is then 74.
#
# Only idle/attention are ever reported — a member mid-turn ("working" or
# "starting") has nothing actionable to say yet, and reporting on every seq
# bump would spam every intermediate transition instead of just the state
# that matters when the manager actually looks.
# Reportability, defined once. Three things ask "would `pending` report this
# member": `_cmd_pending` below, and both of `_apex_pending_sig`'s paths (the
# slurped jq and its per-file fallback). They must agree exactly — the
# watcher's whole job is to nudge precisely when `pending` has something to
# say — and they cannot be checked against each other by any test that does
# not already know the answer, so they share the expression instead.
#
# A member is reportable when its seq has moved past pinged_seq AND it is
# either resting (idle/attention) or carrying a pair escalation. The
# escalation clause is why `status` alone will not do: a terminal pair
# escalation is reported on its own merit, because the partner's relay can
# wake the member back into `working` before the manager next pulls, which
# would otherwise defer "READY FOR HUMAN REVIEW" by a whole agent turn —
# likeliest in exactly the cases that need it soonest.
#
# The second half of the predicate is the member that never reached its first
# turn (issue #42). `starting` is written once, at registration, and is only
# ever moved off by the member's own hooks — so an agent whose launch failed,
# whose hooks are not wired, or that came back from `recover` and is sitting at
# an empty prompt stays `starting` with seq 0 for as long as the pane lives,
# and every reporting path used to agree it had nothing to say. That was a
# silent 24h stall on two workers. Past APEX_STARTING_STALE seconds, never
# having taken a turn is not a state, it is a failure, so report it.
#
# Gated on seq 0 as well as on status, not status alone: a member that has run
# turns and is somehow back at `starting` has a live agent and a different
# problem. And gated on `spawned_at` being present — records written before
# that field existed read as "spawned just now" and are never called stale,
# which is the safe direction for a check whose false positive tells the
# manager to go poke a healthy worker.
#
# Note that this reports *once*, like every other reportable state: the
# `--mark-delivered` CAS advances pinged_seq to 0, which equals the stalled
# member's seq, so the member falls out of the predicate again. One nudge is
# the whole point — it breaks the silence and hands the manager a member key.
# It deliberately does not keep repeating, because a manager that has been
# told and has chosen to wait should not be re-interrupted every minute.
_APEX_REPORTABLE_JQ='def stale_after:
	(env.APEX_STARTING_STALE | tonumber?)
	// (env._APEX_STARTING_STALE_DEFAULT | tonumber?)
	// 900;
def stalled_start:
	.status == "starting"
	and (.seq // 0) == 0
	and (([.spawned_at // 0, .recovered_at // 0] | max) as $since
	     | $since > 0 and (now - $since) >= stale_after);
# Finished, so a closed pane is not news: half of a completed pair that has done
# nothing since (a pair completed before pair_done_seq has none), or idle and
# already delivered, outside a running pair and not merely relinked or
# restarted. The watcher, stalled_attention and `pending` all go by this.
def finished:
	(.pair_state == "complete" and (.pair_done_seq // .pinged_seq // -1) == (.seq // 0))
	or ((.seq // 0) == (.pinged_seq // -1) and .status == "idle"
	    and .pair_state != "active" and .relinked.seq != (.seq // 0));
def attn_stale_after:
	(env.APEX_ATTENTION_STALE | tonumber?)
	// (env._APEX_ATTENTION_STALE_DEFAULT | tonumber?)
	// 900;
def stalled_attention:
	.status == "attention"
	and (.updated_at != null)
	and (now - .updated_at) >= attn_stale_after
	and (.attention_escalated_seq // -1) != (.seq // 0)
	and .gone == null
	# A pair completed before pair_done_seq may still get one reminder: rest and
	# a prompt look the same in its record.
	and ((finished and .pair_done_seq != null) | not);
# Being reaped. Bounded, so that a reap that was killed does not hide a member
# for good.
def reaping: (now - (.reaping // 0)) < 600;
# The watcher found its agent gone and the manager has not been told. No seq
# bump for this: that would cancel a pending settle.
def unreported_gone: .gone != null and .gone != .gone_pinged and (finished | not);
# `check` could not save its read position, and the manager has not been told.
def unreported_stuck: .inbox_stuck != null and .inbox_stuck != .inbox_stuck_pinged;
def reportable:
	(reaping | not)
	and ((((.seq // 0) != (.pinged_seq // -1))
	      and (((.pair_message // "") != "")
	           or .status == "idle" or .status == "attention"
	           or stalled_start))
	     or stalled_attention
	     or unreported_gone
	     or unreported_stuck);
def sig_tail:
	"#\(.seq // 0)\(if (.pair_message // "") != "" then "!" else "" end)"
	+ (if unreported_gone then "x\(.gone)" else "" end)
	+ (if unreported_stuck then "s\(.inbox_stuck)" else "" end);
'

# How long a member may sit at `starting`, never having taken a turn, before
# `reportable` calls it a failure. Generous by default: a cold agent launch on a
# loaded machine is seconds, not minutes, but a spawn that is merely slow must
# never be reported as broken.
#
# Exported because the predicate reads it out of the environment rather than
# taking it as a `--argjson` binding, and a value set in the invoking shell
# without `export` would otherwise be invisible to jq while looking configured.
#
# Reading it there, and reading the clock via jq's own `now`, is what keeps the
# predicate a *self-contained* string. The alternative — two bindings every
# reader has to remember to pass — puts back exactly the drift the shared
# definition exists to prevent (issue #23), and fails in the worst available
# direction: a reader that forgets them makes jq exit non-zero, which reads as
# "nothing to report" on every path at once. `tonumber?` on both branches is
# the same argument for a garbage value: clamp in the predicate, where no caller
# can skip it, rather than at a door there is no single one of. That is also why
# the last fallback is a literal and not the env lookup: an env var can be
# absent, and `stale_after` returning null would make `>= stale_after` true for
# every member — reporting healthy workers, the one direction this check must
# not fail in. The literal is a backstop, not a second configuration point, and
# `tests/apex-watch.test.sh` pins it equal to the binding below.
#
# One binding for the number otherwise, referenced everywhere it is needed — the
# default itself, the predicate's fallback, and the warning that quotes it.
# Written out three times it would drift, and the failure is quiet in the worst
# way: a clamp that reverts to one value while the warning names another.
_APEX_STARTING_STALE_DEFAULT=900

# How long a member may sit in `attention` after its one delivery before
# `reportable` says it again — the second half of the issue-#63 fix, and the
# half that actually closes the seven-hour hole.
#
# The first report of an `attention` member goes out on its seq bump like any
# other transition, and then the reporting stops, because reporting is keyed
# on transitions and a *blocked* member has none left to make. The condition
# most in need of reporting is the one that stops generating reports, so "no
# news" and "still working" read identically. Past this threshold, silence in
# `attention` is itself the event.
#
# Unlike `stalled_start` this is not gated on the reason. A member Claude Code
# has explicitly said wants input, still wanting it a quarter of an hour
# later, is worth one line whichever of the reasons it is — and gating on the
# reason would put the pane heuristic on the critical path of the escalation
# that exists because the heuristic might be wrong. The reason is reported
# alongside, live, so the manager still learns which case it is.
_APEX_ATTENTION_STALE_DEFAULT=900

# Two clamps, because the diagnostic and the safety net are independent and only
# one of them can be inside the predicate. `<->` is the stricter test of the two
# and it runs here: `tonumber?` screens non-numeric, not nonsense, so it takes
# `15m` for 900 without a word — the operator asked for fifteen minutes and got
# fifteen minutes of a different unit — and accepts `-5`, which makes
# `(now - .spawned_at) >= -5` true for a member spawned a second ago and reports
# every starting member at once. Say so and use the default instead; the
# predicate's own clamp stays as the backstop for values that never came through
# here.
if [[ -n ${APEX_STARTING_STALE:-} && $APEX_STARTING_STALE != <-> ]]; then
	print -u2 "${SELF:-tmux-apex}: APEX_STARTING_STALE='${APEX_STARTING_STALE}' is not a whole number of seconds; using ${_APEX_STARTING_STALE_DEFAULT}"
	APEX_STARTING_STALE=$_APEX_STARTING_STALE_DEFAULT
fi
APEX_STARTING_STALE=${APEX_STARTING_STALE:-$_APEX_STARTING_STALE_DEFAULT}

# Same clamp, same reasoning, same failure direction as APEX_STARTING_STALE
# above: a garbage value here would make `(now - .updated_at) >= x` true for
# every member and report the whole team at once.
if [[ -n ${APEX_ATTENTION_STALE:-} && $APEX_ATTENTION_STALE != <-> ]]; then
	print -u2 "${SELF:-tmux-apex}: APEX_ATTENTION_STALE='${APEX_ATTENTION_STALE}' is not whole seconds; using ${_APEX_ATTENTION_STALE_DEFAULT}"
	APEX_ATTENTION_STALE=$_APEX_ATTENTION_STALE_DEFAULT
fi
APEX_ATTENTION_STALE=${APEX_ATTENTION_STALE:-$_APEX_ATTENTION_STALE_DEFAULT}
export APEX_STARTING_STALE _APEX_STARTING_STALE_DEFAULT
export APEX_ATTENTION_STALE _APEX_ATTENTION_STALE_DEFAULT

# pending [--mark-delivered] [--codex-thread=<id>] — the second sends the events to
# that codex conversation instead of printing them, for _apex_watch_codex. Then it
# returns _codex_queue's status, 75 when another consumer had the lock, or 74
# when none could be marked. Unless that is 0 the events are still pending.
_cmd_pending() {
	local mark=false thread="" a
	for a in "$@"; do
		case $a in
			--mark-delivered) mark=true ;;
			--codex-thread=*) thread=${a#*=} ;;
		esac
	done

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	# One consumer at a time. A Claude manager has several that can run at once
	# (a turn's own hooks and the background waiter), and marking happens after
	# printing, so two of them would both hand over the same events. Losing the
	# wait prints nothing: whoever holds the lock is delivering, and anything it
	# leaves stays pending.
	local lock="$(apex_dir "$manager")/pending.lock"
	if $mark && ! apex_lock_acquire "$lock"; then
		[[ -n $thread ]] && return 75
		return 0
	fi

	local s st seq rawseq role task facts summary pair_msg spawned age
	local attn_reason attn_detail attn_note esc since stuck stuck_note stuck_new apane
	integer held=0
	# What to say, and what to merge into each member (key, patch, seq) once said.
	local -a events=() marks=()
	for s in ${(f)"$(apex_members "$manager")"}; do
		[[ -z $s ]] && continue

		# Whether this member is reportable is decided by the *shared* jq
		# definition, not re-expressed here. It used to be: this loop tested
		# `status` and `seq != pinged_seq` in shell, while the watcher's gate
		# tested the same thing in jq. Two copies of one decision is bad
		# enough; two copies in two *languages* is worse, because no shared
		# test can fail to compile and the byte-equality check that keeps the
		# gate's own two jq paths honest cannot reach across to shell. That
		# drift already happened once — the gate returned empty while
		# `pending` said READY FOR HUMAN REVIEW, suppressing the handoff the
		# whole ~1s tick exists to buy (issue #23).
		#
		# The watcher's gate keeps its slurped jq: it runs once a second and
		# must not touch `_member_facts`, so the two still *enumerate* members
		# differently. Only the predicate is shared, which is the part that
		# drifted.
		jq -e "$_APEX_REPORTABLE_JQ"'reportable' \
			"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1 || continue

		# Marked after it is handed over, so first see that the record takes a
		# write: an event that cannot be marked would be handed over on every
		# call (issue #121).
		if $mark && ! apex_member_merge_existing "$manager" "$s" '{}'; then
			# One that was reaped since has nothing left to report.
			! apex_member_exists "$manager" "$s" || (( ++held ))
			continue
		fi

		st=$(apex_member_get "$manager" "$s" status)
		pair_msg=$(apex_member_get "$manager" "$s" pair_message)
		rawseq=$(apex_member_get "$manager" "$s" seq)
		seq=$rawseq; [[ -z $seq ]] && seq=0

		# The record answers for a pane that has closed, and took its options.
		role=$(_sopt "$s" @apex_role); [[ -n $role ]] || role=$(apex_member_get "$manager" "$s" role)
		[[ -n $role ]] || role=worker
		task=$(_sopt "$s" @apex_task)
		[[ -n $task ]] || task=$(jq -r 'if (.review_pr // "") != "" then "pr:\(.review_pr)"
			elif (.issue // "") != "" then "issue:\(.issue)" else "" end' \
			"$(apex_member_file "$manager" "$s")" 2>/dev/null)
		facts=$(_member_facts "$s")
		summary=$(_facts_line "$facts")
		stuck=$(apex_member_get "$manager" "$s" inbox_stuck) stuck_note="" stuck_new=""
		! jq -e "$_APEX_REPORTABLE_JQ"'unreported_stuck' \
			"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1 || stuck_new=1
		[[ -z $stuck ]] || stuck_note=" Messages to it are held back: 'check' cannot hand them over and mark them (disk full, $(apex_dir "$manager")/inbox or a lock file in it not writable, jq failing, or its reader gone). They arrive once it can."

		# Marked as gone, but an agent is running: drop the mark, and the member
		# with it unless something else is to report. Left on, it would be
		# reported on every pull.
		if [[ $(printf '%s' "$facts" | jq -r .agent) != exited ]] \
			&& jq -e "$_APEX_REPORTABLE_JQ"'unreported_gone' \
				"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1; then
			$mark && { apex_member_merge_existing "$manager" "$s" '{}' 'del(.gone, .gone_pinged)' || true }
			jq -e "$_APEX_REPORTABLE_JQ"'del(.gone, .gone_pinged) | reportable' \
				"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1 || continue
		fi

		# Why this member wants attention, and whether it is being reported
		# only because it has been wanting it for a while (issue #63). See
		# _member_facts for where the reason comes from. It is worked out now,
		# not when the flag flipped: a dialog can render a beat after that, and
		# be answered before this.
		attn_reason=""; attn_detail=""; attn_note=""; esc=false
		if [[ $st == attention ]]; then
			attn_reason=$(printf '%s' "$facts" | jq -r '.attention_reason // ""')
			attn_detail=$(printf '%s' "$facts" | jq -r '.attention_detail // ""')
			# Approved since, with the tool still running: no hook says so, and
			# there is nothing left to answer. Corrected here, because until
			# the next hook it would be reported on every pull.
			if [[ -z $pair_msg && $(printf '%s' "$facts" | jq -r .agent) == working ]]; then
				if $mark; then
					apex_member_merge_cas "$manager" "$s" "$(jq -nc --argjson seq "$seq" --argjson t "$(date +%s)" \
						'{status:"working", updated_at:$t, pinged_seq:$seq}')" seq "$rawseq" \
						&& { apane=$(_member_agent_pane "$manager" "$s"); apane=${apane:-$(_member_pane "$s")}
							_sset ":$apane" @agent_working 1
							tmux set-option -u -p -t "$apane" @agent_needs_attention
							"${SCRIPTS}/agent-icons-refresh.sh" "$(_member_session "$s")" } >/dev/null 2>&1 || true
				fi
				# A stuck inbox the manager has not heard of is still to be said.
				[[ -n $stuck_new ]] || continue
				st=working
			else
				[[ -z $attn_reason ]] && attn_reason=unknown
				jq -e "$_APEX_REPORTABLE_JQ"'stalled_attention' \
					"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1 && esc=true
			fi
		fi
		local gone="" relinked=""
		case "$(printf '%s' "$facts" | jq -r 'if .alive|not then "dead" else .agent end')" in
			dead)   gone="its pane is gone" ;;
			exited) gone="its pane is still there, with no agent in it" ;;
		esac
		local gone_at=""
		if [[ -n $gone ]] && jq -e "$_APEX_REPORTABLE_JQ"'finished' \
			"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1; then
			gone="" attn_reason="" attn_note=""
		fi
		if [[ -n $gone ]]; then
			gone_at=$(apex_member_get "$manager" "$s" gone)
			[[ -n $gone_at ]] || gone_at=$(date +%s)
			gone=" No agent is running for it (${gone}), so it will not answer or move on by itself, and may not have finished. '${SELF} recover ${(q)s}' shows how it would be restarted; add --yes to do it."
			attn_reason="" attn_note=""
		elif [[ $st == idle ]]; then
			relinked=$(jq -r 'select(.relinked.seq == (.seq // 0)) | .relinked.was' \
				"$(apex_member_file "$manager" "$s")" 2>/dev/null)
			[[ $(apex_member_get "$manager" "$s" relinked) == *'"how":"restart"'* ]] \
				&& [[ -n $relinked ]] && relinked=restart
			case $relinked in
				restart)   relinked=" Its agent was started again in the same pane while it was recorded as waiting on someone. Nothing is waiting there now, but it has not necessarily finished." ;;
				attention) relinked=" Its pane was lost while it was waiting on someone, and its conversation was continued in a new pane. Nothing is waiting there now, but it has not necessarily finished." ;;
				working)   relinked=" Its pane was lost mid-turn, and its conversation was continued in a new pane. It has not necessarily finished." ;;
			esac
		fi
		[[ -n $gone ]] || case "$attn_reason" in
			permission-prompt)
				attn_note=" It is stopped at a permission/safety dialog it cannot dismiss itself, so it will not move or report again until someone answers it. \`bypassPermissions\` does not override the safety classifier. Read the dialog text, then answer in its pane — declining is often the right call.${attn_detail:+ Dialog: ${attn_detail}}" ;;
			dialog)
				attn_note=" It is blocked on a dialog its agent reported (not read off the pane), and will not move or report again until someone answers it in its pane.${attn_detail:+ Dialog: ${attn_detail}}" ;;
			interrupted)
				attn_note=" Its turn died mid-response, so the agent is alive and idle but has no intention of continuing, and may have uncommitted work. Tell it to carry on with '${SELF} send ${(q)s} <continue where you left off>'.${attn_detail:+ Pane: ${attn_detail}}" ;;
			unknown)
				attn_note=" Its pane shows neither a dialog nor a ready input box, so why it is waiting could not be determined — look at it with 'tmux capture-pane -p -t ${(q)s}' before assuming it is fine." ;;
		esac
		# Only the escalation says how long, because only there is the
		# duration the reason for the line existing at all.
		if $esc && [[ -z $gone ]]; then
			since=$(apex_member_get "$manager" "$s" updated_at)
			[[ $since == <-> ]] && attn_note=" It has been waiting $(( $(date +%s) - since ))s and has not transitioned since, which is why this is being raised without being asked — a blocked member generates no further pings.${attn_note}"
		fi

		# Reaped or moved while all of the above was being read: none of it is
		# news, and some of it is what was left half way.
		jq -e "$_APEX_REPORTABLE_JQ"'reaping | not' \
			"$(apex_member_file "$manager" "$s")" >/dev/null 2>&1 || continue

		if [[ -n $pair_msg ]]; then
			events+=("[apex] session=${s} role=${role} ${task:+task=${task} }— ${pair_msg} (${summary})${gone:+.${gone}}${stuck_note}")
		elif [[ -n $gone ]]; then
			events+=("[apex] session=${s} role=${role} ${task:+task=${task} }status=${st}(agent-exited) — ${summary}.${gone}${stuck_note}")
		elif [[ $st == starting && -z $stuck_new ]]; then
			# A stalled start needs a different line from every other report,
			# because the manager's usual reflex — read the member's facts, decide
			# what to tell it next — is wrong here. Nothing has happened yet, the
			# facts line describes a worktree nobody has touched, and the actual
			# question is whether the agent is even running. Say that, and say the
			# two things that fix it.
			spawned=$(apex_member_get "$manager" "$s" recovered_at)
			[[ -n $spawned ]] || spawned=$(apex_member_get "$manager" "$s" spawned_at)
			age=""
			[[ $spawned == <-> ]] && age=" for $(( $(date +%s) - spawned ))s"
			events+=("[apex] session=${s} role=${role} ${task:+task=${task} }status=starting${age} — it has never taken a turn. Its agent may have failed to launch, its hooks may not be wired (${SELF} doctor), or it was recovered and is waiting at an empty prompt. Look at the pane, then either '${SELF} send ${(q)s} <continue where you left off>' or recover/respawn it. Not reported again unless it changes.")
		else
			# attention carries its reason inline: from the ping line alone,
			# "blocked at a dialog nobody can answer" and "ended its turn at
			# an empty prompt" used to read identically (issue #63).
			events+=("[apex] session=${s} role=${role} ${task:+task=${task} }status=${st}${attn_reason:+(${attn_reason})} — ${summary}.${attn_note}${relinked}${stuck_note} Full state: ${SELF} status --json")
		fi

		# pair_message is a one-shot escalation, not a status field: clearing
		# it on delivery keeps a later idle transition of the same member
		# from re-reporting a resolved round as if it were fresh.
		#
		# Compare-and-set on seq, because this is the one writer whose
		# correctness depends on a value it just read: if the member has
		# transitioned since, marking that seq delivered would swallow a
		# transition the manager never saw. A failed CAS re-reports the member
		# (and, for a pair escalation, repeats it) on the next pull — the safe
		# direction, and it self-heals in one round-trip.
		#
		# A staleness escalation needs its own marker rather than riding on
		# pinged_seq. pinged_seq already equals seq by the time it fires — the
		# member's one transition was delivered long ago — so advancing it
		# marks nothing, and the escalation would repeat on every pull. Record
		# the seq it escalated instead: one line per attention episode, and a
		# later transition (new seq) earns a fresh one.
		if $mark; then
			marks+=("$s" "$(jq -nc \
				--argjson seq "$seq" --arg msg "$pair_msg" --argjson esc "$esc" --arg gone "$gone_at" \
				--arg stuck "$stuck" --arg st "$st" --arg new "$stuck_new" \
				'(if $st == "starting" and $new != "" then {} else {pinged_seq:$seq} end)
				 + (if $gone == "" then {} else {gone:($gone|tonumber), gone_pinged:($gone|tonumber)} end)
				 + (if $stuck == "" then {} else {inbox_stuck_pinged:($stuck|tonumber)} end)
				 + (if $msg == "" then {} else {pair_message:""} end)
				 + (if $esc then {attention_escalated_seq:$seq} else {} end)')" "$rawseq")
		fi
	done

	# Handed over first, marked after, so that what did not arrive stays pending.
	# The lock covers both: codex's own prompt hook asks for the same events as
	# soon as the queued message starts a turn.
	local rc=0
	if (( ${#events} == 0 )); then
		:
	elif [[ -n $thread ]]; then
		_codex_queue "$thread" "[apex] A member changed state. Pending events since you last checked; review them and act:
${(F)events}" || rc=$?
	else
		print -rl -- "${events[@]}"
	fi
	if (( rc == 0 )); then
		for s a rawseq in "${(@)marks}"; do
			apex_member_merge_cas "$manager" "$s" "$a" seq "$rawseq" || true
			# `check` may have cleared the episode since it was read.
			[[ $a != *inbox_stuck_pinged* ]] || apex_member_merge "$manager" "$s" '{}' \
				'if .inbox_stuck == null then del(.inbox_stuck_pinged) else . end' || true
		done
	fi
	if $mark; then apex_lock_release "$lock"; fi
	if (( held )); then
		print -ru2 -- "tmux-apex: pending: $held event(s) held back, they cannot be marked delivered (disk full, or $(apex_members_dir "$manager") not writable)"
		[[ -n $thread ]] && (( ${#events} )) || rc=74
	fi
	return $rc
}

# ─── reap ────────────────────────────────────────────────────────────

# _dir_ignores_itself <worktree> <dir> — does its own .gitignore ignore all that
# is in it, as a tool's cache directory does? A tracked one is a rule of the
# project's about what is in there, and not that.
_dir_ignores_itself() {
	local file="$1/$2/.gitignore" line
	local -i all=0
	[[ -f $file && ! -L $file ]] || return 1
	! git -C "$1" ls-files --error-unmatch -- ":(literal)$2/.gitignore" >/dev/null 2>&1 || return 1
	for line in "${(@f)$(<$file)}"; do
		line=${line%$'\r'}
		[[ $line != \#* && -n ${line// } ]] || continue
		[[ ${line// } == '*' ]] || return 1
		all=1
	done
	(( all ))
}

# _in_main_tree <worktree> <main tree> <path> — is nothing lost with the
# worktree's copy: the main tree has the same content, or it is a link to it?
_in_main_tree() {
	local here="$1/$3" there="$2/$3"
	[[ -n $2 && ${2:A} != "${1:A}" ]] || return 1
	if [[ -L $here ]]; then
		[[ ${here:A} == "${there:A}" ]] && return 0
		[[ -L $there && $(readlink "$here") == "$(readlink "$there")" ]]
		return
	fi
	# Not a link that leads back into the worktree. Only files are read: cmp on a
	# pipe would wait for a writer.
	[[ -f $here && -f $there && ${there:A} != "${1:A}"/* ]] && cmp -s -- "$here" "$there"
}

# _reap_hidden <worktree> <main tree> — tracked files whose changes `git status`
# does not show, marked skip-worktree or assume-unchanged, and found nowhere
# else. Sets _hidden_held; returns 1 if git cannot say. A marked file that is not
# there, as in a sparse checkout, has nothing to lose.
_reap_hidden() {
	local wt="$1" main="$2" out line mode sha file now
	typeset -ga _hidden_held=()
	out=$(git --no-optional-locks -C "$wt" ls-files -v -s -z 2>/dev/null) || return 1
	# "<tag> <mode> <object> <stage>\t<path>": S is skip-worktree, and a small
	# letter is assume-unchanged.
	local -a marked=("${(@M)${(0)out}:#[a-zS] *}") files=() shas=() hashes=()
	for line in "${(@)marked}"; do
		[[ -n $line ]] || continue
		file=${line#*$'\t'}
		mode=${line[3,8]}
		sha=${${line[10,-1]}%% *}
		[[ -e $wt/$file || -L $wt/$file ]] || continue
		if [[ $mode == 120000 && -L $wt/$file ]]; then
			now=$(print -rn -- "$(readlink "$wt/$file")" | git -C "$wt" hash-object --stdin 2>/dev/null) || return 1
		elif [[ $mode == 160000 ]]; then
			# A submodule: git removes no worktree that has one checked out.
			continue
		elif [[ -f $wt/$file && ! -L $wt/$file && $file != *$'\n'* && $file != \"* ]]; then
			# All at once below.
			files+=("$file") shas+=("$sha")
			continue
		elif [[ -f $wt/$file && ! -L $wt/$file ]]; then
			now=$(git -C "$wt" hash-object -- "$file" 2>/dev/null) || return 1
		else
			now=""
		fi
		[[ $now == "$sha" ]] || _in_main_tree "$wt" "$main" "$file" || _hidden_held+=("$file")
	done
	(( ${#files} )) || return 0
	# Through the filters of each path, as `git add` would.
	out=$(print -rl -- "${files[@]}" | git -C "$wt" hash-object --stdin-paths 2>/dev/null) || return 1
	hashes=(${(f)out})
	(( ${#hashes} == ${#files} )) || return 1
	local -i i
	for (( i = 1; i <= ${#files}; i++ )); do
		[[ $hashes[i] == "$shas[i]" ]] || _in_main_tree "$wt" "$main" "$files[i]" \
			|| _hidden_held+=("$files[i]")
	done
	return 0
}

# _names_directory <ignore rule> — is its last part more than wildcards? A
# bracket is one, except around the two cases of a letter, as in "[Bb]in".
_names_directory() {
	local part=${1%/} MATCH MBEGIN MEND
	local -a match mbegin mend
	# An escaped character is one of the name's.
	part=${part//\\?/x}
	while [[ $part =~ '\[[!^]?\]?(\[:[a-z]+:\]|[^]])*\]' ]]; do
		if (( ${#MATCH} == 4 )) && [[ $MATCH[2] == [a-zA-Z] && ${(L)MATCH[2]} == "${(L)MATCH[3]}" ]]; then
			part="${part[1,MBEGIN-1]}x${part[MEND+1,-1]}"
		else
			part="${part[1,MBEGIN-1]}${part[MEND+1,-1]}"
		fi
	done
	# Only now: a bracket can have a slash in it.
	part=${part##*/}
	[[ -n ${part//[*?.]} ]]
}

# _reap_ignored <worktree> — what removing it would take that `git status` does
# not show. Sets:
#   _ignored_held   ignored files found nowhere else: these hold the member
#   _ignored_gone   ignored directories and what a tool writes again: only named
#   _ignored_dirty  1 if anything is modified or untracked
#   _hidden_held    changed files git is told not to look at: these hold it too
#   _unread         directories that cannot be read: so do these
# Returns 1 if git cannot say. Goes by names: no content is printed.
_reap_ignored() {
	local wt="$1" main out entry file dir errors
	# What a tool writes again by itself, and nothing else: it is deleted without
	# asking. With a "/" it is the end of a path, a directory if it ends in one;
	# without, the name of a file.
	local -a regenerated=('.coverage' '.coverage.*' '*.tsbuildinfo' 'next-env.d.ts'
		'.eslintcache' '.DS_Store' '*.pyc' 'coverage.xml' '.pnp.cjs' '.pnp.loader.mjs'
		'.yarn/install-state.gz' '.yarn/cache/' '.yarn/unplugged/')
	local -A itself=()
	local found
	local -a dirs=() hits=()
	local -i i
	typeset -ga _ignored_held=() _ignored_gone=() _hidden_held=() _unread=()
	typeset -g _ignored_dirty=0
	# `matching` keeps a directory that a rule names as one entry. The default
	# also collapses one that only happens to hold nothing but ignored files.
	# -uall, whatever status.showUntrackedFiles says.
	# A directory it cannot open is only a warning to it, and one that can be
	# translated.
	errors=$(mktemp "${TMPDIR:-/tmp}/reap.XXXXXX") || return 1
	out=$(LC_ALL=C git --no-optional-locks -C "$wt" status --porcelain -z --ignored=matching \
		--untracked-files=all 2>"$errors") || { command rm -f "${errors:?}"; return 1 }
	for entry in ${(f)"$(<$errors)"}; do
		[[ $entry != 'warning: could not open directory '* ]] \
			|| _unread+=("${${entry#*\'}%\':*}")
	done
	command rm -f "${errors:?}"
	main=$(delta_main_worktree "$wt") || return 1
	_reap_hidden "$wt" "$main" || return 1
	for entry in ${(0)out}; do
		if [[ $entry != '!! '* ]]; then
			_ignored_dirty=1
			continue
		fi
		file=${entry#'!! '}
		# In a directory that ignores itself, and that no rule names?
		found="" dir=""
		# A directory can be the one that does.
		local within=${file%/}
		[[ $file == */ ]] || within=${file:h}
		for part in ${(s:/:)within}; do
			[[ $part != . ]] || continue
			dir+=${dir:+/}$part
			if [[ -z ${itself[$dir]:-} ]]; then
				if _dir_ignores_itself "$wt" "$dir"; then itself[$dir]=yes; else itself[$dir]=no; fi
			fi
			[[ $itself[$dir] != yes ]] || { found="$dir/"; break }
		done
		if [[ -n $found ]]; then
			(( ${_ignored_gone[(Ie)$found]} )) || _ignored_gone+=("$found")
		elif [[ $file == */ ]]; then
			dirs+=("$file")
		elif ! _in_main_tree "$wt" "$main" "$file"; then
			if [[ -f $wt/$file ]] && _is_regenerated "$file" $regenerated; then
				_ignored_gone+=("$file")
			else
				_ignored_held+=("$file")
			fi
		fi
	done
	# `matching` also keeps as one entry a directory that only a wildcard matches,
	# as `dir/*` does for those in it. Only a rule that names it lets it go.
	(( ${#dirs} )) || return 0
	out=$(print -rN -- "${dirs[@]}" | git -C "$wt" check-ignore -v -z --stdin 2>/dev/null) || return 1
	# Source, line, rule and path for each, and the end of the last.
	hits=("${(@0)out}")
	(( ${#hits} == 4 * ${#dirs} + 1 )) || return 1
	for (( i = 1; i <= ${#dirs}; i++ )); do
		file=$dirs[i]
		[[ $hits[4*i] == "$file" ]] || return 1
		if _names_directory "$hits[4*i-1]" || _is_regenerated "$file" $regenerated; then
			_ignored_gone+=("$file")
		else
			_ignored_held+=("$file")
		fi
	done
	return 0
}

# _is_regenerated <path> <pattern> ... — is it on the list in _reap_ignored?
_is_regenerated() {
	local file=$1 pattern
	shift
	for pattern in "$@"; do
		if [[ $pattern == */* ]]; then
			[[ /$file != */${~pattern} ]] || return 0
		elif [[ $file != */ ]]; then
			[[ ${file:t} != ${~pattern} ]] || return 0
		fi
	done
	return 1
}

# _reap_say_lost <worktree> — name what goes with it that `git status` does not
# show.
_reap_say_lost() {
	[[ -d $1 ]] && _reap_ignored "$1" || return 0
	_reap_print_lost "$1"
}

# _reap_print_lost <worktree> — the same, from the last look at it.
_reap_print_lost() {
	(( ! ${#_hidden_held} )) \
		|| print -r -- "  Removing $1 also deletes changes that git status hides: $(_reap_names 10 "${_hidden_held[@]}")."
	local -a lost=("${_ignored_held[@]}" "${_ignored_gone[@]}")
	(( ! ${#lost} )) \
		|| print -r -- "  Removing $1 also deletes, ignored by git: $(_reap_names 10 "${lost[@]}")."
}

# _reap_names <most> <name> ... — "a, b and 3 more", fit to print.
_reap_names() {
	local -i most=$1
	shift
	local -a shown=("${(@V)@[1,most]}")
	local out=${(j:, :)shown}
	(( $# <= most )) || out+=" and $(( $# - most )) more"
	print -r -- "$out"
}

# _reap_risk <facts> — one line saying why reaping this member unattended would
# destroy work, or nothing if it is safe to take.
#
# `reap` removes the worktree and deletes the branch (gwtrm, with
# TMUX_DELTA_ASSUME_YES=1 suppressing the picker's own confirmation), so
# anything not pushed is gone for good — and `recover` cannot help afterwards
# because it skips members whose worktree is missing. That was survivable while
# a recycled pane id made some dead members read as alive; now that liveness is
# session-scoped, a server crash marks every member dead and one `reap --yes`
# takes the whole team's uncommitted work at once.
_reap_risk() {
	local facts="$1" wt dirty pr_state pr_number
	wt=$(printf '%s' "$facts" | jq -r '.worktree')
	dirty=$(printf '%s' "$facts" | jq -r '.dirty')
	pr_state=$(printf '%s' "$facts" | jq -r '.pr_state // "" | ascii_upcase')
	pr_number=$(printf '%s' "$facts" | jq -r '.pr_number // ""')
	# No worktree left means there is nothing to lose — that is `reap`'s job.
	[[ -z $wt || ! -d $wt ]] && return 0

	local -a why=()
	[[ $dirty == true ]] && why+=("uncommitted changes")

	# Deliberately not .commits_ahead: that is @{upstream}-relative, and a
	# branch that was never pushed has no upstream, so rev-list fails. That
	# failure now reports as null rather than 0 (issue #57), which is honest but
	# still not an answer — and this path needs an answer, because the member
	# whose count is unknowable is precisely the one whose work reap destroys.
	#
	# `HEAD --not --remotes` was the replacement, and it asks a question one
	# step removed from the one that matters: it consults *local
	# remote-tracking refs*, not the remote. Where remote.origin.fetch is
	# narrowed to a single branch — as it is in the repo this was found in — no
	# origin/<worker-branch> ref is ever created, so every commit on every
	# worker branch counts as unpushed forever, including after its PR merged.
	# A guard that HOLDs unconditionally is not a guard; it is noise that
	# trains you to pass --force (issue #31).
	#
	# So ask the remote. `reap` is explicitly invoked, destructive, and
	# irreversible, which is exactly the budget one ls-remote is worth. When it
	# cannot answer — offline, no such branch — fall back to the local view,
	# which errs toward holding.
	#
	# Every git call below is guarded. This function is also eval'd into the
	# test suite's shell, which runs under `err_return`, where an unguarded
	# failing command substitution returns from the function *before it can
	# report anything* — a guard that silently answers "safe to reap" on the
	# exact input it exists to refuse. Found that way, not reasoned about.
	local unpushed="" branch="" remote_sha=""
	local -a pushed=()
	branch=$(git -C "$wt" symbolic-ref -q HEAD 2>/dev/null) || branch=""
	branch=${branch#refs/heads/}
	if [[ -n $branch ]]; then
		# GIT_TERMINAL_PROMPT=0 for the same reason `_commits_ahead` sets it,
		# and more urgently: a remote that wants credentials would otherwise
		# block on a prompt nobody can see, and this is the destructive path —
		# a hang here means the HOLD decision never gets made at all.
		remote_sha=$(GIT_TERMINAL_PROMPT=0 git -C "$wt" ls-remote origin "refs/heads/${branch}" 2>/dev/null | cut -f1) || remote_sha=""
	fi
	if [[ -n $remote_sha ]] && git -C "$wt" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
		pushed=("$remote_sha")
	else
		pushed=(--remotes)
	fi
	unpushed=$(git -C "$wt" rev-list --count HEAD --not $pushed 2>/dev/null) || unpushed=""

	# A squash merge rewrites the commits, so after one the branch's own commits
	# are unreachable from any remote ref by construction. What was merged is
	# the PR's head, so once the PR is merged, commits up to it are safe whatever
	# has landed on the base since (issue #127), and any after it are not.
	local pr_head="" head_unread=""
	if [[ -n $unpushed ]] && (( unpushed > 0 )) && [[ $pr_state == MERGED && -n $pr_number ]]; then
		# Read with the state by _reap_live_pr_state, where that could.
		pr_head=$(printf '%s' "$facts" | jq -r '.pr_head // ""') || pr_head=""
		[[ -n $pr_head ]] || pr_head=$(cd "$wt" && gh pr view "$pr_number" --json state,headRefOid \
			-q 'select(.state == "MERGED") | .headRefOid' 2>/dev/null) || pr_head=""
		[[ $pr_head =~ '^[0-9a-f]{40,64}$' ]] || pr_head=""
		# Commits added to the PR from elsewhere are not here yet.
		if [[ -n $pr_head ]] && ! git -C "$wt" cat-file -e "${pr_head}^{commit}" 2>/dev/null; then
			GIT_TERMINAL_PROMPT=0 git -C "$wt" fetch -q origin "$pr_head" 2>/dev/null || true
			git -C "$wt" cat-file -e "${pr_head}^{commit}" 2>/dev/null || pr_head=""
		fi
		[[ -n $pr_head ]] || head_unread=1
	fi

	# Without the head, content is all that survives the rewrite, so compare
	# that instead — but only once the PR is actually merged. Tree-equals-base on
	# an *open* PR means the worker has not started, which is not the same as its
	# work being safe, and a stale origin/main or a base that has moved on leaves
	# the diff non-empty and holds. All fail closed.
	#
	# Which base, though, is not a guess where the PR number is known: the PR
	# says what it targets. The old fallback chain assumed origin/HEAD ->
	# origin/main -> origin/master, which is the right *shape* for a fallback
	# but the wrong answer for any PR that does not target the default branch
	# (release branches, maintenance branches, stacked PRs). Comparing against
	# the wrong base costs work in one direction — a false clear — so ask
	# `gh pr view` for baseRefName first and keep the chain strictly for when
	# there is no PR to ask, or gh cannot answer (issue #40).
	if [[ -n $pr_head ]]; then
		unpushed=$(git -C "$wt" rev-list --count HEAD --not "$pr_head" $pushed 2>/dev/null) || unpushed=""
	elif [[ -n $unpushed ]] && (( unpushed > 0 )) && [[ $pr_state == MERGED ]]; then
		local base="" b base_ref=""
		local -a bases=()
		if [[ -n $pr_number ]]; then
			base_ref=$(cd "$wt" && gh pr view "$pr_number" --json baseRefName -q .baseRefName 2>/dev/null) || base_ref=""
			[[ $base_ref == null ]] && base_ref=""
		fi
		if [[ -n $base_ref ]]; then
			# Knowing the base by name is not the same as having a ref for
			# it. Under the narrow remote.origin.fetch of issue #31 the only
			# remote-tracking ref that exists is origin/main, so asking the
			# PR and then rev-parsing origin/<base> falls straight through
			# to the fallback chain and lands on origin/main — the wrong
			# base this function was just fixed to stop using. Fetch the ref
			# by name so the answer exists to be read.
			#
			# The explicit refspec, not a bare `git fetch origin <base>`:
			# that one only populates FETCH_HEAD, which is per-repository
			# and therefore shared by every worker's worktree — two members
			# reaped at once would race over it.
			#
			# `|| true`, like every other git call here: this function is
			# eval'd into the test suite's shell under `err_return`, where a
			# bare failing command returns from the function before it can
			# print anything — and an empty return is what _cmd_reap reads
			# as "safe to reap". 2>/dev/null hides the message, not the exit
			# status.
			git -C "$wt" fetch -q origin \
				"+refs/heads/${base_ref}:refs/remotes/origin/${base_ref}" 2>/dev/null || true
			# And nothing else. The chain is what you consult when you have
			# no answer; once the PR has given one, substituting a different
			# base is not a fallback, it is a wrong answer with a fallback's
			# manners. A fetch that fails — offline, expired auth, deleted
			# base branch — used to fall through to origin/main here, which
			# is the pre-fix bug reached by a narrower door. Leaving `base`
			# empty instead skips the tree comparison, keeps `unpushed`
			# non-zero, and holds the member: unknown is not fine, which is
			# the same rule this change put in criterion 3.
			bases=("refs/remotes/origin/${base_ref}")
		else
			bases=(refs/remotes/origin/HEAD refs/remotes/origin/main refs/remotes/origin/master)
		fi
		for b in "${bases[@]}"; do
			base=$(git -C "$wt" rev-parse --verify --quiet "$b" 2>/dev/null) || base=""
			[[ -n $base ]] && break
		done
		if [[ -n $base ]] && git -C "$wt" diff --quiet "$base" HEAD 2>/dev/null; then
			unpushed=0
		fi
	fi

	if [[ -z $unpushed ]]; then
		why+=("could not read git state")
	elif (( unpushed > 0 )) && [[ -n $head_unread ]]; then
		why+=("could not read the head of PR #$pr_number, so $unpushed commit(s) may or may not be merged")
	elif (( unpushed > 0 )); then
		why+=("$unpushed unpushed commit(s)")
	fi

	# Last, after the calls to the remote: this is what can change meanwhile.
	if _reap_ignored "$wt"; then
		(( ! _ignored_dirty || ${why[(Ie)uncommitted changes]} )) || why=("uncommitted changes" $why)
		(( ! ${#_ignored_held} )) \
			|| why+=("ignored file(s) not in the main tree: $(_reap_names 5 "${_ignored_held[@]}")")
		(( ! ${#_hidden_held} )) \
			|| why+=("changed file(s) that git status hides: $(_reap_names 5 "${_hidden_held[@]}")")
		(( ! ${#_unread} )) \
			|| why+=("directories that cannot be read: $(_reap_names 5 "${_unread[@]}")")
	elif (( ! ${why[(Ie)could not read git state]} )); then
		why+=("could not read git state")
	fi

	(( ${#why} )) && print -r -- "${(j:, :)why}"
	return 0
}

# _reap_live_pr_state <facts> — re-reads $facts with pr_state replaced by a
# live `gh pr view`, or with .pr_state_unknown:true if that call fails.
#
# `_member_facts` reads pr_state from the on-disk PR cache, which nothing
# invalidates when a PR merges (issue #50): the same reap run that should be
# catching a just-merged PR sees whatever state was cached before the merge,
# and reports "Nothing to reap" for the member whose job this run exists to
# do. `reap` already pays for a `ls-remote` and a `gh pr view` per candidate
# in `_reap_risk`, so one more `gh pr view` for a member with a known PR
# number is the same budget, not a new one — reap is explicit,
# low-frequency, and destructive.
#
# A failed call must not fall back to the stale cached state: that state is
# exactly what caused the bug, so silently trusting it again would just move
# the failure mode from "network hiccup" to "network hiccup, indefinitely".
# Marking it unknown lets the caller hold the member and say so, rather than
# quietly treating a member that might already be mergeable as not-yet-ready.
#
# With no PR number cached — the entry is usually written before the PR exists —
# the PR is looked up by branch (issue #107). `pr list` rather than `pr view`,
# so that "no PR" (`[]`) and a failed call stay distinct. A finished PR found
# that way counts only if its head is this worktree's HEAD.
#
# On both paths, a PR that closed before the member was spawned belongs to an
# earlier use of the branch name, and taking it would reap a live worker: a
# reused branch starts at that PR's head, and `gh pr view` returns it until the
# new PR is opened. If either time cannot be read, the state is unknown.
_reap_live_pr_state() {
	local facts="$1" wt pr_number spawned live branch head verdict
	# "open", "mine", "old" or "unknown" for one PR object.
	local defs='def verdict:
		if .state == "OPEN" then "open"
		elif ($spawned | test("^[0-9]+$") | not) then "unknown"
		else try (if (.closedAt | fromdateiso8601) < ($spawned | tonumber)
		          then "old" else "mine" end) catch "unknown"
		end;'
	wt=$(printf '%s' "$facts" | jq -r '.worktree')
	pr_number=$(printf '%s' "$facts" | jq -r '.pr_number // ""')
	spawned=$(printf '%s' "$facts" | jq -r '.spawned_at // ""')

	if [[ -n $pr_number ]]; then
		live=""
		if [[ -n $wt && -d $wt ]]; then
			live=$(cd "$wt" && gh pr view "$pr_number" --json state,closedAt,headRefOid 2>/dev/null) || live=""
		fi
		verdict=$(printf '%s' "$live" | jq -r --arg spawned "$spawned" "$defs verdict" 2>/dev/null) || verdict=""
		case "$verdict" in
			open|mine)
				printf '%s' "$facts" | jq --argjson pr "$live" '.pr_state = $pr.state | .pr_head = ($pr.headRefOid // "")'
				return 0 ;;
			# Not this member's PR: forget it, and look for one that is.
			old)     facts=$(printf '%s' "$facts" | jq -c '.pr_number = "" | .pr_state = ""') ;;
			unknown) printf '%s' "$facts" | jq '.pr_state = "" | .pr_state_unknown = true'
			         return 0 ;;
			*)       printf '%s' "$facts" | jq '.pr_state_unknown = true'
			         return 0 ;;
		esac
	fi

	branch=$(printf '%s' "$facts" | jq -r '.branch // ""')
	if [[ -z $wt || ! -d $wt || -z $branch ]]; then
		print -r -- "$facts"
		return 0
	fi
	head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || head=""
	live=$(cd "$wt" && gh pr list --head "$branch" --state all --json number,state,headRefOid,closedAt 2>/dev/null) || live=""
	live=$(printf '%s' "$live" | jq -c --arg head "$head" --arg spawned "$spawned" \
		"$defs"'(map(select(.state == "OPEN"))
		 + map(select(.headRefOid == $head and verdict != "old")))
		| first // {} | if .number then .verdict = verdict else . end' 2>/dev/null) || live=""
	if [[ -n $live ]]; then
		printf '%s' "$facts" | jq --argjson pr "$live" \
			'if $pr.number == null then .
			 elif $pr.verdict == "unknown" then .pr_state_unknown = true
			 else .pr_number = ($pr.number | tostring) | .pr_state = $pr.state | .pr_head = $pr.headRefOid
			 end'
	else
		printf '%s' "$facts" | jq '.pr_state_unknown = true'
	fi
}

# _worktree_sessions <worktree> — the ids of the sessions made for or in it: by
# tmux-delta's mark, and by the path tmux keeps, whatever they are called now.
# Both can be symlinks to it.
_worktree_sessions() {
	local l id dir mark
	[[ -n $1 ]] || return 0
	for l in ${(f)"$(tmux list-sessions -F '#{session_id}:#{session_path}' 2>/dev/null)"}; do
		id=${l%%:*} dir=${l#*:}
		mark=$(tmux show-option -t "$id" -qv @delta_session_dir 2>/dev/null)
		[[ $mark != "${1:A}" && ( -z $dir || ${dir:A} != "${1:A}" ) ]] || print -r -- "$id"
	done
}

# _session_made_for <session id> <worktree> <tasks> — did tmux-delta make it for
# that worktree? The mark says so. A session from before the mark has one only
# where a spawn made it: the apex manager and the task it put in the session's
# environment, which has to be one of <tasks> ("issue:1 pr:7").
_session_made_for() {
	local id=$1 wt=${2:A} tasks=" $3 " mark dir v
	mark=$(tmux show-option -t "$id" -qv @delta_session_dir 2>/dev/null)
	if [[ -n $mark ]]; then
		[[ $mark == "$wt" ]]
		return
	fi
	dir=$(tmux display-message -p -t "$id" '#{session_path}' 2>/dev/null)
	[[ -n $dir && ${dir:A} == "$wt" ]] || return 1
	v=$(tmux show-environment -t "$id" CODING_AGENT_APEX_SESSION 2>/dev/null)
	[[ $v == CODING_AGENT_APEX_SESSION=?* ]] || return 1
	v=$(tmux show-environment -t "$id" CODING_AGENT_ISSUE 2>/dev/null)
	[[ $v != CODING_AGENT_ISSUE=?* || $tasks != *" issue:${v#*=} "* ]] || return 0
	v=$(tmux show-environment -t "$id" CODING_AGENT_PR 2>/dev/null)
	[[ $v == CODING_AGENT_PR=?* && $tasks == *" pr:${v#*=} "* ]]
}

# _pane_busy <pane> — what runs in it that closing it would end, or nothing for a
# shell at its prompt and for the editor tmux-delta started. A pane is idle only
# if everything needed to say so was read and agrees.
_pane_busy() {
	local info dead pane_pid tty cmd shell
	info=$(tmux display-message -p -t "$1" \
		'#{pane_dead}:#{pane_pid}:#{pane_tty}:#{pane_current_command}' 2>/dev/null) || info=""
	IFS=: read -r dead pane_pid tty cmd <<< "$info"
	[[ $dead != 1 ]] || return 0

	# What is on its terminal. Not cut to $COLUMNS: the editor is known by the end
	# of a line.
	local pid ppid pgid tpgid stat args own_pgid="" own_tpgid="" own_args=""
	local -i stopped=0 editor=0
	local -A parent=() layout=()
	if [[ $dead == 0 && $pane_pid == <-> && $tty == /dev/* && -n $cmd ]]; then
		ps -ww -o pid=,ppid=,pgid=,tpgid=,stat=,args= -t "${tty#/dev/}" 2>/dev/null \
			| while read -r pid ppid pgid tpgid stat args; do
				[[ $pid != "$pane_pid" ]] || own_pgid=$pgid own_tpgid=$tpgid own_args=$args
				[[ $stat != [Tt]* ]] || stopped=1
				parent[$pid]=$ppid
				[[ $args != (|*/)zsh\ (|*/)tmux-dev-layout.sh ]] || layout[$pid]=1
			done
	fi
	# The script tmux-dev-layout.sh waits for its editor. So the editor is what
	# runs when the script has the terminal, or started what has it: Emacs takes it
	# for a process group of its own. A program started beside a suspended editor
	# is the shell's.
	pid=$own_tpgid
	while [[ $pid == <2-> ]]; do
		[[ -z ${layout[$pid]:-} ]] || { editor=1; break }
		pid=${parent[$pid]:-}
	done
	if [[ $own_pgid != <1-> || $own_tpgid != <1-> || -z $own_args ]]; then
		print -r -- "could not be checked for what runs in it"
		return
	fi
	shell=$(tmux show-option -gqv default-shell 2>/dev/null)
	local -i at_shell=0
	(( ! ${_APEX_SHELLS[(Ie)$cmd]} )) && [[ $cmd != "${shell:t}" ]] || at_shell=1
	# Of whatever name, as for _pane_agent_exited.
	if (( stopped )); then
		local front=""
		(( at_shell )) || front=", and runs $cmd"
		print -r -- "has a suspended program$front"
		return
	fi
	(( ! editor )) || return 0

	if (( ! at_shell )); then
		print -r -- "runs $cmd"
		return
	fi
	# A script goes by the name of its shell. Started at a prompt, it has the
	# terminal, which a shell at its prompt keeps to itself. As the pane's own
	# command it is told by its arguments: a shell at a prompt has only options.
	local -a words=(${=own_args})
	shift words
	local word
	local -i own_command=0
	for word in $words; do
		# Not an option, or a group of short ones with -c in it.
		[[ $word == [-+]* && ( $word == --* || $word != *c* ) ]] || own_command=1
	done
	if [[ $own_tpgid != "$own_pgid" ]] || (( own_command )); then
		print -r -- "runs something in $cmd"
	fi
}

# _session_stays <session id> <worktree> <tasks> [pane ...] — why reap must not
# close the session that goes with <worktree>, or nothing if it may. The panes
# given are those of the members being reaped.
#
# When in doubt it stays: closing only a member's own pane loses nothing, and
# what a closed session held is gone.
_session_stays() {
	local id=$1 wt=$2 tasks=$3 pane busy role
	shift 3
	if ! role=$(tmux show-option -t "$id" -qv @apex_role 2>/dev/null); then
		print -r -- "its role could not be read"
		return
	fi
	if [[ $role == manager ]]; then
		print -r -- "it is the manager's"
		return
	fi
	if ! _session_made_for "$id" "$wt" "$tasks"; then
		print -r -- "nothing says tmux-delta made it for this worktree"
		return
	fi
	local -a why=() panes=(${(f)"$(tmux list-panes -s -t "$id" -F '#{pane_id}' 2>/dev/null)"})
	(( ${#panes} )) || why=("its panes could not be read")
	for pane in $panes; do
		(( ! ${@[(Ie)$pane]} )) || continue
		if [[ -n $(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null) ]]; then
			why+=("pane $pane is a member's")
		else
			busy=$(_pane_busy "$pane")
			[[ -z $busy ]] || why+=("pane $pane $busy")
		fi
	done
	(( ! ${#why} )) || print -r -- "${(j:, :)why}"
}

# _member_task <manager> <member> — "issue:N pr:M", whichever its record has.
_member_task() {
	local v
	v=$(apex_member_get "$1" "$2" issue);     [[ -z $v ]] || print -rn -- "issue:$v "
	v=$(apex_member_get "$1" "$2" review_pr); [[ -z $v ]] || print -rn -- "pr:$v "
}

# _reap_own_pane <manager> <member> — its pane, if that is still its own: after a
# tmux restart another member, or anyone, can have a dead one's pane id.
_reap_own_pane() {
	[[ $(_apex_pane_member "$1" "$(_member_pane "$2")") != "$(apex_member_key "$1" "$2")" ]] \
		|| _member_pane "$2"
}

# _manager_in <manager> <worktree> — is the manager in that directory, or below
# it: where `reap` runs, or a pane of its session that is not a member's?
# Removing it would leave the manager with no repository to work from.
_manager_in() {
	[[ -n $2 && -d $2 ]] || return 1
	local wt=${2:A} dir p
	local -a dirs=("$PWD")
	for p in ${(f)"$(_session_panes "$1")"}; do
		[[ -n $(tmux show-option -p -t "$p" -qv @apex_role 2>/dev/null) ]] \
			|| dirs+=("$(tmux display-message -p -t "$p" '#{pane_current_path}' 2>/dev/null)")
	done
	for dir in $dirs; do
		[[ -z $dir || ( ${dir:A} != "$wt" && ${dir:A} != "$wt"/* ) ]] || return 0
	done
	return 1
}

# _reap_cleanup <worktree> — tear down a reaped member's worktree. Its sessions are
# left to _cmd_reap. Prints why and returns non-zero if the worktree is still
# there afterwards, so the caller can keep the member record rather than orphan it.
#
# The exit status of the cleanup itself is not the thing to trust: `gwtrm -f`
# used to prompt a second time for a dirty worktree, and with no tty that read
# failed into an "Aborted." path that returned 0 for a worktree it had not
# touched. Both halves of that are fixed now (gwt.zsh honours -f, the picker
# propagates a surviving worktree), but the only fact that actually settles the
# question is whether the directory is gone — so check that, and keep the
# output instead of discarding it to /dev/null.
_reap_cleanup() {
	local wt="$1" force="$2" head="$3" out keep="" line nl=$'\n'
	[[ -n $wt && -d $wt ]] || return 0
	$force || keep=1
	out=$(TMUX_DELTA_ASSUME_YES=1 TMUX_DELTA_KEEP_SESSION=1 TMUX_DELTA_KEEP_CHANGES=$keep TMUX_DELTA_BRANCH_AT=$head "${SCRIPTS}/tmux-picker.sh" --delete-wt "wt:${wt}" 2>&1)
	if [[ -d $wt ]]; then
		print -r -- "  worktree survived cleanup: $wt"
		[[ -n $out ]] && print -r -- "  ${out//$nl/$nl  }"
		return 1
	fi
	for line in ${(f)out}; do
		[[ $line != 'Branch kept: '* ]] || print -r -- "  $line"
	done
	return 0
}

# _pane_procs <pane> — the processes that closing it is to end: those on its
# terminal, its own, and all that are below that one.
_pane_procs() {
	local info own tty pid ppid
	info=$(tmux display-message -p -t "$1" '#{pane_pid} #{pane_tty}' 2>/dev/null) || return 0
	own=${info%% *} tty=${info#* }
	[[ $own == <2-> ]] || return 0
	local -aU pids=($own)
	[[ $tty != /dev/* ]] || pids+=(${=$(ps -o pid= -t "${tty#/dev/}" 2>/dev/null)})
	local -A below=()
	ps -A -o pid= -o ppid= 2>/dev/null | while read -r pid ppid; do below[$ppid]+=" $pid"; done
	local -i i
	for (( i = 1; i <= ${#pids}; i++ )); do
		pids+=(${=below[$pids[i]]:-})
	done
	print -rl -- $pids
}

# _wait_gone <pid> ... — give them 5 seconds between them to end. Prints those
# that still run, and returns 1 if any does or if that cannot be told.
_wait_gone() {
	local out pid stat
	local -a left=()
	zmodload zsh/datetime
	local -F end=$(( EPOCHREALTIME + 5 ))
	while true; do
		out=$(ps -A -o pid= -o stat= 2>/dev/null) || { print -r -- "$*"; return 1 }
		left=()
		print -r -- "$out" | while read -r pid stat; do
			# A zombie writes nothing.
			[[ $stat == Z* ]] || (( ! ${@[(Ie)$pid]} )) || left+=($pid)
		done
		(( ${#left} )) || return 0
		(( EPOCHREALTIME < end )) || break
		sleep 0.1
	done
	print -r -- "$left"
	return 1
}

# _reap_late <worktree> <HEAD when last judged> — why the worktree must stay
# after all, now that the member's pane is closed: sets _late_why, empty if
# nothing says so. git refuses modified and untracked files itself, but not the
# rest of this. Not in a subshell: _reap_print_lost names what this look found.
_reap_late() {
	local wt="$1" head
	local -a why=()
	typeset -g _late_why=""
	[[ -n $wt && -d $wt ]] || return 0
	head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || head=""
	[[ $head == "$2" ]] || why+=("its HEAD moved")
	if ! _reap_ignored "$wt"; then
		why+=("could not read git state")
	else
		(( ! _ignored_dirty )) || why+=("uncommitted changes")
		(( ! ${#_ignored_held} )) \
			|| why+=("ignored file(s) not in the main tree: $(_reap_names 5 "${_ignored_held[@]}")")
		(( ! ${#_hidden_held} )) \
			|| why+=("changed file(s) that git status hides: $(_reap_names 5 "${_hidden_held[@]}")")
		(( ! ${#_unread} )) \
			|| why+=("directories that cannot be read: $(_reap_names 5 "${_unread[@]}")")
	fi
	_late_why=${(j:, :)why}
}

# _reap_judge <manager> <member> <force> — what reap does with the member as it
# is now. Sets reply=(verdict line): "reap", "held", "kept" (the manager is
# there), "unknown" (PR state), "unclear", or empty for one that is not finished.
# Both passes of reap go by this.
_reap_judge() {
	local manager="$1" s="$2" force="$3" facts alive pr_state pr_unknown risk unclear tree pane
	reply=("" "")
	if unclear=$(_member_unclear "$manager" "$s"); then
		reply=(unclear "$unclear")
		return 0
	fi
	# Its pane is not the one in its key (_apex_pane_member), so nothing would end
	# the agent there before the worktree goes. Not with --force either.
	pane=$(_member_agent_pane "$manager" "$s")
	if [[ -n $pane && $pane != "$(_member_pane "$s")" ]]; then
		if _member_agent_exited "$manager" "$s" "$pane"; then
			reply=(unclear "WAITING: its record could not be moved to its pane $pane, and the agent there has exited. Close the pane and run reap again, or bring the member back with recover.")
		else
			reply=(unclear "WAITING: its record could not be moved to its pane $pane yet. Run reap again after that agent's next turn, or close the pane.")
		fi
		return 0
	fi
	facts=$(_member_facts "$s")
	facts=$(printf '%s' "$facts" | jq -c --arg t "$(apex_member_get "$manager" "$s" spawned_at)" '.spawned_at = $t')
	facts=$(_reap_live_pr_state "$facts")
	alive=$(printf '%s' "$facts" | jq -r '.alive')
	pr_state=$(printf '%s' "$facts" | jq -r '.pr_state')
	pr_unknown=$(printf '%s' "$facts" | jq -r '.pr_state_unknown // false')
	# Unknown first: a cached MERGED that could not be confirmed must not
	# offer a live member.
	if [[ $alive == true && $pr_unknown == true ]]; then
		reply=(unknown "could not confirm its PR state")
	elif [[ $alive == false || $pr_state == MERGED || $pr_state == CLOSED ]]; then
		# Not even with --force, and the record stays, so that a later run can
		# finish it.
		tree=$(apex_member_get "$manager" "$s" worktree)
		if _manager_in "$manager" "$tree"; then
			reply=(kept "KEPT: the manager is in its worktree ($tree); run reap again once it is not.")
			return 0
		fi
		risk=$(_reap_risk "$facts")
		if [[ -n $risk ]] && ! $force; then
			reply=(held "HOLD: $risk — $(_facts_line "$facts")")
		else
			reply=(reap "$(_facts_line "$facts")")
		fi
	fi
	return 0
}

_cmd_reap() {
	local yes=false force=false a
	for a in "$@"; do
		case "$a" in
			--yes)   yes=true ;;
			--force) force=true ;;
		esac
	done

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"

	# By the keys they have now: cleaning up goes by the session in them.
	local -a done_members=() held=() unknown=()
	local -i in_use=0
	local s
	local -a reply=()
	for s in ${(f)"$(_apex_members_now "$manager")"}; do
		[[ -z $s ]] && continue
		_reap_judge "$manager" "$s" $force
		case $reply[1] in
			unknown) unknown+=("$s"); continue ;;
			kept)    (( ++in_use )) ;;
			held)    held+=("$s") ;;
			reap)    done_members+=("$s") ;;
			"")      continue ;;
		esac
		print -r -- "  $s  — $reply[2]"
	done

	if (( ${#held} )); then
		print "\n${#held} member(s) held back: reap removes the worktree and"
		print "deletes the branch, so unpushed work would be unrecoverable — and"
		print "\`recover\` cannot bring back a member whose worktree is gone."
		print "Push or commit that work first, or copy ignored files out (\`recover --yes\`"
		print "puts a crashed member back on its own conversation so it can), or"
		print "pass --force to reap them anyway."
	fi

	if (( ${#unknown} )); then
		print "\n${#unknown} member(s) skipped: could not reach \`gh\` to confirm PR"
		print "state for ${(j:, :)unknown} — not the same as confirmed still open,"
		print "so re-run reap once \`gh\` is reachable rather than trusting this pass."
		print "If it is reachable, the PR's close time or the member's spawn time"
		print "could not be read: check that member by hand."
	fi

	if (( ${#done_members} == 0 )); then
		if (( ${#held} || in_use )); then
			print "\nNothing reaped."
		elif (( ${#unknown} )); then
			print "\nCould not determine PR state for ${#unknown} member(s); nothing else to reap."
		else
			print "Nothing to reap."
		fi
		return
	fi

	local wt id why pane user name head left
	local -a procs=()
	if ! $yes; then
		local -a going=()
		local -A tasks=()
		for s in "${done_members[@]}"; do
			going+=($(_reap_own_pane "$manager" "$s"))
			wt=$(apex_member_get "$manager" "$s" worktree)
			[[ -z $wt ]] || tasks[$wt]+=$(_member_task "$manager" "$s")
		done
		for wt in ${(k)tasks}; do
			_reap_say_lost "$wt"
			for id in $(_worktree_sessions "$wt"); do
				why=$(_session_stays "$id" "$wt" "$tasks[$wt]" $going)
				[[ -z $why ]] \
					|| print -r -- "  Session $(tmux display-message -p -t "$id" '#S') would stay open: $why."
			done
		done
		print "\n${#done_members} member(s) finished. Re-run with --yes to remove their worktrees and sessions."
		[[ $(_apex_status_authority "$manager" auto_reap) == yes ]] \
			|| print "Auto-reap is not on for this repo: run --yes only when the user asks."
		return
	fi

	local -aU gone=()
	local -A tasks=() stays=()
	local -i shared
	for s in "${done_members[@]}"; do
		# Again, right before it goes: the list took time, and a member or the user
		# can have worked since.
		wt=$(apex_member_get "$manager" "$s" worktree)
		# One that was kept after its pane closed no longer counts as using its
		# worktree, and that has to stay for it all the same.
		if [[ -n $wt && -n ${stays[${wt:A}]:-} ]]; then
			print -r -- "  Kept $s — it has the same worktree as ${stays[${wt:A}]}, which was kept."
			continue
		fi
		head=""
		[[ -z $wt || ! -d $wt ]] || head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || head=""
		_reap_judge "$manager" "$s" $force
		if [[ $reply[1] != reap ]]; then
			print -r -- "  Kept $s — it changed after the list above: ${reply[2]:-it is not finished any more}"
			[[ -z $wt ]] || stays[${wt:A}]=$s
			continue
		fi
		[[ -z $wt ]] || tasks[$wt]+=$(_member_task "$manager" "$s")

		# Before the pane goes: from here until the record does, it is not a
		# death to report (issue #117).
		apex_member_merge_existing "$manager" "$s" "{\"reaping\":$(date +%s)}" || true
		pane=$(_reap_own_pane "$manager" "$s")
		procs=()
		if [[ -n $pane ]]; then
			$force || procs=(${(f)"$(_pane_procs "$pane")"})
			tmux kill-pane -t "$pane" 2>/dev/null
		fi

		# Worktree first, member record second. The record carries
		# agent_session_id, and that is the only thing `recover` can put a
		# member back from — so deleting it before a cleanup that is allowed to
		# fail makes every such failure unrecoverable by construction. The pane
		# is expendable either way: `recover` makes a new one.
		#
		# Only clean up the shared worktree once no other apex member (e.g. a
		# worker, if we just reaped a reviewer) is at work in it. Its record says
		# so, and not the name of the session, which may have been renamed since a
		# dead member's key was made. Nor while one is in a session of the
		# worktree.
		shared=0
		for id in $(_worktree_sessions "$wt"); do
			! _session_has_apex_member "$(tmux display-message -p -t "$id" '#S')" || shared=1
		done
		user=$(_worktree_user "$wt" "$s") || user=""

		# What was written while the pane closed. Also before the first of a pair
		# loses its record, which is what `recover` would bring it back from. Not
		# where a member that stays has the worktree: that one is at work in it.
		why=""
		if ! $force && { [[ -z $user ]] || (( ${done_members[(Ie)$user]} )) }; then
			# kill-pane does not wait for what ran in the pane to end.
			if (( ${#procs} )) && ! left=$(_wait_gone $procs); then
				why="a process from its pane still runs (pid $left). Its worktree, branch and record stay; run reap again once it has ended."
			else
				_reap_late "$wt" "$head"
				[[ -z $_late_why ]] \
					|| why="its worktree changed while its pane was closed: $_late_why. Its worktree, branch and record stay."
			fi
		fi

		if [[ -n $why ]]; then
			apex_member_merge_existing "$manager" "$s" '{"reaping":null}' || true
			print -r -- "  Kept $s — $why"
			[[ -z $wt ]] || stays[${wt:A}]=$s
			continue
		elif [[ -n $user ]]; then
			# One that is reaped next takes the worktree along.
			(( ${done_members[(Ie)$user]} )) || print -r -- "  Kept the worktree of $s: $user is using it."
		elif (( shared )); then
			print -r -- "  Kept the worktree of $s: another member is in the session that goes with it."
		elif
			# Without --force, named from the look that let it go.
			if $force; then _reap_say_lost "$wt"; elif [[ -d $wt ]]; then _reap_print_lost "$wt"; fi
			! _reap_cleanup "$wt" $force "$head"
		then
			apex_member_merge_existing "$manager" "$s" '{"reaping":null}' || true
			print -r -- "  Kept $s — its record is the only way \`recover\` can reach that work."
			[[ -z $wt ]] || stays[${wt:A}]=$s
			continue
		else
			gone+=("$wt")
		fi

		apex_member_remove "$manager" "$s"
		apex_event "$manager" "$(jq -nc --arg s "$s" '{event:"reap", session:$s}')"
		print -r -- "Reaped $s"
	done

	# Last, because the two halves of a pair can have a session each, and the
	# worktree only goes with the second. By id: another session can have taken
	# a name by now.
	for wt in $gone; do
		[[ -n $wt && ! -d $wt ]] || continue
		for id in $(_worktree_sessions "$wt"); do
			why=$(_session_stays "$id" "$wt" "$tasks[$wt]")
			if [[ -n $why ]]; then
				name=$(tmux display-message -p -t "$id" '#S')
				print -r -- "  Left session $name open: $why."
				[[ $why == "it is the manager's" ]] \
					|| print -r -- "  Once you are done with it: tmux kill-session -t ${(qq)$(delta_tmux_arg "=$name")}"
			else
				tmux kill-session -t "$id" 2>/dev/null || true
			fi
		done
	done
}

# ─── recover (tmux-server-crash recovery) ────────────────────────────

# _apex_session_label <session> <worktree> [pr] — the short pill label the picker
# would have given this session. A recovered session that keeps its full
# worktree-derived name reads as a different session to the human than the one
# that died, so this has to agree with the picker exactly — which is why the
# derivation now lives in lib/session-label.sh instead of being a second copy
# here. <pr> is passed through for the same reason: the picker prefixes a review
# session's label with its PR number, so dropping it here would bring a dead
# "43: fix-issue-42" back as "fix-issue-42".
_apex_session_label() {
	source "${SCRIPTS}/lib/session-label.sh"
	delta_session_label "$1" "$2" "${3:-}"
}

# How long `recover` waits, after a nudge is delivered, for the member to
# actually start a turn. Any turn moves it — `event set` fires on the first tool
# call and `event clear` on Stop, and both bump seq and write status — so this
# covers "the agent accepted the keystrokes", not the whole turn.
APEX_RECOVER_NUDGE_CONFIRM=${APEX_RECOVER_NUDGE_CONFIRM:-45}

# _apex_nudge_confirmed <manager> <member> <seconds> — did the member actually
# start a turn?
#
# `_pane_is_agent` is the strongest precondition available before typing, and it
# is not strong enough to justify the claim `recover` prints: it compares
# `#{pane_current_command}`, which proves the agent process execed, not that its
# TUI is accepting input. On the `--resume` path specifically that gap is wide —
# claude execs and then spends time restoring the conversation, and the longer
# the transcript the wider it gets, which is exactly the case `recover` exists
# for. Keystrokes typed into that window are dropped, and `_send_to_pane` cannot
# tell: an empty `_pane_input_line` reads the same whether the box is ready and
# empty or has not been drawn yet, and its post-send "our text is no longer
# pending" check is trivially satisfied by text that was never accepted.
#
# So do not infer the outcome from the delivery. Read the member's own state,
# which its hooks write and nothing here can fake, and report what it says.
# Costs a few file reads and the wait, and turns a confident wrong line into a
# hedged right one.
#
# With <codex pane>, 2 as soon as that shows a question that comes before codex
# runs anything (_pane_codex_startup): no turn starts until a person answers.
_apex_nudge_confirmed() {
	local manager="$1" member="$2" secs="$3" codex_pane="${4:-}"
	[[ $secs == <-> ]] || secs=45
	local -i i st_seq
	local st
	for (( i = 0; i <= secs; i++ )); do
		st=$(apex_member_get "$manager" "$member" status 2>/dev/null)
		st_seq=$(apex_member_get "$manager" "$member" seq 2>/dev/null) || st_seq=0
		# An unreadable record is not confirmation: an empty status must not
		# pass for "no longer starting". Fail towards the hedged line — the
		# stale-start report picks the member up either way.
		[[ ( -n $st && $st != starting ) || $st_seq -gt 0 ]] && return 0
		[[ -z $codex_pane ]] || ! _pane_codex_startup "$codex_pane" || return 2
		(( i < secs )) && sleep 1
	done
	return 1
}

# How long `recover` waits for a resumed agent's pane to actually be running an
# agent before it gives up on nudging it. A cold launch is seconds; this is the
# ceiling for "something went wrong", and it is what a `recover --yes` of a
# broken member costs in wall-clock, so it is not generous.
APEX_RECOVER_NUDGE_WAIT=${APEX_RECOVER_NUDGE_WAIT:-60}

# _apex_wait_for_agent <pane> <seconds> — block until <pane> is running a
# coding agent, or give up.
#
# Needed because a freshly split pane is a *shell* for the first second or two:
# tmux returns the pane id the moment the split exists, long before
# `direnv exec … zsh -ic 'claude …'` has execed anything. Sending into it then
# would run the message as a shell command, which _pane_is_agent exists to
# prevent — so the choice is to wait for the agent or not to nudge at all.
_apex_wait_for_agent() {
	local pane="$1" secs="$2"
	local -i ticks
	[[ $secs == <-> ]] || secs=60
	ticks=$(( secs * 2 ))
	(( ticks < 1 )) && ticks=1
	local -i i
	for (( i = 1; i <= ticks; i++ )); do
		_pane_is_agent "$pane" && return 0
		(( i < ticks )) && sleep 0.5
	done
	return 1
}

# _recover_session <member> <pane> [<session>] — the session to bring a member back
# in. <pane> is the one its agent exited in, or "". Its session can have been
# renamed and the record not have moved: that failed, or nothing has looked since.
# One made under the old name would be beside it (issue #143). <session> is where
# the pane was, for when it has been closed.
_recover_session() {
	local now=""
	if [[ -n $2 ]] && ! _member_alive "$1"; then
		now=$(tmux display-message -p -t "$2" '#S' 2>/dev/null) || now=""
		now=${now:-${3:-}}
	fi
	print -r -- "${now:-$(_member_session "$1")}"
}

# _apex_continue_resumed <manager> <member> <pane> — tell a just-resumed agent
# to carry on (issue #42).
#
# The resume path gives DELTA_AGENT_RESUME precedence over DELTA_AGENT_PROMPT on
# purpose, so a recovered worker cannot re-run its task and duplicate commits.
# The cost of that correctness is that the agent comes back and sits at an empty
# prompt forever: `status` says `starting`, seq never moves, and (before the
# reportable change above) nothing anywhere would ever say so. Two workers sat
# like that for ~24h.
#
# So `recover` delivers the nudge a human otherwise has to type. This is not the
# task prompt — see delta_resume_continuation — so the no-duplicate-work
# property the resume path buys is untouched.
#
# Synchronous, and reported line by line, on purpose. A backgrounded nudge would
# make `recover --yes` return before anyone knows whether the member is actually
# working, which is the same "looks like recovery worked" failure the transcript
# resolution above was written to avoid. Waiting a few seconds per member is the
# cheaper half of that trade, and it means the printed output — the only thing
# the manager reads — states plainly which members were nudged and which are
# still sitting at a prompt.
_apex_continue_resumed() {
	local manager="$1" member="$2" pane="$3" text rc=0
	source "${SCRIPTS}/lib/agent-prompts.sh"
	text=$(delta_resume_continuation)

	local -a ev=(--arg s "$member")
	if [[ ${APEX_RECOVER_NUDGE:-1} != 1 ]]; then
		print "  NOT nudged (APEX_RECOVER_NUDGE=${APEX_RECOVER_NUDGE}): it is waiting at an empty prompt and will not start on its own."
		print -r -- "  Send it a continuation yourself: ${SELF} send ${(q)member} <continue where you left off>"
		apex_event "$manager" "$(jq -nc "${ev[@]}" \
			'{event:"recover-continue", session:$s, delivered:false, reason:"disabled"}')"
		return 0
	fi

	if ! _apex_wait_for_agent "$pane" "$APEX_RECOVER_NUDGE_WAIT"; then
		print "  NOT nudged: pane ${pane} was still not running an agent after ${APEX_RECOVER_NUDGE_WAIT}s, so it is waiting at an empty prompt and will not start on its own."
		print -r -- "  Its launch may have failed. Look at the pane; if the agent is up, ${SELF} send ${(q)member} <continue where you left off>"
		apex_event "$manager" "$(jq -nc "${ev[@]}" \
			'{event:"recover-continue", session:$s, delivered:false,
			  reason:"pane never came up as an agent"}')"
		return 0
	fi

	# codex is up as a process before it has drawn its input box, and is typed into
	# only once that is there (_pane_refuses). opencode is up before it has loaded the
	# plugin that takes messages. And any pane may be in copy mode, with somebody
	# reading there. Refused (6) means nothing was typed, so try again for a while,
	# unless it is at a dialog, which only a person answers. Only the last refusal is
	# worth printing.
	local -i wait=60 deadline
	local codex_pane=""
	[[ $(apex_member_get "$manager" "$member" agent) != codex ]] || codex_pane=$pane
	[[ $APEX_RECOVER_NUDGE_WAIT != <-> ]] || wait=$APEX_RECOVER_NUDGE_WAIT
	(( deadline = SECONDS + wait ))
	local err
	err=$(mktemp "${TMPDIR:-/tmp}/tmux-apex-nudge.XXXXXX") || err=/dev/null
	while true; do
		rc=0
		_deliver "$member" recover "$text" 2>|"$err" || rc=$?
		(( rc == 6 && SECONDS < deadline )) || break
		# No reason given: a dialog, of any agent but codex.
		[[ -n ${APEX_SEND_BLOCKED:-} ]] || break
		! _pane_codex_dialog "$pane" || break
		sleep 1
	done
	[[ $err == /dev/null ]] || { cat "$err" >&2; rm -f -- "$err" }
	# 7, codex may have it: whether it starts a turn tells.
	if (( rc != 0 && rc != 7 )); then
		local why="delivery failed (rc=${rc})"
		# A question may have come up since the last try.
		if (( rc == 6 )) && [[ -n $codex_pane ]] && _pane_codex_dialog "$codex_pane"; then
			_pane_refuses "$codex_pane" codex || true
		fi
		(( rc != 6 )) || why="nothing was typed: ${APEX_SEND_BLOCKED:-a dialog is open} in pane ${pane}"
		# It can come up over the box that codex shows first, with the text typed.
		if (( rc == 5 )) && [[ -n $codex_pane ]] && _pane_codex_trust "$codex_pane"; then
			why="codex is asking in pane ${pane} whether to trust the folder, so what was typed was not submitted"
		fi
		print "  NOT nudged: ${why}. It has not been told to continue."
		print -r -- "  Look at the pane, then: ${SELF} send ${(q)member} <continue where you left off>"
		apex_event "$manager" "$(jq -nc "${ev[@]}" --argjson rc "$rc" \
			'{event:"recover-continue", session:$s, delivered:false, deliver_rc:$rc}')"
		return 0
	fi

	# At the trust question codex still takes what is queued, and runs it once the
	# folder is trusted. It is queued there when the conversation does not count as
	# closed (_codex_closed), as while codex is still resuming it.
	local confirmed=true
	local -i crc=0
	_apex_nudge_confirmed "$manager" "$member" "$APEX_RECOVER_NUDGE_CONFIRM" "$codex_pane" || crc=$?
	(( crc == 0 )) || confirmed=false

	if (( crc == 2 )); then
		local REPLY asks="whether to trust the folder" until="the folder is trusted"
		if ! _pane_codex_trust "$pane" && _pane_codex_startup "$pane"; then
			asks="\"${REPLY}\"" until="that is answered"
			[[ $REPLY != "$_APEX_CODEX_STARTUP[5]" ]] || asks="whether to update itself"
		fi
		print "  codex is asking in pane ${pane} ${asks}, so it has not started a turn. Only a person answers that."
		if (( rc == 7 )); then
			print "  'codex queue' did not answer in time, so codex may or may not have the nudge. Once it is answered, look at the pane."
		elif [[ ${_DELIVER_VIA:-} == native:* ]]; then
			print "  It has the nudge queued and runs it once ${until}: do not send it again."
		else
			print "  The nudge was typed before the question came up. Once it is answered, look at the pane."
		fi
	elif $confirmed; then
		print "  Nudged it to continue (${_DELIVER_VIA:-codex queue}) — it has started a turn."
	elif (( rc == 7 )); then
		print "  'codex queue' did not answer in time, and it has not started a turn after ${APEX_RECOVER_NUDGE_CONFIRM}s."
		print -r -- "  codex may have the nudge, so it was not typed as well. Look at the pane; if it stays idle, ${SELF} send ${(q)member} <continue where you left off>"
	else
		# Delivered but never acted on. The likeliest cause is the one
		# _pane_is_agent cannot rule out: the agent had execed but was still
		# restoring its conversation, and the keystrokes went nowhere.
		print "  Nudged it (${_DELIVER_VIA}), but it has NOT started a turn after ${APEX_RECOVER_NUDGE_CONFIRM}s."
		[[ -n ${APEX_SEND_UNCONFIRMED:-} ]] \
			&& print "  Its input box never drained either, so the keystrokes may never have been accepted."
		print -r -- "  It was probably still restoring its conversation when the nudge was typed. Look at the pane; if it is idle at an empty prompt, ${SELF} send ${(q)member} <continue where you left off>"
		print "  If it really never starts, it stays status=starting and \`pending\` reports it after ${APEX_STARTING_STALE}s."
	fi

	# Not known to be delivered only when codex did not answer and nothing shows.
	local delivered=true
	(( rc != 7 )) || delivered=$confirmed
	apex_event "$manager" "$(jq -nc "${ev[@]}" --arg text "$text" \
		--arg via "${_DELIVER_VIA:-}" --arg unconf "${APEX_SEND_UNCONFIRMED:-}" \
		--argjson conf "$confirmed" --argjson delivered "$delivered" \
		'{event:"recover-continue", session:$s, delivered:$delivered, confirmed:$conf,
		  via:$via, text:$text}
		 + (if $unconf != "" then {unconfirmed:true} else {} end)')"
}

# recover [--yes] [member ...] — put crashed members back, with their
# conversations intact: those whose pane is gone, and those whose pane is left
# without an agent.
#
# When the tmux server dies, every member's session and pane die with it. The
# work does not: worktrees, branches, uncommitted diffs and the agents' own
# transcripts all survive on disk, and so does the apex member record. What used
# to be missing was the link from a record to the conversation it belonged to,
# so the only recovery was a fresh spawn — which reuses the worktree but throws
# the whole conversation away and makes the agent re-derive its state from git
# and gh. This resumes instead: same worktree, same role, same task, same
# conversation (see _record_agent_session, and --resume in lib/agents/claude.sh).
#
# Deliberately not automatic on relink. A human who kills a session on purpose
# must not have it grow back; the manager invokes this when it finds dead
# members whose worktrees are still there. Dry run unless --yes, mirroring
# `reap`.
_cmd_recover() {
	local yes=false a
	local -a want=()
	for a in "$@"; do
		case "$a" in
			--yes) yes=true ;;
			-*)    _die "recover: unknown argument '$a'" ;;
			*)     want+=("$a") ;;
		esac
	done

	local manager
	manager=$(_require_manager) || exit 1
	APEX_SESSION="$manager"
	source "${SCRIPTS}/lib/agent-prompts.sh"
	source "${SCRIPTS}/lib/agent-launch.sh"

	local -a plan=()
	# Declared here, not in the loops: a bare `local` for a name that already
	# is one prints its value.
	local s exited wt role mode model perm agent profile issue pr sid task session note recorded p dup
	# By the keys they have now: a member comes back in the session of its key, and
	# may be asked for by an older one.
	local -a members=(${(f)"$(_apex_members_now "$manager")"})
	local -i i
	for (( i = 1; i <= ${#want}; i++ )); do want[i]=$(_apex_member_current "$manager" "$want[i]"); done
	for s in $members; do
		[[ -z $s ]] && continue
		(( ${#want} )) && [[ ${want[(Ie)$s]} == 0 ]] && continue
		if note=$(_member_unclear "$manager" "$s"); then
			print -r -- "  $s  — $note"
			continue
		fi
		exited=$(_member_agent_pane "$manager" "$s")
		# Alive under another name too, when its record could not be moved there.
		if _member_alive "$s" || _member_alive_elsewhere "$manager" "$s"; then
			_member_agent_exited "$manager" "$s" "$exited" || continue
			exited=${exited:-$(_member_pane "$s")}
		fi

		wt=$(apex_member_get "$manager" "$s" worktree)
		role=$(apex_member_get "$manager" "$s" role);  [[ -z $role ]] && role=worker
		mode=$(apex_member_get "$manager" "$s" mode)
		model=$(apex_member_get "$manager" "$s" model)
		perm=$(apex_member_get "$manager" "$s" permission_mode)
		# An empty agent is a record from before members stored one, when every
		# launch was claude — not a request for today's default.
		agent=$(apex_member_get "$manager" "$s" agent); [[ -z $agent ]] && agent=claude
		profile=$(apex_member_get "$manager" "$s" profile)
		issue=$(apex_member_get "$manager" "$s" issue)
		pr=$(apex_member_get "$manager" "$s" review_pr)
		session=$(_recover_session "$s" "$exited")

		if [[ -z $wt || ! -d $wt ]]; then
			print -r -- "  $s  — SKIP: worktree gone (${wt:-<unrecorded>}); nothing to recover into"
			continue
		fi

		if [[ -n $pr ]]; then task="pr:$pr"; elif [[ -n $issue ]]; then task="issue:$issue"; else task=""; fi

		# Already back? A previous recover, or a plain spawn, may have put a live
		# pane on this task in this session. Don't add a second one.
		#
		# A member with neither an issue nor a PR has an empty task, and
		# _register-member does not set @apex_task at all in that case — so
		# matching on the task would skip this guard entirely and every
		# `recover --yes` would stack another pane. Fall back to "any pane in
		# this session that is already an apex member".
		if _session_alive "$session"; then
			dup=""
			for p in ${(f)"$(_session_panes "$session")"}; do
				[[ $p == "$exited" ]] && continue
				if [[ -n $task ]]; then
					[[ $(tmux show-option -p -t "$p" -qv @apex_task 2>/dev/null) == "$task" ]] \
						&& dup="$p" && break
				else
					[[ -n $(tmux show-option -p -t "$p" -qv @apex_session 2>/dev/null) ]] \
						&& dup="$p" && break
				fi
			done
			if [[ -n $dup ]]; then
				print -r -- "  $s  — SKIP: ${session}:${dup} is already live on ${task:-this session}"
				continue
			fi
		fi

		# The agent's own session store, not the record, decides what can be
		# resumed: handing a dead id to --resume was the one failure mode worth
		# avoiding, because it looks like recovery worked. The recorded id is
		# the member's own report of the conversation it was in (its hooks read
		# it from the agent, see _record_agent_session), so it wins whenever the
		# store still holds it — rediscovering it instead can only guess, and
		# for codex the guess is "newest in this worktree", which a worker and its
		# reviewer share, and for opencode there is none. Only a recorded id the store no longer
		# has is re-derived, and the record corrected.
		recorded=$(apex_member_get "$manager" "$s" agent_session_id)
		if _agent_session_exists "$agent" "$wt" "$recorded"; then
			sid="$recorded"
			note="resume ${sid}"
		else
			sid=$(_agent_session_for "$agent" "$wt" "$issue" "$pr" 2>/dev/null) || sid=""
			note="resume ${sid:-<none found>}"
			if [[ -n $recorded && $recorded != "$sid" ]]; then
				note+=" (recorded id ${recorded} no longer resolves; record corrected)"
			fi
		fi
		[[ -z $sid ]] && note="fresh (no resumable conversation found)"

		plan+=("${s}"$'\t'"${session}"$'\t'"${wt}"$'\t'"${role}"$'\t'"${task}"$'\t'"${sid}"$'\t'"${agent}"$'\t'"${mode}"$'\t'"${model}"$'\t'"${perm}"$'\t'"${profile}"$'\t'"${issue}"$'\t'"${pr}"$'\t'"${exited}")
		[[ -n $exited ]] && note+="; its agent has exited, so a new pane is added and ${exited} is left to you"
		print -r -- "  $s  — role=${role} ${task:+task=${task} }worktree=${wt}  ${note}"
	done

	if (( ${#plan} == 0 )); then
		print "Nothing to recover."
		return
	fi

	if ! $yes; then
		print "\n${#plan} dead member(s) recoverable. Re-run with --yes to recreate their panes."
		return
	fi

	local row system prompt inner pane born
	for row in "${plan[@]}"; do
		local -a f=("${(@s:	:)row}")
		local old_key="${f[1]}" session="${f[2]}" wt="${f[3]}" role="${f[4]}" task="${f[5]}"
		local sid="${f[6]}" agent="${f[7]}" mode="${f[8]}" model="${f[9]}" perm="${f[10]}"
		local profile="${f[11]}" issue="${f[12]}" pr="${f[13]}" exited="${f[14]}"

		# Bringing back the members before this one can have taken its key.
		old_key=${_APEX_SET_ASIDE[$old_key]:-$old_key}

		# The plan may be minutes old by now: nudging each member before this one
		# takes a while, and someone may have brought this one back.
		if [[ ! -f $(apex_member_file "$manager" "$old_key") ]]; then
			print -r -- "Skipped $old_key: its record has moved since the plan was made"
			continue
		fi
		if { { [[ -n $exited ]] && _member_alive "$old_key" } \
				|| _member_alive_elsewhere "$manager" "$old_key" } \
			&& ! _member_agent_exited "$manager" "$old_key"; then
			print -r -- "Skipped $old_key: its pane has an agent again"
			continue
		fi
		session=$(_recover_session "$old_key" "$exited" "$session")

		# Pane width follows the shape of the session, so a recovered layout is
		# the layout the human is used to: a session we just made gets the
		# dev-layout split (editor | agent), a surviving one gets the narrower
		# extra-pane width the picker uses.
		local pct=$DELTA_AGENT_PANE_PCT_EXTRA
		if ! _session_alive "$session"; then
			delta_new_session "$session" "$wt" 2>/dev/null \
				|| { print -ru2 -- "recover: could not create session '$session'"; continue }
			_apex_session_label "$session" "$wt" "$pr"
			pct=$DELTA_AGENT_PANE_PCT_NEW
		fi

		local adapter="${SCRIPTS}/lib/agent-adapter.sh"
		system=$(delta_managed_prompt "$role" "$manager")
		prompt=$(delta_task_prompt "$issue" "$pr" "$mode" "$agent")
		inner=$(delta_agent_launch_cmd "${(q)agent}" "$model" "$perm" "$system" "$prompt" "$wt" "$adapter" "$sid" 1)
		pane=$(tmux split-window -t "$(delta_tmux_arg "$session")" -h -p $pct -c "$(delta_tmux_literal "$wt")" -P -F '#{pane_id}' \
			direnv exec "$(delta_tmux_arg "$wt")" zsh -ic "$inner" 2>/dev/null)
		if [[ -z $pane ]]; then
			print -ru2 -- "recover: could not create an agent pane in '$session'"
			continue
		fi

		# `reap` compares spawned_at with when the member's PR closed, so it
		# stays the original one: a PR that merged while the member was down is
		# still its own. Read before registering, which overwrites it.
		born=$(apex_member_get "$manager" "$old_key" spawned_at)

		# New pane, new member key. The member moves there with its inbox and its
		# pair, and registration then starts its record over: a new life on the
		# same task. recovered_at restarts the stalled-start clock for the new
		# pane. It and the status go along with the move, or the shell the agent is
		# launched from would pass for a dead agent until the registration.
		local new_key="${session}:${pane}" now="$(date +%s)"
		# It also fails when the new agent's own hook was first (relink). But when it
		# was not made at all, registering would leave two records of the member, and
		# the unread messages with the dead one.
		_apex_member_move "$manager" "$old_key" "$new_key" \
			"{\"status\":\"starting\",\"recovered_at\":$now}" || true
		if [[ $(apex_member_key "$manager" "$old_key") != "$new_key" ]]; then
			tmux kill-pane -t "$pane" 2>/dev/null
			print -ru2 -- "recover: could not move the record of $old_key to its new pane (is the disk full, or another move stuck?). It is as it was; try again."
			continue
		fi
		# Only now, with the pane there to stay.
		tmux set-option -t "$(delta_tmux_arg "$session")" @agent_pane "$pane" 2>/dev/null
		# The old pane keeps its scrollback but stops being the member.
		[[ -n $exited ]] && _apex_pane_release "$exited"
		[[ -z ${_APEX_SET_ASIDE[$new_key]:-} ]] \
			|| print -r -- "  ${new_key} was also the key of another dead member, from before tmux restarted. That one is ${_APEX_SET_ASIDE[$new_key]} now."
		_cmd_register_member "$pane" "$manager" "$role" "$task" "$wt" \
			"$model" "$perm" "$mode" "$agent" "$profile" "$issue" "$pr" "$sid" >/dev/null
		apex_member_merge "$manager" "$new_key" "$(jq -nc --arg born "$born" --argjson now "$now" \
			'{spawned_at: (if $born == "" then null else ($born | tonumber) end), recovered_at: $now}')"

		apex_event "$manager" "$(jq -nc --arg old "$old_key" --arg new "$new_key" \
			--arg sid "$sid" --arg role "$role" \
			'{event:"recover", session:$new, previous_session:$old, role:$role,
			  agent_session_id:$sid, resumed:($sid != "")}')"

		if [[ -n $sid ]]; then
			print -r -- "Recovered $new_key (resumed conversation $sid)"
			# A resumed agent restores context and waits; a fresh one was launched
			# with the task prompt and is already working. Only the first needs
			# telling to carry on, and only the first must never be re-prompted.
			_apex_continue_resumed "$manager" "$new_key" "$pane"
		else
			print -r -- "Recovered $new_key (fresh conversation — nothing resumable found)"
		fi
	done

	tmux refresh-client -S 2>/dev/null
}

_cmd_profiles() {
	local rows rc
	rows=$(apex_profiles_list); rc=$?
	case $rc in
		0) ;;
		1) _die "profiles: missing $(apex_profiles_repo_file)" ;;
		2) _die "profiles: malformed JSON in $(apex_profiles_repo_file)" ;;
		3) _die "profiles: malformed JSON in $(apex_profiles_user_file)" ;;
	esac
	[[ -z $rows ]] && { print "No profiles defined."; return; }
	print -r -- "$rows" | awk -F'\t' '{printf "  %-10s agent=%-9s model=%-16s flags=%-20s %s\n", $1, $2, $3, $4, $5}'
}

# ─── watch (fast automatic ping delivery) ────────────────────────────
#
# `pending` is the whole delivery mechanism, and until now the only things
# that called it were the manager's own Claude Code hooks: before a human
# message, mid-turn after a tool batch, at end of turn, and on resume. All
# four are *manager-driven*. Nothing fires on a worker transition, so a
# manager that has finished its turn and is waiting sits blind: a worker can
# go `attention` and stay there indefinitely while `pending` would have
# reported it correctly the whole time, had anyone asked (issue #14).
#
# `watch` is the thing that asks. It is a plain background process, not an
# agent turn — one tick is a few file reads, so it can run at ~1s cadence,
# and it only spends manager tokens when there is genuinely something to
# deliver. That is the entire point of the split: `/loop 20m` pays a full
# manager turn per tick whether or not anything happened, which is why it
# had to be slow; this pays nothing per tick and a single turn per event.
#
# Delivery still goes through the same door as everything else — the nudge
# lands in the manager's input box via `_send_to_pane`, which fires the
# manager's UserPromptSubmit hook, which calls `pending --mark-delivered`
# and attaches the real event list as context. So the watcher never has to
# format or dedupe pings itself, and a manager with no hooks wired degrades
# to exactly the behaviour it has today (see `doctor`).
#
# Writing into the manager's pane is the thing `_record_status` deliberately
# refuses to do (issue #5: a keystroke can splice into a human's in-flight
# draft or the agent's own ghost autosuggestion, indistinguishable from
# outside the pane). That refusal is why this is a separate, guarded path
# rather than a push from the worker's hook:
#
#   - Only ever into a pane actually running an agent (`_pane_is_agent`).
#   - Never while the input box has text that is *changing*. A human typing
#     moves the box every few seconds; Claude Code's ghost text does not. So
#     unsent input defers the nudge, and only a box that has sat byte-identical
#     for APEX_WATCH_BOX_GRACE seconds is treated as stale and cleared —
#     otherwise ghost text would block delivery forever, which is the failure
#     this command exists to fix.
#   - One nudge per distinct set of undelivered pings, re-sent at most once
#     every APEX_WATCH_RENUDGE seconds if the manager still hasn't consumed
#     them (a queued message behind a long turn, a swallowed Enter).
#
# A codex manager is not typed into either way: see _apex_watch_codex.
#
# Knobs: APEX_WATCH_INTERVAL (1s), APEX_WATCH_BOX_GRACE (60s),
# APEX_WATCH_RENUDGE (60s), APEX_POLITE_STALE (600s, codex managers).

APEX_WATCH_INTERVAL=${APEX_WATCH_INTERVAL:-1}
APEX_WATCH_BOX_GRACE=${APEX_WATCH_BOX_GRACE:-60}
APEX_WATCH_RENUDGE=${APEX_WATCH_RENUDGE:-60}
# The same knob, for the same thing, as in apex-claude-wait.sh, and as forgiving.
APEX_POLITE_STALE=${APEX_POLITE_STALE:-600}
[[ $APEX_POLITE_STALE == <-> ]] || APEX_POLITE_STALE=600

# _apex_watch_check_knobs — refuse to start on a knob that isn't a number.
#
# Not pedantry. A non-numeric interval makes `sleep` fail instantly, and the
# loop has no way to tell that from a slept second: it would spin a core
# running full ticks forever. The same value also blows up `--argjson` when the
# daemon records itself, and a failed `jq` there used to leave an empty state
# file behind, which is its own failure mode (see _apex_watch_save). Catch it
# once, at the door, rather than three times downstream.
_apex_watch_check_knobs() {
	local k v
	for k in APEX_WATCH_INTERVAL APEX_WATCH_BOX_GRACE APEX_WATCH_RENUDGE; do
		v=${(P)k}
		[[ $v =~ '^[0-9]+(\.[0-9]+)?$' ]] || _die "watch: $k must be a number, got '$v'"
	done
}

_apex_watch_pidfile()   { printf '%s/watch.pid' "$(apex_dir "$1")"; }
_apex_watch_statefile() { printf '%s/watch-state.json' "$(apex_dir "$1")"; }

# _apex_pending_sig <manager> — a stable one-line fingerprint of everything
# `pending` would report right now, or "" for nothing to report.
#
# This is the cheap gate the tick rate depends on, so it deliberately does
# not go near `_member_facts`: that shells out to git and the PR cache per
# member, which is fine once per manager turn and far too expensive once per
# second. Same predicate as `_cmd_pending` (idle/attention, seq ahead of
# pinged_seq), read straight out of the member state files in one jq.
#
# The seq is part of the fingerprint, not just the session: a worker that
# settles, gets pinged, wakes and settles again is a new event to deliver,
# and keying on session alone would swallow it as a duplicate.
# The predicate itself lives above `_cmd_pending` — all three readers of it
# share that one definition, which is the point (issue #23).

_apex_pending_sig() {
	local manager="$1" dir
	dir=$(apex_members_dir "$manager")
	local -a files=("$dir"/*.json(N)) names=()
	(( ${#files} )) || return 0
	local f
	for f in "${files[@]}"; do names+=("${${f:t}:r}"); done

	# One slurped jq over every member file is the cheap path. Names travel as a
	# single newline-joined --arg to line up with the slurped documents: jq's
	# --args cannot be used for this, it would swallow the file list as
	# positional arguments and leave jq reading stdin. Newline and not comma —
	# tmux session names may contain a comma (`tmux new-session -s a,b` is
	# legal), which would split one name into two and misalign every name after
	# it, but they cannot contain a newline.
	local sig rc=0
	sig=$(jq -rs --arg names "${(pj:\n:)names}" "$_APEX_REPORTABLE_JQ"'
		($names | split("\n")) as $n
		| [ range(0; length) as $i
		    | .[$i]
		    | select(reportable)
		    | $n[$i] + sig_tail ]
		| sort | join(",")' "${files[@]}" 2>/dev/null) || rc=$?
	if (( rc == 0 )); then
		print -r -- "$sig"
		return 0
	fi

	# A slurp aborts on the first unparseable document, so one truncated member
	# file would otherwise return "" for the whole set — a poller that reports
	# itself healthy in `doctor` and `watch --status` and will never fire again,
	# while `_cmd_pending` (which reads each file on its own) keeps answering
	# correctly. Degrade per file instead, so a corrupt record only ever loses
	# its own member, and say so in the event log rather than silently.
	apex_event "$manager" "$(jq -nc '{event:"watch-degraded",
		reason:"unparseable member state; falling back to per-file reads"}')"
	local -a out=()
	local i one
	for (( i = 1; i <= ${#files}; i++ )); do
		one=$(jq -r "$_APEX_REPORTABLE_JQ"'
			select(reportable)
			| sig_tail
			' "${files[$i]}" 2>/dev/null) || continue
		[[ -n $one ]] && out+=("${names[$i]}${one}")
	done
	# (@o), not (o): inside double quotes a nested ${(o)out} collapses to one
	# space-joined word, leaving the outer (j:,:) a single element and nothing
	# to join — so this path used to emit "a b" where the slurped path emits
	# "a,b". Both halves matter: the separator differs on every fallback with
	# two pending members, and the sort keeps the two paths agreeing if the
	# glob ever stops arriving in order. A sig that changes shape without the
	# pending set changing is a spurious nudge into the manager's pane.
	print -r -- "${(j:,:)${(@o)out}}"
}

# _apex_pending_markable <manager> — 1 when there are events and none of their
# records takes a write, so `pending --mark-delivered` would hand over nothing.
_apex_pending_markable() {
	local s failed=0
	for s in ${(f)"$(apex_members "$1")"}; do
		jq -e "$_APEX_REPORTABLE_JQ"'reportable' "$(apex_member_file "$1" "$s")" >/dev/null 2>&1 || continue
		apex_member_merge_existing "$1" "$s" '{}' && return 0
		failed=1
	done
	return $failed
}

# _apex_watch_state <manager> <key> / _apex_watch_save <manager> <patch-json>
#
# Tick state lives in a file rather than in shell variables so that a
# `watch --once` invocation behaves identically to one iteration of the
# daemon loop — that is what makes the decision logic testable, and it also
# means a restarted daemon does not re-nudge for pings it already sent.
_apex_watch_state() {
	local f
	f=$(_apex_watch_statefile "$1")
	[[ -f $f ]] || return 0
	jq -r --arg k "$2" '.[$k] // "" | tostring' "$f" 2>/dev/null
}

# _apex_watch_repair <manager> — if the state file exists but does not parse,
# replace it with an empty object. Returns 1 when it had to.
#
# Not cosmetic: every key read out of an unparseable file comes back "", and ""
# is not a safe default anywhere in the tick. It makes the debounce compare
# against an empty last-signature (so every tick looks like a brand-new event)
# and the grace window start at the epoch (so every box looks stale). At a 1s
# cadence that is a nudge per second, each one clearing the manager's input box
# — the exact hazard this path is guarded against. So the tick repairs the file
# and skips its own turn rather than acting on nothing.
_apex_watch_repair() {
	local f
	f=$(_apex_watch_statefile "$1")
	[[ -f $f ]] || return 0
	jq -e . "$f" >/dev/null 2>&1 && return 0
	apex_write_atomic "$f" '{}'
	return 1
}

# Every read of the base goes through jq rather than `cat`, and a failure is
# reported rather than written. Without that, one bad merge writes an empty
# state file, every later save reads the empty base and fails identically, and
# the file never recovers: `_apex_watch_state` then answers "" for every key,
# which does not fail closed — it makes the debounce stop debouncing and the
# grace window expire instantly, so the daemon types a nudge per second into
# the manager's pane, clearing whatever is in the box each time. That is the
# precise hazard this whole path is guarded against.
_apex_watch_save() {
	local manager="$1" patch="$2" f base merged
	[[ -n $patch ]] || return 1
	f=$(_apex_watch_statefile "$manager")
	base=$(jq -c . "$f" 2>/dev/null) || base='{}'
	[[ -n $base ]] || base='{}'
	merged=$(printf '%s\n%s\n' "$base" "$patch" | jq -s '.[0] * .[1]') || return 1
	[[ -n $merged ]] || return 1
	apex_write_atomic "$f" "$merged"
}

# _apex_client_activity <manager> <pane> — epoch seconds of the most recent
# input from a client that is currently looking at <pane>, or "" if there is no
# such client.
#
# client_activity is a *client* attribute, so `list-clients -t <session>` alone
# answers a broader question than the one being asked: it would count typing in
# a sibling shell pane, a window switch, or a scroll in copy-mode as evidence
# that the human is mid-draft in the manager's box. In a session where someone
# works steadily next door, that defers delivery for as long as they keep
# working — a partial return of the blindness this whole path exists to fix. So
# narrow it to clients whose active pane really is the manager's.
#
# One `display-message` per attached client is more tmux calls than the tick
# budget would like, but this only runs on the cold path: something is pending,
# the box is non-empty, and it has not changed since the last tick.
#
# Treat this as a conservative extra reason to *defer*, never as the thing that
# authorises a clear — the `box_since` timer below is what guarantees the window
# eventually closes. Two limits worth naming: whether client_activity advances
# on every keystroke is not something this repo can assert (it cannot synthesise
# real client input — `send-keys` goes through the server, not a client's tty),
# and observation only confirms the half that matters, that it stays frozen
# while a pane emits output with nobody typing.
_apex_client_activity() {
	local manager="$1" pane="$2" c t best=""
	[[ -n $pane ]] || return 0
	for c in ${(f)"$(tmux list-clients -t "$(delta_tmux_arg "=$manager")" -F '#{client_name}' 2>/dev/null)"}; do
		[[ -n $c ]] || continue
		[[ $(tmux display-message -p -c "$c" '#{pane_id}' 2>/dev/null) == "$pane" ]] || continue
		t=$(tmux display-message -p -c "$c" '#{client_activity}' 2>/dev/null)
		[[ $t =~ '^[0-9]+$' ]] || continue
		# Explicit `if`, not `[[ ]] || (( )) && best=$t`: that form is correct
		# (|| and && are equal-precedence and left-associative, so the two
		# tests group together) but it reads identically to the other
		# grouping, which would also happen to work here — so it gives a
		# later editor no signal that the precedence is load-bearing.
		if [[ -z $best ]] || (( t > best )); then
			best=$t
		fi
	done
	[[ -n $best ]] && print -r -- "$best"
	return 0
}

# _apex_watch_gone <manager> — mark each member whose agent has gone, once, for
# `pending` to report: a dead agent sends no event (issue #117). The mark is
# dropped once the pane runs an agent again.
#
# Runs every tick, so the usual cost is one jq and one list-panes however many
# members there are. Only a pane that is missing, dead or at a shell is looked
# at further, with the check `status` and `recover` use.
#
# Left alone: a member being reaped, and one that is `finished`.
_apex_watch_gone() {
	local manager="$1" dir f rows
	dir=$(apex_members_dir "$manager")
	_apex_member_sweep "$manager"
	local -a files=("$dir"/*.json(N))
	(( ${#files} )) || return 0
	# "m <file>" for a marked member, "u <file>" for one to check.
	local prog="$_APEX_REPORTABLE_JQ"'
		select((reaping | not) and (.gone != null or (finished | not)))
		| "\(if .gone != null then "m" else "u" end) \(input_filename)"'
	# One unreadable record must not hide the ones after it.
	rows=$(jq -r "$prog" "${files[@]}" 2>/dev/null) \
		|| rows=$(for f in "${files[@]}"; do jq -r "$prog" "$f" 2>/dev/null; done)
	[[ -n $rows ]] || return 0

	# "<pane> <dead> <session>:<command>"; a session name cannot contain ':'.
	# What runs in each pane, "" in a dead one.
	local line rest key cmd
	local -A panes=()
	for line in ${(f)"$(tmux list-panes -a -F '#{pane_id} #{pane_dead} #{session_name}:#{pane_current_command}' 2>/dev/null)"}; do
		[[ $line == %<->\ [01]\ *:* ]] || continue
		rest=${line#* * }
		cmd=${rest#*:}
		[[ ${line#* } == 1\ * ]] && cmd=""
		panes[${rest%%:*}:${line%% *}]=$cmd
	done
	# No panes at all is tmux not answering, not everybody dying.
	(( ${#panes} )) || return 0

	local -a reply
	local agent
	for line in ${(f)rows}; do
		key=${${line:t}%.json}
		cmd=""
		(( ! ${+panes[$key]} )) || cmd=$panes[$key]
		if [[ $line == m\ * ]]; then
			# Its agent there again: the next death is news again.
			[[ -n $cmd ]] && (( ! ${_APEX_SHELLS[(Ie)$cmd]} )) || continue
			agent=$(apex_member_get "$manager" "$key" agent)
			_agent_own_names "${agent:-claude}"
			(( ! ${reply[(Ie)$cmd]} )) \
				|| apex_member_merge "$manager" "$key" '{}' 'del(.gone, .gone_pinged)'
			continue
		fi
		[[ -z $cmd ]] || (( ${_APEX_SHELLS[(Ie)$cmd]} )) || continue
		# A key missing from the list may still be a renamed session.
		if _member_alive "$key" || _member_alive_elsewhere "$manager" "$key"; then
			_member_agent_exited "$manager" "$key" || continue
		fi
		# Not if it has another key by now: then it was moved to a pane that is there.
		apex_member_merge_here "$manager" "$key" "{\"_now\":$(date +%s)}" \
			"$_APEX_REPORTABLE_JQ"'._now as $t | del(._now)
			| if .gone == null and (reaping | not) then .gone = $t else . end' || continue
		apex_event "$manager" "$(jq -nc --arg s "$key" '{event:"agent-gone", session:$s}')"
	done
}

# _apex_watch_codex <manager> <pane> <sig> <now> — the tick for a codex manager:
# hand it the pending events with `codex queue`, which starts a turn and leaves
# the input box alone. 1 when the manager is not codex. 2 when this cannot deliver,
# because no conversation is on record, the last turn was interrupted or the call
# failed, which `codex_why` then says, and typing may, if _codex_ready.
#
# The message carries the events instead of leaving them to codex's prompt hook.
# That hook does fire for a queued message, but it cannot be relied on: codex
# skips hooks the human has not trusted, and 0.180 runs them in one daemon shared
# by every codex, with the TMUX_PANE of whichever started it.
#
# When, by the tmux option @apex_wake_mode:
#   quiet   never; the events wait for a turn that happens anyway
#   polite  (default) not while there is a draft in the input box, and not while a
#           turn is running or codex asks for an approval. codex would only hold the message until that ends, and
#           then take one turn for each.
#   eager   at once
#
# Never to a conversation that the pane no longer shows, see _codex_viewed.
#
# What holds a wake back is read off the pane, so it can be wrong. It decides only
# *when*: nothing here can touch the draft. For the same reason a draft stops
# counting once it has not changed for APEX_POLITE_STALE seconds, and a running turn
# once its clock stands still.
typeset -g _CODEX_CLOSED_WHY="the codex conversation that ran 'init' is closed"
_apex_watch_codex() {
	local manager="$1" pane="$2" sig="$3" now="$4"
	typeset -g codex_why=""
	[[ $(jq -r '.agent // empty' "$(apex_file "$manager")" 2>/dev/null) == codex ]] || return 1

	local wake
	wake=$(tmux display-message -p -t "$pane" '#{@apex_wake_mode}' 2>/dev/null)
	if [[ $wake == quiet ]]; then
		print -r -- "wake mode is quiet; the events wait for $manager's next turn"
		_apex_watch_unblocked "$manager"
		return 0
	fi

	local thread failed
	if ! thread=$(_codex_manager_thread "$manager"); then
		codex_why="no codex conversation is on record"
		return 2
	fi
	local viewed=0
	_codex_viewed "$manager" "$thread" "$now" || viewed=$?
	if (( viewed == 1 )); then
		# Not typed either: what is in the pane now is not the manager.
		print -r -- "the conversation that manages $manager is closed; not delivering"
		_apex_watch_blocked "$manager" "$sig" "$now" "$_CODEX_CLOSED_WHY"
		return 0
	elif (( viewed == 2 )); then
		print -r -- "waiting to see whether $pane still shows the conversation that manages $manager"
		_apex_watch_unblocked "$manager"
		return 0
	fi
	failed=$(_apex_watch_state "$manager" queue_failed_at)
	if [[ $failed == <-> ]] && (( now - failed < APEX_WATCH_RENUDGE )); then
		codex_why="'codex queue' failed (exit $(_apex_watch_state "$manager" queue_rc))"
		return 2
	fi

	# Delivered events are no longer pending, so the same ones again means that
	# marking them failed. After a call that was not answered in time, codex may
	# have them, so that is given as long to show, whatever else came in.
	local last
	last=$(_apex_watch_state "$manager" nudged_at)
	[[ $last == <-> ]] && (( now - last < APEX_WATCH_RENUDGE )) \
		&& [[ $sig == "$(_apex_watch_state "$manager" sig)" \
			|| $(_apex_watch_state "$manager" queue_rc) == 124 ]] && return 0

	if [[ $wake != eager ]]; then
		local since REPLY
		_codex_look "$pane"
		# codex would take the message into its queue, where it stays if the
		# approval is declined with Esc.
		if [[ -z $codex_box ]] && _pane_codex_dialog "$pane"; then
			print -r -- "$manager is asking for an approval or an answer; deferring"
			_apex_watch_blocked "$manager" "$sig" "$now" "$(_codex_asks "$REPLY")" passing
			return 0
		fi
		if _codex_turn_live "$manager" "$now"; then
			print -r -- "$manager has a running turn; deferring"
			_apex_watch_unblocked "$manager"
			return 0
		fi
		if [[ -n $codex_draft ]] && ! _apex_nudge_left "$codex_draft"; then
			since=$(_apex_watch_state "$manager" box_since)
			if [[ $codex_draft != "$(_apex_watch_state "$manager" box)" || $since != <1-> ]]; then
				since=$now
				_apex_watch_save "$manager" \
					"$(jq -nc --arg b "$codex_draft" --argjson t "$now" '{box:$b, box_since:$t}')" || true
			fi
			if (( now - since < APEX_POLITE_STALE )); then
				print -r -- "$manager has a draft; deferring"
				_apex_watch_unblocked "$manager"
				return 0
			fi
		fi
	fi

	if _codex_interrupted "$thread"; then
		codex_why="codex was interrupted and leaves its queue alone until the next turn"
		return 2
	fi

	local rc=0
	# A subshell, because `pending` finds its manager through the pane it runs in,
	# and exits when there is none.
	( export TMUX_PANE="$pane"; _cmd_pending --mark-delivered --codex-thread="$thread" ) >/dev/null || rc=$?
	if (( rc == 75 )); then
		print -r -- "another delivery to $manager is under way; leaving it to that"
		return 0
	fi
	if (( rc == 74 )); then
		# Tried again after APEX_WATCH_RENUDGE, not on every tick.
		_apex_watch_save "$manager" "$(jq -nc --arg s "$sig" --argjson t "$now" '{sig:$s, nudged_at:$t}')" || true
		_apex_watch_blocked "$manager" "$sig" "$now" "they cannot be marked delivered"
		return 0
	fi
	apex_event "$manager" "$(jq -nc --arg s "$sig" --arg t "$thread" --argjson rc "$rc" \
		'{event:"watch-nudge", via:"codex queue", thread:$t, pending:$s, rc:$rc}')"
	if (( rc && rc != 124 )); then
		_apex_watch_save "$manager" "{\"queue_failed_at\":$now, \"queue_rc\":$rc}"
		print -r -- "codex queue failed for $manager (rc=$rc)"
		codex_why="'codex queue' failed (exit $rc)"
		return 2
	fi
	_apex_watch_save "$manager" "$(jq -nc --arg s "$sig" --argjson t "$now" --argjson rc "$rc" \
		'{sig:$s, nudged_at:$t, box:"", box_since:0, queue_failed_at:0, queue_rc:$rc}')"
	if (( rc == 124 )); then
		print -r -- "codex queue did not answer in time for $manager; trying again later"
		_apex_watch_blocked "$manager" "$sig" "$now" "'codex queue' does not answer"
	else
		print -r -- "queued for $manager: $sig"
		_apex_watch_unblocked "$manager"
	fi
}

# _apex_watch_blocked <manager> <sig> <now> <why> [passing] — the events cannot be
# delivered to a manager at the moment. Nothing it shows would say so, so this is
# logged when it starts, kept for `doctor` and `status`, and once it has lasted a few
# minutes shown to whoever is attached: each once, until _apex_watch_unblocked.
#
# With `passing` it is something that people do there all the time, as reading in
# copy mode (issue #184). That is logged only once it has lasted as well.
typeset -g _APEX_BLOCKED_TELL_SECS=180
typeset -g _APEX_UNBLOCKED='"blocked_since":"","blocked_why":"","blocked_told":"","blocked_logged":"","blocked_passing":""'
_apex_watch_blocked() {
	local manager="$1" sig="$2" now="$3" why="$4" passing="${5:-}" since c told=""
	local say="apex: events cannot be delivered to this manager, see 'tmux-apex.sh doctor'"
	[[ -z $passing ]] || say="apex: events are waiting for this manager, because $why"
	since=$(_apex_watch_state "$manager" blocked_since)
	[[ $since == <1-> ]] || since=$now
	_apex_watch_save "$manager" "$(jq -nc --argjson t "$since" --arg w "$why" --arg p "$passing" \
		'{blocked_since:$t, blocked_why:$w, blocked_passing:$p}')" || return 0
	if [[ -z $passing ]] || (( now - since >= _APEX_BLOCKED_TELL_SECS )); then
		if [[ -z $(_apex_watch_state "$manager" blocked_logged) ]] \
			&& _apex_watch_save "$manager" '{"blocked_logged":1}'; then
			apex_event "$manager" "$(jq -nc --arg r "events are not being delivered: $why" --arg s "$sig" \
				'{event:"watch-degraded", reason:$r, pending:$s}')"
		fi
	fi
	(( now - since >= _APEX_BLOCKED_TELL_SECS )) || return 0
	[[ -z $(_apex_watch_state "$manager" blocked_told) ]] || return 0
	for c in ${(f)"$(tmux list-clients -t "$(delta_tmux_arg "=$manager")" -F '#{client_name}' 2>/dev/null)"}; do
		tmux display-message -c "$c" -d 15000 "$say" 2>/dev/null && told=1
	done
	[[ -z $told ]] || _apex_watch_save "$manager" '{"blocked_told":1}' || true
}

_apex_watch_unblocked() {
	[[ -z $(_apex_watch_state "$1" blocked_since) ]] \
		|| _apex_watch_save "$1" "{$_APEX_UNBLOCKED}" || true
}

# _apex_blocked_line <manager> [<pane>] — what _apex_watch_blocked has kept, for `status` and
# `doctor`. Nothing when it is not blocked, or only for a moment so far by something
# that passes.
_apex_blocked_line() {
	local since passing verb="NOT WORKING"
	since=$(_apex_watch_state "$1" blocked_since)
	[[ $since == <1-> && -n $(_apex_pending_sig "$1") ]] || return 0
	passing=$(_apex_watch_state "$1" blocked_passing)
	since=$(( $(date +%s) - since ))
	[[ -z $passing ]] || { (( since >= _APEX_BLOCKED_TELL_SECS )) || return 0; verb=WAITING }
	print -r -- "Wakes: $verb. Events have been waiting for $(( since / 60 )) min and are not being delivered to ${2:-the manager}:"
	print -r -- "  $(_apex_watch_state "$1" blocked_why)."
	print -r -- "  '${SELF} pending' shows them."
}

# _apex_watch_tick <manager> — one poll. Prints a line per action taken so
# `watch --once` is inspectable by hand; silent when there is nothing to do.
_apex_watch_tick() {
	local manager="$1" sig now
	if ! _apex_watch_repair "$manager"; then
		print -r -- "watch state was unreadable; reset and skipping this tick"
		return 0
	fi
	_apex_watch_gone "$manager"
	sig=$(_apex_pending_sig "$manager")
	now=$(date +%s)

	if [[ -z $sig ]]; then
		# Nothing outstanding: forget the box we were waiting on, so the next
		# real event starts its grace window from scratch instead of inheriting
		# a stale timestamp and clearing someone's draft immediately.
		_apex_watch_save "$manager" "{\"box\":\"\",\"box_since\":0,\"turn\":\"\",$_APEX_UNBLOCKED}"
		return 0
	fi

	local pane opencode=0
	pane=$(_agent_pane "$manager")
	_pane_runs_opencode "$pane" "$(jq -r '.agent // empty' "$(apex_file "$manager")" 2>/dev/null)" && opencode=1
	# The manager's extension pulls `pending` itself; typing would only
	# interrupt the human (issue #78).
	if _pane_native_delivery "$pane"; then
		if (( opencode )) && ! _pane_has_chat "$pane"; then
			_apex_watch_blocked "$manager" "$sig" "$now" "$_OPENCODE_NO_CHAT"
			print -r -- "the opencode of $manager has no conversation of its own; not delivered"
			return 0
		fi
		_apex_watch_unblocked "$manager"
		print -r -- "$manager takes delivery in-process; not typing"
		return 0
	fi
	if ! _pane_is_agent "$pane"; then
		print -r -- "no agent pane for $manager; not delivering"
		return 0
	fi
	# In its permission dialog Enter would allow the command.
	if (( opencode )); then
		_apex_watch_blocked "$manager" "$sig" "$now" "$_OPENCODE_UNLOADED"
		print -r -- "the opencode of $manager has not loaded the plugin; not typing"
		return 0
	fi
	local codex=0
	_apex_watch_codex "$manager" "$pane" "$sig" "$now" || codex=$?
	(( codex == 0 )) && return 0
	# Somebody may be reading there. Nothing is recorded as nudged, so a later
	# tick does it.
	if _pane_in_mode "$pane"; then
		# As under a dialog: a draft seen before is timed afresh.
		_apex_watch_save "$manager" '{"box":"","box_since":0}' || true
		if (( codex == 2 )); then
			_apex_watch_blocked "$manager" "$sig" "$now" "$codex_why, and $_APEX_IN_MODE"
		else
			_apex_watch_blocked "$manager" "$sig" "$now" "$_APEX_IN_MODE" passing
		fi
		print -r -- "the manager's pane is in copy mode or another tmux mode; deferring"
		return 0
	fi
	if (( codex == 2 )) && ! _codex_ready "$manager" "$pane" "$now"; then
		print -r -- "$codex_why, and $manager shows no empty codex input box; not typing"
		# A draft or a running turn passes. Anything else may stay like this, and
		# _pane_refuses says what it is: none when it is gone by now.
		if [[ -z $codex_box ]] && _pane_refuses "$pane" codex; then
			_apex_watch_blocked "$manager" "$sig" "$now" "$codex_why, and $APEX_SEND_BLOCKED" \
				${codex_starting:+passing}
		fi
		return 0
	fi
	# For codex the box check above has answered this already.
	if (( codex != 2 )) && _pane_dialog_open "$pane"; then
		# A draft that sat under the dialog was not abandoned: time it afresh.
		_apex_watch_save "$manager" '{"box":"","box_since":0}' || true
		_apex_watch_blocked "$manager" "$sig" "$now" "a dialog is open there" passing
		print -r -- "manager has a dialog open; deferring"
		return 0
	fi
	# Neither now. Anything else that blocks it has its own end.
	[[ -z $(_apex_watch_state "$manager" blocked_passing) ]] || _apex_watch_unblocked "$manager"

	local box last_box box_since
	box=$(_pane_input_text "$pane" 2>/dev/null)
	last_box=$(_apex_watch_state "$manager" box)
	box_since=$(_apex_watch_state "$manager" box_since); [[ -z $box_since ]] && box_since=0

	if [[ -n $box ]]; then
		if [[ $box != $last_box ]]; then
			# Every early return below must survive its own save failing, and
			# "defer" is the safe direction: a tick that cannot remember what it
			# saw must not conclude the box is stale and clear it.
			_apex_watch_save "$manager" \
				"$(jq -nc --arg b "$box" --argjson t "$now" '{box:$b, box_since:$t}')" \
				|| print -u2 -- "watch: could not record input-box state; deferring"
			print -r -- "manager input box busy; deferring"
			return 0
		fi
		# A missing box_since means the state file could not be read. Treat it
		# as "first seen now" rather than epoch 0, so an unreadable state file
		# defers instead of expiring the grace window instantly.
		if [[ -z $box_since || $box_since == 0 ]]; then
			_apex_watch_save "$manager" \
				"$(jq -nc --arg b "$box" --argjson t "$now" '{box:$b, box_since:$t}')" || true
			print -r -- "manager input box busy; deferring"
			return 0
		fi
		# The grace window is really asking "is a human present at this box?",
		# and a plain timer is only a proxy for it. Recent input from a client
		# looking at this pane pushes the clock forward, so someone pausing
		# mid-draft keeps their draft — but only up to a hard cap measured from
		# when the box was first seen, so the window closes on schedule whatever
		# the activity signal says. Without that cap "ghost text delays delivery,
		# it never blocks it" would hold only while the human eventually stops.
		local since=$(( now - box_since )) act
		act=$(_apex_client_activity "$manager" "$pane")
		if [[ -n $act ]] && (( now - act < since )); then
			since=$(( now - act ))
			local cap=$(( 2 * APEX_WATCH_BOX_GRACE ))
			(( now - box_since >= cap )) && since=$(( now - box_since ))
		fi
		if (( since < APEX_WATCH_BOX_GRACE )); then
			print -r -- "manager input box in use ${since}s ago; deferring"
			return 0
		fi
		# Quiet past the grace window: ghost text or an abandoned draft.
		# _send_to_pane clears it, and says what it cleared on stderr and in
		# the event log.
	else
		[[ -n $last_box ]] && _apex_watch_save "$manager" '{"box":"","box_since":0}'
	fi

	local last_sig last_nudge
	last_sig=$(_apex_watch_state "$manager" sig)
	last_nudge=$(_apex_watch_state "$manager" nudged_at)
	if [[ $sig == $last_sig ]]; then
		# An unreadable nudged_at cannot be read as "nudged at the epoch" —
		# that makes the debounce silently stop debouncing, which at a 1s
		# cadence is a nudge per second. Same fingerprint and no usable
		# timestamp means we have already sent this one: hold.
		if [[ -z $last_nudge || $last_nudge == 0 ]]; then
			print -u2 -- "watch: no readable nudge timestamp; holding to avoid duplicates"
			return 0
		fi
		(( now - last_nudge < APEX_WATCH_RENUDGE )) && return 0
	fi

	# The nudge announces events that the prompt hook attaches, and it attaches
	# none that it cannot mark delivered (issue #121).
	if ! _apex_pending_markable "$manager"; then
		_apex_watch_save "$manager" "$(jq -nc --arg s "$sig" --argjson t "$now" '{sig:$s, nudged_at:$t}')" || true
		_apex_watch_blocked "$manager" "$sig" "$now" "they cannot be marked delivered"
		print -r -- "events for $manager cannot be marked delivered; not typing"
		return 0
	fi

	# Asked again, so that as little as possible can change before the keys go out.
	(( codex == 2 )) && ! _codex_ready "$manager" "$pane" "$now" && return 0

	# Saved first: a nudge that cannot be recorded would be typed on every tick.
	if ! _apex_watch_save "$manager" "$(jq -nc --arg s "$sig" --argjson t "$now" \
		'{sig:$s, nudged_at:$t, box:"", box_since:0}')"; then
		print -u2 -- "watch: could not record the nudge; not typing"
		return 0
	fi

	local rc=0
	local agent
	agent=$(jq -r '.agent // empty' "$(apex_file "$manager")" 2>/dev/null) || agent=""
	_send_to_pane "$pane" "$_APEX_NUDGE" "$agent" || rc=$?

	apex_event "$manager" "$(jq -nc --arg s "$sig" --argjson rc "$rc" \
		--arg cleared "${APEX_SEND_CLEARED:-}" \
		'{event:"watch-nudge", pending:$s, rc:$rc}
		 + (if $cleared != "" then {cleared_input:$cleared} else {} end)')"

	(( rc == 0 )) && _apex_watch_unblocked "$manager"
	case $rc in
		0) print -r -- "nudged $manager for: $sig" ;;
		2) print -r -- "nudged $manager for: $sig (typed but not confirmed submitted)" ;;
		*) print -r -- "nudge to $manager failed (rc=$rc)" ;;
	esac
}

# ── code reload (issue #84) ──────────────────────────────────────────
#
# The daemon sources this script once and would otherwise run those function
# definitions until it dies, so a merge + `git pull` never reached a live
# watcher (`relink` only restarts a *dead* one). Two ways to fix it: have
# `_apex_watch_start` replace a live watcher whose code differs, or have the
# daemon notice and re-exec itself. The second is used because it needs no
# outside caller (nothing has to run `relink` after a pull), and `exec` keeps
# the pid, so the pidfile is accurate by construction — no kill/start window in
# which a second watcher can appear.
#
# "Changed" is a stamp of mtime+size+inode over the script and its lib/ files,
# read with the zstat builtin: one glob and no fork per tick. Inode matters
# because `git pull` replaces files, and size because mtime has 1s granularity.
# shortcut: a lib file sourced from outside lib/ or lib/agents/ is not watched,
# add its glob here if one appears.
_apex_code_stamp() {
	zmodload -F zsh/stat b:zstat 2>/dev/null || return 1
	local -a files=("$SELF" "$SCRIPTS"/lib/*.sh(N) "$SCRIPTS"/lib/agents/*.sh(N)) m s i
	# zstat takes one +element per call.
	zstat -A m +mtime -- $files 2>/dev/null && zstat -A s +size -- $files 2>/dev/null \
		&& zstat -A i +inode -- $files 2>/dev/null || return 1
	REPLY="${(j:.:)m}-${(j:.:)s}-${(j:.:)i}"
}

# _apex_watch_stale <manager> — is the running watcher's code older than the
# scripts on disk? A watcher that predates this feature recorded no stamp and
# can never reload on its own, so it counts as stale too.
_apex_watch_stale() {
	# Stamp the files the daemon loaded (it records its own path), not the
	# caller's: `doctor` often runs from a worktree, whose inodes never match.
	local SELF SCRIPTS
	SELF=$(_apex_watch_state "$1" code_self)
	[[ -n $SELF ]] || return 0
	SCRIPTS=${SELF:h}
	_apex_code_stamp || return 1
	[[ $(_apex_watch_state "$1" code_stamp) != "$REPLY" ]]
}

# _apex_watch_reload <manager> — called each tick: re-exec when the code on
# disk changed. Returns normally (keeping the old code running) when the new
# code does not parse, because an exec into a syntax error would kill the one
# process that delivers pings, silently. That is logged as watch-degraded and
# kept in the state file for `doctor`; the same stamp is not re-checked, so a
# broken file costs one `zsh -n` pass, not one per tick.
typeset -g _APEX_WATCH_STAMP="" _APEX_WATCH_REFUSED=""
_apex_watch_reload() {
	local manager="$1" f err
	_apex_code_stamp || return 0
	[[ $REPLY == $_APEX_WATCH_STAMP || $REPLY == $_APEX_WATCH_REFUSED ]] && return 0
	for f in "$SELF" "$SCRIPTS"/lib/*.sh(N) "$SCRIPTS"/lib/agents/*.sh(N); do
		err=$(zsh -n "$f" 2>&1) && continue
		_APEX_WATCH_REFUSED=$REPLY
		apex_event "$manager" "$(jq -nc --arg r "reload refused: ${f:t} does not parse; still running the old code" \
			'{event:"watch-degraded", reason:$r}')"
		_apex_watch_save "$manager" "$(jq -nc --arg e "${f:t}: ${err%%$'\n'*}" '{reload_error:$e}')"
		return 0
	done
	apex_event "$manager" '{"event":"watch-reload"}'
	trap - EXIT   # the successor owns the pidfile (same pid) now
	exec env APEX_WATCH_REEXEC=1 \
		APEX_WATCH_INTERVAL="$APEX_WATCH_INTERVAL" \
		APEX_WATCH_BOX_GRACE="$APEX_WATCH_BOX_GRACE" \
		APEX_WATCH_RENUDGE="$APEX_WATCH_RENUDGE" \
		APEX_POLITE_STALE="$APEX_POLITE_STALE" \
		zsh "$SELF" watch --daemon "$manager"   # via zsh: needs no exec bit, which an editor's rename can drop
}

# _apex_watch_running <manager> — pid of a live watcher, or nothing.
#
# `kill -0` alone is not enough. The pidfile lives under $XDG_CACHE_HOME and
# survives reboots, after which the pid has very likely been reassigned — and
# then `kill -0` says "running", which both stops `init` from starting a real
# poller (while `doctor` cheerfully reports a healthy one) and points
# `watch --stop` at somebody else's process. So check the command line too, and
# treat a mismatch as not-running, unlinking the stale pidfile on the way out.
_apex_watch_running() {
	local f pid cmd
	f=$(_apex_watch_pidfile "$1")
	[[ -f $f ]] || return 1
	pid=$(cat "$f" 2>/dev/null)
	if [[ ! $pid =~ '^[0-9]+$' ]] || ! kill -0 "$pid" 2>/dev/null; then
		rm -f "$f"
		return 1
	fi
	cmd=$(ps -o command= -p "$pid" 2>/dev/null)
	if [[ $cmd != *tmux-apex* ]]; then
		rm -f "$f"
		return 1
	fi
	print -r -- "$pid"
}

# _apex_watch_start <manager> — idempotent; launches the daemon detached from
# the caller via the tmux server, the same way the status-bar refreshers are
# started. A hook process or an agent turn is far too short-lived to parent
# it, and run-shell -b outlives both.
_apex_watch_start() {
	local manager="$1"
	_apex_watch_running "$manager" >/dev/null && return 0
	# run-shell executes in the *tmux server's* environment, not the caller's,
	# so the knobs have to travel on the command line or the daemon silently
	# ignores every one of them and the documented tunables are inert.
	tmux run-shell -b "$(delta_quiet "$(_apex_watch_logfile "$manager")" watch "$(delta_tmux_literal \
"APEX_WATCH_INTERVAL=${(q)APEX_WATCH_INTERVAL} \
APEX_WATCH_BOX_GRACE=${(q)APEX_WATCH_BOX_GRACE} \
APEX_WATCH_RENUDGE=${(q)APEX_WATCH_RENUDGE} \
APEX_POLITE_STALE=${(q)APEX_POLITE_STALE} \
${(q-)SELF} watch --daemon ${(q-)manager}")")" 2>/dev/null
}

# _apex_quiet <manager> <label> <command> — delta_quiet for the apex timers.
# The command names sessions, so none of it is a format.
# Its words are quoted with (q-): (q) can give $'…', which sh does not know.
_apex_quiet() { delta_quiet "$(apex_dir "$1")/run-shell.log" "$2" "$(delta_tmux_literal "$3")"; }

# What the watcher printed when it started or stopped: tmux has nowhere to show
# it (see lib/run-shell.sh), so `watch --status` and `doctor` quote its end.
_apex_watch_logfile() { printf '%s/watch.log' "$(apex_dir "$1")"; }

_apex_watch_log_tail() {
	local f line
	f=$(_apex_watch_logfile "$1")
	[[ -s $f ]] || return 0
	print -r -- "  Last lines of $f:"
	for line in ${(f)"$(tail -n 3 "$f")"}; do print -r -- "    $line"; done
}

# _apex_watch_reload_note <manager> — why a stale watcher has not reloaded, if known.
_apex_watch_reload_note() {
	local e
	e=$(_apex_watch_state "$1" reload_error)
	if [[ -n $e ]]; then
		print -r -- " (reload refused, still on the old code: $e — a watch-degraded event was logged)"
	else
		print -r -- " (it reloads within a tick or two; one started before reloads existed never will — '${SELF} watch --stop' then '${SELF} watch')"
	fi
}

_apex_watch_stop() {
	local manager="$1" pid
	pid=$(_apex_watch_running "$manager") || { rm -f "$(_apex_watch_pidfile "$manager")"; return 1; }
	kill "$pid" 2>/dev/null
	rm -f "$(_apex_watch_pidfile "$manager")"
	return 0
}

_cmd_watch() {
	local mode=start manager="" a
	for a in "$@"; do
		case "$a" in
			--start)  mode=start ;;
			--once)   mode=once ;;
			--stop)   mode=stop ;;
			--status) mode=status ;;
			--daemon) mode=daemon ;;
			-*)       _die "watch: unknown option '$a'" ;;
			*)        manager="$a" ;;
		esac
	done

	if [[ -z $manager ]]; then
		manager=$(_require_manager) || exit 1
	else
		# An explicitly named session is validated like every other command's
		# target (cf. `stop`). Without this, `watch typo` happily creates
		# $APEX_ROOT/typo/members/ and spins up a loop that immediately breaks.
		[[ $(_sopt "$manager" @apex_role) == manager ]] \
			|| _die "watch: session '$manager' is not an apex manager"
	fi
	APEX_SESSION="$manager"

	local pid
	case $mode in
		status)
			if pid=$(_apex_watch_running "$manager"); then
			# The knobs the *daemon* was started with, not this process's
			# defaults — they are different values read in different shells,
			# and the daemon's are the ones actually in force.
				local iv gr rn
				iv=$(_apex_watch_state "$manager" interval);  [[ -z $iv ]] && iv='?'
				gr=$(_apex_watch_state "$manager" box_grace); [[ -z $gr ]] && gr='?'
				rn=$(_apex_watch_state "$manager" renudge);   [[ -z $rn ]] && rn='?'
				print -r -- "watch: running (pid $pid) for $manager"
				print "  interval=${iv}s box-grace=${gr}s re-nudge=${rn}s"
				_apex_watch_stale "$manager" && print "  code: STALE — older than the scripts on disk$(_apex_watch_reload_note "$manager")"
			else
				print -r -- "watch: not running for $manager"
				_apex_watch_log_tail "$manager"
				return 1
			fi
			return 0 ;;
		stop)
			if _apex_watch_stop "$manager"; then
				print -r -- "watch: stopped for $manager"
			else
				print -r -- "watch: was not running for $manager"
			fi
			return 0 ;;
		once)
			_apex_watch_check_knobs
			_apex_watch_tick "$manager"
			return 0 ;;
		start)
			# The default has to return. `watch` is something an agent runs in a
			# tool call, and a blocking loop there hangs the manager's own turn
			# until the harness times out — the one session in the system that
			# must stay responsive. A human typing it loses their terminal to a
			# process that prints nothing. So the default hands off to the tmux
			# server and reports; `--daemon` is the loop itself.
			_apex_watch_check_knobs
			if pid=$(_apex_watch_running "$manager"); then
				print -r -- "watch: already running (pid $pid) for $manager"
				return 0
			fi
			_apex_watch_start "$manager"
			local i
			for i in 1 2 3 4 5 6 7 8 9 10; do
				sleep 0.1
				pid=$(_apex_watch_running "$manager") && break
			done
			if [[ -n $pid ]]; then
				print -r -- "watch: started (pid $pid, interval ${APEX_WATCH_INTERVAL}s) for $manager"
			else
				print -ru2 -- "watch: could not start a poller for $manager"
				_apex_watch_log_tail "$manager" >&2
				return 1
			fi
			return 0 ;;
	esac

	# --daemon: the loop. One per manager.
	_apex_watch_check_knobs
	apex_init_dirs "$manager"
	local pidfile
	pidfile=$(_apex_watch_pidfile "$manager")

	# Claim the pidfile with noclobber rather than checking-then-writing: two
	# concurrent starts both pass a prior `_apex_watch_running` check, and the
	# second `>` would overwrite the first daemon's pid, orphaning a loop with
	# nothing left able to stop it. An existing file whose pid is dead or not
	# ours is stale — `_apex_watch_running` unlinks those — so retry once.
	local claimed=false
	local i
	# After a reload we are the same pid as the process that claimed it, so the
	# noclobber claim below would find our own file and report "already
	# running". Take it over only if it is still ours (or gone); a pidfile
	# naming somebody else means we were replaced meanwhile, so step aside.
	local reexec=${APEX_WATCH_REEXEC:-}
	unset APEX_WATCH_REEXEC   # a marker for this start only, not for our children
	if [[ -n $reexec ]]; then
		[[ ! -s $pidfile || $(cat "$pidfile" 2>/dev/null) == $$ ]] || return 0
		printf '%d\n' "$$" > "$pidfile" && claimed=true
	fi
	for i in 1 2; do
		$claimed && break
		if ( set -o noclobber; printf '%d\n' "$$" > "$pidfile" ) 2>/dev/null; then
			claimed=true
			break
		fi
		if pid=$(_apex_watch_running "$manager"); then
			print -r -- "watch: already running (pid $pid) for $manager"
			return 0
		fi
	done
	if ! $claimed; then
		print -u2 "watch: could not claim $pidfile"
		return 1
	fi

	# Only remove the pidfile if it is still ours; a successor that claimed it
	# after us must not be unlinked on our way out.
	# The line says in the log that this one ended in an orderly way. The pidfile
	# may be gone by now: `watch --stop` removes it.
	trap 'trap - EXIT; if [[ $(cat "$pidfile" 2>/dev/null) == $$ ]]; then rm -f "$pidfile"; fi; print -r -- "$(date +%FT%T) watch: stopped (pid $$)"; exit 0' EXIT INT TERM

	# For the log: what comes after this line is this watcher's.
	print -r -- "$(date +%FT%T) watch: running (pid $$) for $manager"

	# The stamp is read before the state is saved, so a change landing in
	# between still differs from it and triggers a reload rather than hiding.
	_apex_code_stamp && _APEX_WATCH_STAMP=$REPLY
	_apex_watch_save "$manager" "$(jq -nc \
		--argjson i "$APEX_WATCH_INTERVAL" \
		--argjson g "$APEX_WATCH_BOX_GRACE" \
		--argjson r "$APEX_WATCH_RENUDGE" \
		--arg c "$_APEX_WATCH_STAMP" --arg s "$SELF" \
		'{interval:$i, box_grace:$g, renudge:$r, code_stamp:$c, code_self:$s, reload_error:""}')"
	# A reload is the same watcher continuing, not a new one: its event is
	# watch-reload (emitted before the exec), so `watch-start` stays once per
	# process lifetime.
	[[ -n $reexec ]] || apex_event "$manager" "$(jq -nc --argjson i "$APEX_WATCH_INTERVAL" \
		'{event:"watch-start", interval:$i}')"

	while true; do
		# A failing sleep is indistinguishable from a slept second to the loop,
		# so it would spin a core running full ticks. Retire instead.
		sleep "$APEX_WATCH_INTERVAL" || break
		# Stop when the manager goes away or steps out of apex mode, so `stop`
		# and a killed session both retire the watcher without extra plumbing.
		tmux has-session -t "$(delta_tmux_arg "=$manager")" 2>/dev/null || break
		[[ $(_sopt "$manager" @apex_role) == manager ]] || break
		_apex_watch_reload "$manager"
		_apex_watch_tick "$manager" >/dev/null 2>&1 || true
	done
	# The EXIT trap unlinks the pidfile, and only if it is still ours.
}

# ─── doctor (ping-delivery self-check) ───────────────────────────────

# The manager's pings are delivered by Claude Code hooks calling
# scripts/apex-manager-notify.sh (see `pending`). Nothing inside tmux can
# install those hooks, and a manager with none installed looks completely
# healthy — `pending` keeps returning the right answer to anyone who asks by
# hand, so the manager only ever finds out that nothing is being delivered
# when the human tells it a worker has been done for a while. That was the
# reported failure in github issue #7: no wiring at all in settings.json.
#
# So `init` checks, and says so. `doctor` runs the same check on demand.
#
# Which events matter, and why each one:
#   UserPromptSubmit  before every human message
#   SessionStart      on startup/resume, to catch up after a restart
#   PostToolBatch     mid-turn, so a long autonomous stretch still sees pings
#   Stop              end-of-turn, so a ping arriving as the manager wraps up
#                     gets one more turn instead of waiting for the human
# The first two are enough for a manager driven turn-by-turn by a human; the
# last two are what make an unattended manager notice anything.
_apex_hook_events() { print -r -- "UserPromptSubmit SessionStart PostToolBatch Stop"; }

# Event → the argument apex-manager-notify.sh must be invoked with there.
typeset -gA APEX_HOOK_VERB=(
	UserPromptSubmit prompt
	SessionStart     session-start
	PostToolBatch    post-tools
	Stop             stop
)

# _apex_plugin_hooks_active — is the tmux-delta-claude plugin installed and
# enabled? Memoized (one `claude plugin list` per process, not one per event)
# because `_apex_hook_wired` below calls this up to four times per `doctor`
# run and the subprocess costs ~150ms.
#
# Unlike the settings.json check, this is all-or-nothing: claude-plugin/hooks/
# hooks.json wires all four ping-delivery events in one file, so there is no
# partial-install state to distinguish — if the plugin is enabled, every event
# it declares is wired, by construction, and re-parsing hooks.json here would
# just be a second copy of the same fact to keep in sync.
typeset -g _APEX_PLUGIN_ACTIVE=""
_apex_plugin_hooks_active() {
	[[ $_APEX_PLUGIN_ACTIVE == 1 ]] && return 0
	[[ $_APEX_PLUGIN_ACTIVE == 0 ]] && return 1
	_APEX_PLUGIN_ACTIVE=0
	command -v claude >/dev/null 2>&1 || return 1
	command -v jq >/dev/null 2>&1 || return 1
	claude plugin list --json 2>/dev/null | jq -e '
		any(.[]; (.id // "" | startswith("tmux-delta-claude@")) and .enabled == true)
	' >/dev/null 2>&1 || return 1
	_APEX_PLUGIN_ACTIVE=1
	return 0
}

# _apex_hook_wired <event> — is apex-manager-notify.sh wired to <event>, *with
# the right argument*, via the tmux-delta-claude plugin or in any settings
# file Claude Code reads?
#
# The argument is part of what makes the wiring correct, not a detail: the
# script picks its output channel from it, and the channels aren't
# interchangeable (plain stdout only reaches the agent on UserPromptSubmit and
# SessionStart). A command wired without its verb, or with another event's
# verb, therefore delivers nothing on two of the four events — so this check
# would be worse than useless if it certified that as healthy.
#
# The settings.json scan stays after the plugin one: a settings.json this
# script's own installer wrote before this repo shipped a plugin (see issue
# #73) still counts as wired, so upgrading tmux-delta never makes a working
# install look broken mid-migration.
#
# Deliberately loose about the path (spelling varies: ~, $HOME, the ~/.tmux
# symlink, a worktree checkout) and about what follows on the command line
# (redirections, a wrapper's trailing arguments), but strict about the verb
# appearing as its own whitespace-delimited word.
_apex_hook_wired() {
	local event="$1" f
	local verb="${APEX_HOOK_VERB[$event]}"
	[[ -n $verb ]] || return 1
	_apex_plugin_hooks_active && return 0
	for f in \
		"$HOME/.claude/settings.json" \
		"$HOME/.claude/settings.local.json" \
		"${APEX_REPO:-$PWD}/.claude/settings.json" \
		"${APEX_REPO:-$PWD}/.claude/settings.local.json"
	do
		[[ -f $f ]] || continue
		jq -e --arg e "$event" --arg verb "$verb" '
			(.hooks[$e] // [])
			| map(.hooks // [])
			| flatten
			| map(.command // "")
			| any(test("apex-manager-notify[^[:space:]]*[[:space:]]+" + $verb + "([[:space:]]|$)"))
		' "$f" >/dev/null 2>&1 && return 0
	done
	return 1
}

# _apex_repo_root_hint — a stable, existing tmux-delta clone to point fix
# hints at.
#
# Not necessarily this script's own path: `doctor` often runs from a worktree
# (that is how work on this repo happens), and both hooks and the plugin
# marketplace live in global config, so a worktree path pasted into either one
# outlives the worktree and breaks silently once it is removed. Prefer a
# stable install location that actually exists (checked via the notify
# script, a proxy for "this is a real, populated clone"), and print it
# unexpanded so it stays stable.
_apex_repo_root_hint() {
	local rel="scripts/apex-manager-notify.sh" p
	for p in \
		"$HOME/.tmux/plugins/tmux-delta" \
		"${XDG_CONFIG_HOME:-$HOME/.config}/tmux/plugins/tmux-delta"
	do
		if [[ -e $p/$rel ]]; then
			print -r -- "${p/#$HOME/~}"
			return
		fi
	done
	print -r -- "${SCRIPTS:h}"
}


# _apex_ext_wired <agent> — is tmux-delta's integration for a non-Claude agent
# installed where that agent loads it? Each carries the manager's relink and
# ping delivery as well as the pill (extensions/, and codex's hooks.json).
_apex_ext_wired() {
	local root="${SCRIPTS:h}" f
	case "$1" in
		pi)       f="$HOME/.pi/agent/extensions/tmux-status.ts"
		          [[ ${f:A} == "$root/extensions/pi/tmux-status.ts" ]] ;;
		opencode) f="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/plugins/tmux-delta"
		          [[ ${f:A} == "$root/extensions/opencode" ]] ;;
		codex)    jq -e '[.hooks.UserPromptSubmit[]?.hooks[]?.command]
		                 | any(test("apex-manager-notify\\.sh prompt"))' \
		              "$HOME/.codex/hooks.json" >/dev/null 2>&1 ;;
		*)        return 1 ;;
	esac
}

# _opencode_too_old — prints the version of an installed opencode that tmux-delta's
# plugin is not for; fails for any other.
_opencode_too_old() {
	local -a match mbegin mend
	local MATCH MBEGIN MEND
	[[ $(opencode --version 2>/dev/null </dev/null) =~ '([0-9]+)\.[0-9.]+' ]] && (( match[1] < 2 )) || return 1
	print -r -- "$MATCH"
}

# _opencode_plugin_report — whether opencode can use the plugin. That it is linked says
# nothing about that: opencode 1.x has no such plugins, and 2.x may fail to load one.
# Only the plugin itself can tell, by what it sets on the pane it runs in. tmux does not
# name every such pane after opencode: under npx it says `npm`, so the process that the
# plugin names there counts too.
_opencode_plugin_report() {
	local v pane cmd pid role chat agent comm names='opencode(|2|.exe)'
	local -a with=() without=() idle=()
	if v=$(_opencode_too_old); then
		print -r -- "opencode plugin: opencode $v is NOT SUPPORTED, tmux-delta needs 2.x. fix: opencode upgrade"
		return
	fi
	while IFS='|' read -r pane cmd pid role chat agent; do
		if [[ $pid != <-> ]] || ! kill -0 "$pid" 2>/dev/null; then
			[[ $cmd != $~names ]] || without+=($pane)
			continue
		fi
		if [[ $cmd != $~names ]]; then
			comm=$(ps -o comm= -p "$pid" 2>/dev/null)
			[[ ${comm:t} == $~names ]] || continue
		fi
		with+=($pane)
		# As in the plugin: another opencode in the manager's session is not the manager.
		[[ $role == manager && -n $agent && $agent != $pane ]] && continue
		[[ -z $role || -n $chat ]] || idle+=($pane)
	done < <(tmux list-panes -a -F '#{pane_id}|#{pane_current_command}|#{@apex_native_delivery}|#{@apex_role}|#{@opencode_session}|#{@agent_pane}' 2>/dev/null)
	# Nothing to say where there is neither the command, as under npx, nor a pane.
	(( $+commands[opencode] || ${#with} || ${#without} )) || return 0
	(( ! ${#with} )) || print -r -- "opencode plugin: loaded in ${(j:, :)with}."
	(( ! ${#idle} )) || print -r -- "opencode plugin: NO CONVERSATION in ${(j:, :)idle}, so apex messages stay unread there.
  None was opened yet, or another pane has the one it shows. fix: start or open one there."
	if (( ${#without} )); then
		print -r -- "opencode plugin: NOT LOADED in ${(j:, :)without}. Apex cannot reach an opencode without it.
  fix: $(_apex_repo_root_hint)/scripts/install-agent-hooks.sh, then restart opencode there.
  If that does not help, /plugins in opencode says why."
	elif (( ! ${#with} )) && _apex_ext_wired opencode; then
		print -r -- "opencode plugin: linked. Whether it loads can only be told while opencode runs in a tmux pane."
	elif (( ! ${#with} )); then
		print -r -- "opencode plugin: NOT linked. fix: $(_apex_repo_root_hint)/scripts/install-agent-hooks.sh"
	fi
}

# _cmd_doctor [--quiet] — report which delivery hooks are missing.
# Exits 0 when all four are wired, 1 otherwise. --quiet prints nothing when
# everything is wired, which is how `init` uses it.
_cmd_doctor() {
	local quiet=false a
	for a in "$@"; do [[ $a == --quiet ]] && quiet=true; done

	# Delivery is wired per harness, so the one to check is the agent actually
	# managing: the one running this command, or else the one init recorded.
	local mgr_agent mgr_rec
	mgr_agent=$(delta_agent_self) || mgr_agent=""
	mgr_rec=$(_resolve_manager 2>/dev/null) || mgr_rec=""
	# First, because what is missing below ends this early, and not part of what
	# --quiet leaves out, because `init` has to say it too.
	[[ -z $mgr_rec ]] || _codex_shared_warning "$mgr_rec"
	if [[ -z $mgr_agent && -n $mgr_rec ]]; then
		mgr_agent=$(jq -r '.agent // empty' "$(apex_file "$mgr_rec")" 2>/dev/null)
	fi

	local -a missing=() present=()
	local e
	local oc_line=""
	oc_line=$(_opencode_plugin_report)
	if [[ -n $mgr_agent && $mgr_agent != claude ]]; then
		local root="$(_apex_repo_root_hint)" why="" fix="" oc_pane="" oc_v
		if ! _apex_ext_wired "$mgr_agent"; then
			why="tmux-delta's ${mgr_agent} integration is not installed where ${mgr_agent} loads it."
			fix="$root/scripts/install-agent-hooks.sh (tmux-delta runs it on every
  plugin load; its log is ~/.cache/tmux-delta/install-agent-hooks.log)"
		fi
		# opencode's plugin says itself whether it runs, which beats where it is linked.
		if [[ $mgr_agent == opencode ]]; then
			[[ -z $mgr_rec ]] || oc_pane=$(_agent_pane "$mgr_rec") || oc_pane=""
			if [[ -n $oc_pane ]] && _pane_native_delivery "$oc_pane"; then
				why=""
				if ! _pane_has_chat "$oc_pane"; then
					why="In $oc_pane, $_OPENCODE_NO_CHAT."
					fix="start or open a conversation there, or run '${SELF} init' in the one that is to manage."
				fi
			elif oc_v=$(_opencode_too_old); then
				why="tmux-delta supports opencode 2.x only, and this is $oc_v."
				fix="opencode upgrade"
			elif [[ -n $oc_pane && -z $why ]]; then
				why="tmux-delta's plugin is linked, but the opencode in $oc_pane has not loaded it."
				fix="restart opencode there. If that does not help, /plugins in opencode says why."
			fi
		fi
		if [[ -z $why ]]; then
			present+=("$mgr_agent integration")
		else
			print -u2 "tmux-apex: WARNING — apex pings will not reach this ${mgr_agent} manager's context."
			print -u2 -r -- "  $why"
			print -u2 -r -- "  fix: $fix"
			print -u2 "  until then, run '${SELF} pending' by hand — it reports the same events."
			return 1
		fi
	else
		for e in ${=$(_apex_hook_events)}; do
			if _apex_hook_wired "$e"; then present+=("$e"); else missing+=("$e"); fi
		done
	fi

	# The watcher is what turns those hooks from "fires on the manager's own
	# turns" into "fires when a worker actually changes state" (issue #14).
	# Advisory only: its absence is a latency problem, not a delivery one, so
	# it does not change doctor's exit code.
	# Resolve like every other command rather than using the current session, so
	# that running doctor from a worker pane reports the *manager's* poller
	# instead of claiming there isn't one.
	local watch_line pid mgr iv
	mgr=$(_resolve_manager 2>/dev/null) || mgr=""
	if [[ -n $mgr ]] && pid=$(_apex_watch_running "$mgr" 2>/dev/null); then
		iv=$(_apex_watch_state "$mgr" interval); [[ -z $iv ]] && iv='?'
		watch_line="Fast poller: running (pid $pid, ${iv}s) for $mgr."
		_apex_watch_stale "$mgr" && watch_line+=$'\n  but its code is older than the scripts on disk'"$(_apex_watch_reload_note "$mgr")"
	else
		watch_line="Fast poller: NOT running${mgr:+ for $mgr} — the manager will only
  notice member transitions on its own turns. Start it with '${SELF} watch'
  (init does this automatically, and relink restarts it on every manager hook)."
		local tail_lines=""
		[[ -z $mgr ]] || tail_lines=$(_apex_watch_log_tail "$mgr")
		[[ -z $tail_lines ]] || watch_line+=$'\n'"$tail_lines"
	fi

	# How pings reach a Claude or codex manager's pane between its turns. Only said
	# for a known pane, and advisory like the poller: typing still delivers. Asked
	# of the manager on record, as this may be running in a member of another kind.
	local mpane mwake wpid wagent="" blocked=""
	[[ -z $mgr ]] || blocked=$(_apex_blocked_line "$mgr" "$(_agent_pane "$mgr")")
	if [[ -n $mgr ]]; then wagent=$(jq -r '.agent // empty' "$(apex_file "$mgr")" 2>/dev/null) || wagent=""; fi
	[[ -n $wagent ]] || wagent=$mgr_agent
	if [[ -n $mgr && ( -z $wagent || $wagent == (claude|codex) ) ]] && mpane=$(_agent_pane "$mgr") && [[ -n $mpane ]]; then
		mwake=$(tmux display-message -p -t "$mpane" '#{@apex_wake_mode}' 2>/dev/null) || mwake=""
		if [[ $wagent == codex ]]; then
			local qrc viewed=0 typed="Wakes: TYPED into $mpane by the poller, only while its input box is empty and no turn is running."
			qrc=$(_apex_watch_state "$mgr" queue_rc)
			if [[ -n $blocked ]]; then
				watch_line+=$'\n'"$blocked"
				_codex_manager_thread "$mgr" >/dev/null || watch_line+=" '${SELF} init', run in codex, records its conversation."
			elif ! wpid=$(_codex_manager_thread "$mgr"); then
				watch_line+=$'\n'"$typed
  No codex conversation is on record for this manager. Run '${SELF} init' in it."
			elif { _codex_viewed "$mgr" "$wpid" "$(date +%s)" || viewed=$?; (( viewed == 1 )) }; then
				watch_line+=$'\n'"Wakes: NONE. ${(C)_CODEX_CLOSED_WHY[1]}${_CODEX_CLOSED_WHY[2,-1]} ($wpid), so events will wait.
  Resume it in $mpane, or run '${SELF} init' in the one that is there now."
			elif (( viewed == 2 )); then
				watch_line+=$'\n'"Wakes: WAITING. A conversation was opened after the one that manages ($wpid), so nothing
  is delivered until it is clear which one $mpane shows. codex closes one that was left after about a
  minute, or that long after a turn still running in it has ended."
			elif [[ $(_apex_watch_state "$mgr" queue_failed_at) == <1-> ]]; then
				[[ $qrc == 127 ]] && qrc="127: no codex on the poller's PATH"
				watch_line+=$'\n'"$typed
  The last 'codex queue' call failed (exit ${qrc:-unknown}), for conversation $wpid.
  It is tried again every ${APEX_WATCH_RENUDGE}s while there is something to deliver."
			elif _codex_interrupted "$wpid"; then
				watch_line+=$'\n'"$typed
  codex was interrupted and leaves its queue alone until the next turn."
			else
				watch_line+=$'\n'"Wakes: through 'codex queue', nothing is typed into $mpane (mode ${mwake:-polite}, conversation $wpid)."
			fi
		elif _pane_native_delivery "$mpane"; then
			wpid=$(_claude_waiter "$mpane") && wpid="waiter pid $wpid" \
				|| wpid="no waiter right now; the next turn starts one"
			watch_line+=$'\n'"Wakes: in-process, nothing is typed into $mpane (mode ${mwake:-polite}, $wpid)."
		else
			watch_line+=$'\n'"Wakes: TYPED into $mpane by the poller, which can collide with a draft there.
  The background hook that replaces this is not running in that session. It is
  picked up when Claude Code restarts (needs 2.1.287 or later)."
		fi
	fi
	# codex's branch above says this itself. The poller's message sends every
	# manager here.
	[[ -z $blocked || $wagent == codex ]] || watch_line+=$'\n'"$blocked"

	# Authority is advisory here too, and for the same reason as the poller: not
	# having it is a correct state, not a broken one, so it never moves the exit
	# code. It is reported because an authority the agent cannot see is one it
	# will forget it does not have (issue #41).
	# Both the answer and the hint come off one key, and the line says which repo
	# that key is. The first cut read the answer from the manager's repo and the
	# hint from $PWD's, so run from a worker worktree with a different origin it
	# could report "granted" and "never answered for this repo" together, each
	# true of a different repo and the pair true of neither.
	local auth_line ans self akey arepo
	arepo=$(_apex_authority_repo "$mgr" 2>/dev/null) || arepo="$PWD"
	akey=$(apex_repo_key "$arepo" 2>/dev/null) || akey=""
	if [[ -n $akey ]]; then
		ans=$(apex_authority_get "$akey")
		self=$(apex_authority_get "$akey" self_review)
	else
		ans=unknown
		self=no
	fi
	auth_line="Merge authority: $(apex_authority_describe "$ans" "$self")"
	local confirmed=false rreap=unknown
	if [[ -n $akey ]]; then
		rreap=$(apex_authority_reap_state "$akey")
		apex_authority_confirmed "$akey" && confirmed=true
	fi
	auth_line+=$'\n  '"$(apex_auto_reap_describe "$rreap" "$confirmed")"
	auth_line+=$'\n  '"$(apex_confirmed_describe "$confirmed")"
	auth_line+=$'\n  for '"$arepo"$' ('"${akey:-not a git repository}"$')'
	if [[ $ans == no ]] && ! apex_authority_answered "$akey"; then
		auth_line+=$'\n  Never answered for that repo. Grant it with\n  '"'${SELF} authority --grant'"$' — apex never decides this for itself.'
	fi

	# The shipped skills: delta-apex is the manager's own, delta-review is what
	# every reviewer prompt invokes (delta_review_prompt) — without it a reviewer
	# gets a command its agent cannot expand. Advisory, like the poller: it is
	# not ping delivery. Presence, not link target: run from a worktree, the link
	# points at the main clone, and either one is the skill.
	local skill_line sk sd
	local -a skills_missing=()
	for sk in delta-apex delta-review; do
		for sd in "$HOME/.claude/skills" "$HOME/.agents/skills"; do
			[[ -f $sd/$sk/SKILL.md ]] || skills_missing+=("${sd/#$HOME/~}/$sk")
		done
	done
	if (( ${#skills_missing} == 0 )); then
		skill_line="Skills: delta-apex and delta-review linked (~/.claude/skills, ~/.agents/skills)."
	else
		skill_line="Skills: missing ${(j:, :)skills_missing} — a reviewer prompt
  names a skill its agent cannot load. fix: $(_apex_repo_root_hint)/scripts/install-agent-hooks.sh"
	fi

	if (( ${#missing} == 0 )); then
		$quiet || print "Ping delivery: all hooks wired (${(j:, :)present})."
		$quiet || print "$watch_line"
		$quiet || [[ -z $oc_line ]] || print -r -- "$oc_line"
		$quiet || print "$skill_line"
		$quiet || print "$auth_line"
		return 0
	fi

	local root="$(_apex_repo_root_hint)"
	print -u2 "tmux-apex: WARNING — apex pings will not reach this agent's context."
	print -u2 "  missing Claude Code hooks: ${(j:, :)missing}"
	(( ${#present} )) && print -u2 "  wired already            : ${(j:, :)present}"
	print -u2 "  (an entry wired without its argument counts as missing — the argument"
	print -u2 "   is what selects the output channel, and the channels differ by event)"
	print -u2 "  fix: install this repo's Claude Code plugin (see README, \"Coding-agent"
	print -u2 "  hooks\"), which wires all four events — and the activity-pill ones — at"
	print -u2 "  once:"
	print -u2 ""
	print -u2 "    $root/scripts/install-agent-hooks.sh"
	print -u2 ""
	print -u2 "  or by hand:"
	print -u2 ""
	print -u2 "    claude plugin marketplace add $root/claude-plugin"
	print -u2 "    claude plugin install tmux-delta-claude@tmux-delta"
	print -u2 ""
	print -u2 "  until then, run '${SELF} pending' by hand — it reports the same events."
	print -u2 "$watch_line"
	[[ -z $oc_line ]] || print -u2 -r -- "$oc_line"
	print -u2 "$skill_line"
	print -u2 "$auth_line"
	return 1
}

# ─── dispatch ────────────────────────────────────────────────────────

# What tmux and our own scripts run is told its pane or member, and `profiles` and
# help need neither.
case "${1:-}" in
	""|_*|profiles|help|-h|--help) ;;
	*) _codex_own_pane "$1" ;;
esac

case "${1:-}" in
	init)     shift; _cmd_init "$@" ;;
	authority) shift; _cmd_authority "$@" ;;
	doctor)   shift; _cmd_doctor "$@" ;;
	stop)     shift; _cmd_stop "$@" ;;
	relink)   shift; _cmd_relink "$@" ;;
	spawn)    shift; _cmd_spawn "$@" ;;
	send)     shift; _cmd_send "$@" ;;
	check)    shift; _cmd_check "$@" ;;
	link)     shift; _cmd_link "$@" ;;
	unlink)   shift; _cmd_unlink "$@" ;;
	pair-resume) shift; _cmd_pair_resume "$@" ;;
	verdict)  shift; _cmd_verdict "$@" ;;
	event)    shift; _cmd_event "$@" ;;
	status)   shift; _cmd_status "$@" ;;
	pending)  shift; _cmd_pending "$@" ;;
	watch)    shift; _cmd_watch "$@" ;;
	reap)     shift; _cmd_reap "$@" ;;
	recover)  shift; _cmd_recover "$@" ;;
	profiles) shift; _cmd_profiles "$@" ;;
	_settle)  shift; _cmd_settle "$@" ;;
	_pending-sig) shift; _apex_pending_sig "$@" ;;
	_pair-defer-check) shift; _cmd_pair_defer_check "$@" ;;
	_register-member) shift; _cmd_register_member "$@" ;;
	# What the popup from `init` runs.
	_confirm-popup) shift; _cmd_confirm_popup "$@" ;;
	# For the hook scripts: the pane of a codex conversation, 1 when unclear.
	_codex-pane) _codex_pane "${2:-}" && print -r -- "$codex_pane" ;;
	*)
		print "tmux-apex.sh — apex mode for tmux-delta"
		print ""
		print "  init [--force] [--merge yes|no] mark this session as the apex manager"
		print "       [--self-review yes|no]    --merge answers the merge-authority question"
		print "                                 non-interactively; with no flag init shows the"
		print "                                 repo's settings in the terminal or in a popup"
		print "                                 (without waiting), and nothing is granted until"
		print "                                 someone accepts. --self-review needs --merge yes"
		print "  authority [--grant|--revoke]   show or set what apex may do unasked in this repo"
		print "            [--self-review yes|no] (merging a reviewed PR, merging on apex's own"
		print "            [--auto-reap yes|no]  review, reaping after a merge). Every repo starts"
		print "            [--ask] [--json]     with none. Granting needs a terminal."
		print "  stop                           leave manager mode (members keep running)"
		print "  relink                         re-derive role/linkage after a session restart"
		print "  spawn --issue N [opts]         spawn a worker on a GitHub issue"
		print "  spawn --review-pr N [opts]     spawn a reviewer on a pull request"
		print "      opts: --profile NAME       named {agent,model,agent-flags} preset (see 'profiles')"
		print "            --role worker|monitor --agent claude|pi|codex|opencode"
		print "            --model M"
		print "            --agent-flags ARGV --mode autonomous|interactive --switch"
		print "                                 (--mode autonomous is refused with a permission mode"
		print "                                  that pauses for approval, e.g. acceptEdits)"
		print "  send <session> <text>          message a session's coding agent"
		print "  check [--peek] [--json] <member>  print a member's unread inbox messages,"
		print "                                 oldest first; marks them handled unless --peek"
		print "  link --worker M --reviewer M   run an automatic fix/re-review loop between two"
		print "                                 members on one PR; the manager is only pinged"
		print "                                 once it terminates"
		print "      opts: --pr N --max-rounds N (default ${APEX_PAIR_MAX_ROUNDS})"
		print "  unlink <member>                drop the pairing (both halves)"
		print "  pair-resume <member>           restart a loop that escalated as stuck"
		print "      opts: --max-rounds N       required if it stuck at the round cap"
		print "  verdict --findings N | --none  reviewer-only: record the round's outcome"
		print "                                 (the loop's termination signal) [--note TEXT]"
		print "  status [--json]                state of every member"
		print "  pending [--mark-delivered]     members not yet delivered to the manager"
		print "  watch [--status|--stop|--once] start the background poller that nudges the"
		print "                                 manager ~1s after a member goes idle/attention"
		print "                                 (returns immediately; --once runs one tick)"
		print "  reap [--yes] [--force]         clean up finished/dead members"
		print "                                 (--force also takes members with"
		print "                                  uncommitted or unpushed work)"
		print "  recover [--yes] [member ...]   restart members whose agent is gone, resuming"
		print "                                 their conversations (after a tmux crash)"
		print "                                 and nudging each resumed agent to continue"
		print "  profiles                       list available spawn profiles"
		print "  doctor                         check that ping-delivery hooks are wired"
		[[ -n ${1:-} ]] && exit 1
		;;
esac
