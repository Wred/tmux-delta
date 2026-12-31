#!/usr/bin/env zsh
# In-process apex delivery for Claude Code: wake the session without typing.
#
# Claude Code has no extension API that can start a turn, but a hook marked
# `asyncRewake` comes close: it runs in the background, and when it exits 2 its
# stderr is put into the conversation, waking the session if it is idle. The
# input box is not involved, so a draft in it is neither submitted nor lost,
# and an open dialog is not answered. This is that hook. It waits until apex has
# something for this pane, hands it over, and exits; the next hook starts the
# next one.
#
# Wired (claude-plugin/hooks/hooks.json) to SessionStart, UserPromptSubmit and
# Stop. All three, because a waiter is spent when it fires and any of them may
# be the next event: a wake opens a turn, which fires UserPromptSubmit, but one
# delivered mid-turn is followed only by Stop. One waiter per Claude process is
# enough, so the extra starts find the lock taken and exit.
#
# While it serves a pane it sets two pane options:
#   @apex_native_delivery  Claude's pid. Tells tmux-apex.sh to keep its
#                          keystrokes out of this pane (see its header). Claude's
#                          and not ours, so it holds between two waiters.
#   @apex_waiter           this process's pid, for `send` and `doctor`.
#
# What it delivers:
#   manager  the pending pings, by the tmux option @apex_wake_mode:
#              quiet   never; the manager's other hooks still attach them to
#                      turns that happen anyway
#              polite  (default) not while there is a draft in the input box
#              eager   at once
#   member   its inbox (`send`, pair relays), at once in every mode
#
# The draft check reads the rendered pane, so it can be wrong. It only decides
# *when* to wake: no answer it gives can touch the draft. For the same reason a
# draft that has not changed for APEX_POLITE_STALE seconds no longer holds a
# wake back, so neither a forgotten draft nor a misread screen leaves the
# manager deaf.
#
# Run it as `zsh -f`: stderr is what the model reads, and anything ~/.zshenv
# prints there would be part of the message.
#
# Exits 0 without doing anything in a session that is not part of apex.

APEX_POLITE_STALE=${APEX_POLITE_STALE:-600}
[[ $APEX_POLITE_STALE == <-> ]] || APEX_POLITE_STALE=600
# Claude Code stops waking for a background hook that "keeps exiting quickly",
# after 8 in a row. Measured on 2.1.358: exits at 0s count, at 2s they do not.
APEX_WAIT_MIN=${APEX_WAIT_MIN:-3}
[[ $APEX_WAIT_MIN == <-> ]] || APEX_WAIT_MIN=3
# Re-read state this often even when nothing on disk changed: a stale
# `attention` member is reported on time alone, not on a write.
RESCAN=30

[[ -n ${TMUX:-} && -n ${TMUX_PANE:-} ]] || exit 0

# A Claude Code without asyncRewake would run this in the foreground and hang
# the session on it, so an unknown or older version gets the typed delivery it
# always had. 2.1.287 is the first release whose changelog names the feature.
[[ ${AI_AGENT:-} =~ 'claude-code[^0-9]+([0-9]+)[^0-9]+([0-9]+)[^0-9]+([0-9]+)' ]] || exit 0
(( match[1] * 1000000 + match[2] * 1000 + match[3] >= 2001287 )) || exit 0

zmodload zsh/system zsh/zselect zsh/datetime || exit 0
zmodload -F zsh/stat b:zstat || exit 0

# The hook payload is not needed, but an unread pipe would block Claude's write
# of a long prompt for as long as this waits.
while sysread -t 1 -i 0 REPLY; do :; done 2>/dev/null
exec </dev/null
# stderr is the message channel. Keep it for that alone.
exec 3>&2 2>/dev/null

SCRIPTS="${0:A:h}"
source "$SCRIPTS/lib/apex-state.sh"
source "$SCRIPTS/lib/agent-session.sh"

# _identify — role, manager, member and wake mode of this pane; 1 when it is
# not one apex delivers to. #{@opt} resolves pane, then session, then global,
# which is the lookup each of these options wants.
_identify() {
	local out
	out=$(tmux display-message -p -t "$TMUX_PANE" \
		$'#{session_name}\t#{pane_id}\t#{@apex_role}\t#{@apex_session}\t#{@agent_pane}\t#{@apex_wake_mode}') || return 1
	local -a f=("${(@ps:\t:)out}")
	role=$f[3] member="" manager=""
	wake=${f[6]:-polite}
	[[ $wake == (quiet|eager) ]] || wake=polite
	if [[ $role == manager ]]; then
		# The role is the session's; its agent is one pane of it.
		[[ $f[5] == "$f[2]" ]] || return 1
		manager=$f[1]
	elif [[ -n $role && -n $f[4] ]]; then
		manager=$f[4] member="$f[1]:$f[2]"
	else
		return 1
	fi
}

typeset role manager member wake
# On the events that open a session or a turn, apex-manager-notify.sh is
# re-deriving the role right now, and a spawned pane may not be registered yet.
integer tries=1
[[ ${1:-} == (start|prompt) ]] && tries=5
until _identify; do
	(( --tries > 0 )) || exit 0
	zselect -t 100
done

# A Claude run by this pane's agent (`claude -p` in a tool call) inherits
# TMUX_PANE and would take the pane's messages for itself.
agent_pid=$(delta_agent_pid) || exit 0
[[ $(delta_agent_self "$agent_pid") == claude ]] || exit 0
delta_agent_self "$(ps -o ppid= -p "$agent_pid" | tr -d ' ')" >/dev/null && exit 0

# One waiter per Claude process, for as long as this process lives. Without a
# kernel lock there is no safe way to have that, so leave the pane to the
# keystroke path rather than risk two.
_apex_have_flock || exit 0
LOCKS="$APEX_ROOT/.wait"
mkdir -p "$LOCKS" || exit 0
for f in "$LOCKS"/*.lock(N); do
	kill -0 "${${f:t}%.lock}" || rm -f "$f"
done
APEX_LOCK_WAIT=0
apex_lock_acquire "$LOCKS/$agent_pid.lock" || exit 0

# Stopped by Claude on exit, or by hand: not a failure to report.
trap 'exit 0' TERM INT HUP

tmux set-option -p -t "$TMUX_PANE" @apex_native_delivery "$agent_pid"
tmux set-option -p -t "$TMUX_PANE" @apex_waiter "$$"

_retire() {
	tmux set-option -p -u -t "$TMUX_PANE" @apex_native_delivery
	tmux set-option -p -u -t "$TMUX_PANE" @apex_waiter
	exit 0
}

# _deliver_text <lead> <text> — wake the agent with <text>, and be done.
# Claude Code labels it "Stop hook blocking error from command …", which reads
# as a fault to investigate, so <lead> says what it is first.
_deliver_text() {
	print -r -u 3 -- "[tmux-delta] $1"$'\n'"$2"
	exit 2
}

# _changed <path> — has <path> been written since the last scan? True again
# every RESCAN seconds. mtimes are whole seconds, so a path written in the
# current one may be written again without showing it: scan until it is older.
typeset seen=""
integer scanned=0
_changed() {
	local -a m
	zstat -A m +mtime -- "$1" || m=(0)
	(( m[1] != 0 && m[1] >= EPOCHSECONDS - 1 )) || [[ $m[1] != "$seen" ]] \
		|| (( EPOCHSECONDS - scanned >= RESCAN )) || return 1
	seen=$m[1] scanned=EPOCHSECONDS
}

# _draft_of <capture with escapes> — the text in Claude Code's input box, or ""
# when it is empty or no box is on screen.
#
# The box is whatever sits between the last two horizontal rules:
#
#     ─── ↑ 14 more ──────────────      (the count only on a long draft)
#     ❯ first line
#       second line
#     ────────────────────────────
#       ⏵⏵ auto mode on
#
# Every line counts, not only the caret's: a long draft scrolls the caret line
# out of the box. Suggestions and the placeholder are painted dim, which is all
# that tells them from typed text.
#
# No [❯…] character classes and no $'\u…': a hook can run under LC_ALL=C, where
# the first matches single bytes and the second is an error. Literals work in
# any locale.
_draft_of() {
	setopt localoptions extendedglob
	local esc=$'\e' line plain
	local -a lines=("${(@f)1}") box=()
	integer i last=0 first=0
	for (( i = ${#lines}; i > 0; i-- )); do
		plain=${lines[i]//$esc\[[0-9;]#m/}
		[[ $plain == ───*─[[:space:]]# ]] || continue
		if (( ! last )); then last=i; else first=i; break; fi
	done
	(( first )) || return 0
	for line in "${(@)lines[first+1,last-1]}"; do
		# Colours first, so that a dim run is one run whatever its colour.
		line=${line//$esc\[[34][0-9;]#m/}
		line=${line//$esc\[([0-9;]#\;|)2(\;[0-9;]#|)m[^$esc]#/}
		line=${line//$esc\[[0-9;]#m/}
		# Claude Code puts a no-break space after the caret.
		box+=("${line//$'\xc2\xa0'/ }")
	done
	plain=${(F)box}
	plain=${plain##[[:space:]]#}
	plain=${plain#(❯|\>|\!)}
	print -r -- "${${plain##[[:space:]]#}%%[[:space:]]#}"
}

# _draft_holds — is there a draft in the box that a wake should wait for?
typeset draft=""
integer draft_since=0
_draft_holds() {
	local now
	now=$(_draft_of "$(tmux capture-pane -e -p -t "$TMUX_PANE")")
	if [[ $now != "$draft" ]]; then draft=$now draft_since=EPOCHSECONDS; fi
	[[ -n $draft ]] && (( EPOCHSECONDS - draft_since < APEX_POLITE_STALE ))
}

typeset sig=""
_manager_tick() {
	_changed "$(apex_members_dir "$manager")" \
		&& sig=$("$SCRIPTS/tmux-apex.sh" _pending-sig "$manager")
	[[ -n $sig ]] || return
	[[ $wake == quiet ]] && return
	[[ $wake == polite ]] && _draft_holds && return
	# Marks what it prints delivered. Empty when another hook got there first.
	local text
	text=$("$SCRIPTS/apex-manager-notify.sh" poll)
	sig="" seen=""
	[[ -n $text ]] && _deliver_text "Apex events for you, this session's apex manager. This is not a hook failure: review them and act, as you would on any ping." "$text"
}

_member_tick() {
	local out text
	_changed "$(apex_inbox_file "$manager" "$member")" || return
	out=$("$SCRIPTS/tmux-apex.sh" check --json "$member") || { seen=""; return }
	[[ -n $out ]] || return
	text=$(print -r -- "$out" | jq -Rr 'fromjson? | .text // empty')
	[[ -n $text ]] || return
	# The manager learns it reached the conversation, not just the inbox.
	"$SCRIPTS/tmux-apex.sh" event injected \
		"$(print -r -- "$out" | jq -Rr 'fromjson? | .line // empty' | tail -n 1)" >/dev/null
	_deliver_text "This is an apex message, not a hook failure. Treat it as if it had been typed into this pane." "$text"
}

integer n=0 started=EPOCHSECONDS
while true; do
	zselect -t 100
	kill -0 "$agent_pid" || exit 0
	(( ++n % 5 )) || _identify || _retire
	(( EPOCHSECONDS - started >= APEX_WAIT_MIN )) || continue
	if [[ -n $member ]]; then _member_tick; else _manager_tick; fi
done
