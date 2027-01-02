#!/usr/bin/env bash
# Coding-agent activity signalling for the session pills.
#
# Wired from ~/.claude/settings.json hooks:
#   PreToolUse   -> set     (agent is doing work)
#   Notification -> notify  (agent is blocked, wants input)
#   Stop         -> clear   (agent finished its turn)
#
# and, for apex members only, to follow a permission prompt (issue #111):
#   PermissionRequest -> permission  (what is being asked)
#   PostToolBatch     -> batch       (its tool calls are all settled)
#   Interrupt         -> interrupt   (the turn ended, e.g. by declining)
#   SessionStart      -> session     (nothing from before is still open)
# PermissionRequest only observes: it is wired `async`, so that it can neither
# answer the prompt nor hold it up. Nothing here may print to a hook's stdout.
#
# State is recorded twice: pane-scoped (per agent — this is what the session
# pill's per-agent icons are built from) and session-scoped (an "any agent
# busy" aggregate, kept for the fallback path in agent-icons-refresh.sh).
#
# @agent_present         this pane hosts an agent; drives the idle robot icon
# @agent_working         mid-turn; drives the "excited" robot icon
# @agent_needs_attention blocked; drives the "confused" robot icon, cleared by
#                        the client-session-changed hook in tmux-delta.tmux
#
# When the session is an apex-mode member (see tmux-apex.sh), the same transitions
# are forwarded so the manager agent learns about them. DELTA_AGENT_EVENT, when
# the caller sets it (the pi extension), passes through to `tmux-apex.sh event`.

[ -z "$TMUX" ] && exit 0
dir=$(dirname "$(readlink -f "$0")")
. "$dir/lib/agent-session.sh"
. "$dir/lib/tmux-literal.sh"

# read_payload <payload-argument> — which conversation this is, as
# DELTA_AGENT_SESSION_ID, and what it reports, as DELTA_AGENT_EVENT. pi and
# opencode hand it over as DELTA_AGENT_SESSION_ID already. Codex's notify passes
# its payload as the last argument, and Claude Code's and codex's hooks pass theirs
# on stdin — read with a cap, because a caller that leaves stdin open and silent
# must not stall the hook. Claude Code closes it, so its payload can be read
# without one where `timeout` is missing (macOS).
payload_read=
read_payload() {
  [ -z "$payload_read" ] || return 0
  payload_read=1
  [ -z "${DELTA_AGENT_SESSION_ID:-}" ] && command -v jq >/dev/null 2>&1 || return 0
  case "${1:-}" in
    '{'*) DELTA_AGENT_SESSION_ID=$(printf '%s' "$1" \
            | jq -r '."thread-id" // .thread_id // .session_id // empty' 2>/dev/null) ;;
  esac
  reader=
  if command -v timeout >/dev/null 2>&1; then reader='timeout 1'
  elif [ -n "${CLAUDE_PLUGIN_ROOT:-}${codex_caller}" ]; then reader=command; fi
  if [ -z "${DELTA_AGENT_SESSION_ID:-}" ] && [ ! -t 0 ] && [ -n "$reader" ]; then
    { read -r DELTA_AGENT_SESSION_ID; read -r DELTA_AGENT_EVENT; } \
      < <($reader cat 2>/dev/null | jq -rf "$dir/lib/claude-event.jq" 2>/dev/null)
    export DELTA_AGENT_EVENT
  fi
  export DELTA_AGENT_SESSION_ID
}

# A codex's hooks may come with another codex's TMUX_PANE (issue #125). Then the
# conversation in the payload decides whose pane this is, and when it does not,
# nothing is written anywhere.
codex_caller=$(delta_codex_caller)
case "$codex_caller" in
  nested | sandboxed) exit 0 ;;
  shared)
    read_payload "${2:-}"
    # What the server inherited says nothing about this conversation either.
    unset CODEX_THREAD_ID CODEX_SESSION_ID
    TMUX_PANE=$("$dir/tmux-apex.sh" _codex-pane "${DELTA_AGENT_SESSION_ID:-}" 2>/dev/null) || exit 0
    export TMUX_PANE
    ;;
esac
# codex also notifies when it has thought up a title, which it does in a hidden
# conversation at the start of the first turn. That is not the end of the turn.
case "${2:-}" in
  '{'*)
    read_payload "$2"
    delta_codex_open "${DELTA_AGENT_SESSION_ID:-}"
    [ $? -eq 1 ] && exit 0
    ;;
esac
pane="$TMUX_PANE"
case "$1" in
  set | notify | clear) ;;
  permission | batch | interrupt | session)
    [ -n "$pane" ] || exit 0
    [ -n "$(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null)" ] || exit 0
    # @agent_prompt: a prompt may be on record. PostToolBatch fires all the time,
    # and without one there is nothing for it to settle.
    case "$1" in
      permission) tmux set-option -p -t "$pane" @agent_prompt 1 ;;
      batch | interrupt)
        [ -n "$(tmux show-option -p -t "$pane" -qv @agent_prompt 2>/dev/null)" ] \
          || [ -n "$(tmux show-option -p -t "$pane" -qv @agent_needs_attention 2>/dev/null)" ] || exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
session=$(tmux display-message -p '#S' 2>/dev/null) || exit 0
session=$(delta_tmux_arg "$session")

# show <set|notify|clear> — write the state to the session and the pane.
show() {
  # Session-scoped write, unconditionally, exactly as before this pane may or
  # may not be an apex member: this is what the status-bar pill reads, and
  # with more than one agent pane per session "session-level = any pane busy"
  # is a reasonable aggregate — it's the only thing keeping that indicator
  # working for apex-managed sessions at all.
  case "$1" in
    set)
      tmux set-option -t "$session" @agent_working 1
      tmux set-option -u -t "$session" @agent_needs_attention 2>/dev/null || true
      ;;
    notify)
      tmux set-option -u -t "$session" @agent_working 2>/dev/null || true
      tmux set-option -t "$session" @agent_needs_attention 1
      ;;
    clear)
      tmux set-option -u -t "$session" @agent_working 2>/dev/null || true
      tmux set-option -u -t "$session" @agent_needs_attention 2>/dev/null || true
      ;;
    *) return ;;
  esac
  tmux list-clients -F '#{client_name}' | xargs -n1 tmux refresh-client -S -t

  # Pane-scoped reporting, for every agent pane — not just apex members: the
  # session pill now draws one icon per agent pane, so a plain (non-apex) agent
  # needs its own pane state too. Forwarding to the manager stays apex-only, and
  # is still keyed off this pane's own @apex_role.
  [ -n "$pane" ] || return
  # Presence is sticky for the life of the pane: an agent that has finished its
  # turn is still an agent, and the pill shows it as idle rather than vanishing.
  tmux set-option -p -t "$pane" @agent_present 1 2>/dev/null || true
  case "$1" in
    set)
      tmux set-option -p -t "$pane" @agent_working 1
      tmux set-option -u -p -t "$pane" @agent_needs_attention 2>/dev/null || true
      ;;
    notify)
      tmux set-option -u -p -t "$pane" @agent_working 2>/dev/null || true
      tmux set-option -p -t "$pane" @agent_needs_attention 1
      ;;
    clear)
      tmux set-option -u -p -t "$pane" @agent_working 2>/dev/null || true
      tmux set-option -u -p -t "$pane" @agent_needs_attention 2>/dev/null || true
      ;;
  esac
}
show "$1"

if [ -n "$pane" ]; then
  if [ -n "$(tmux show-option -p -t "$pane" -qv @apex_role 2>/dev/null)" ]; then
    # Tell apex which conversation this member is in (lib/agent-session.sh).
    read_payload "${2:-}"
    # It prints `pill=<verb>` when the pill is to show something else, such as a
    # subagent's prompt that is still open while the main conversation goes on,
    # and `prompt=open` while one may be on record.
    out=$("$dir/tmux-apex.sh" event "$1" 2>/dev/null)
    show "$(printf '%s\n' "$out" | sed -n 's/^pill=//p')"
    case "$1:$out" in
      *prompt=open*) ;;
      batch:* | interrupt:* | session:* | clear:*) tmux set-option -u -p -t "$pane" @agent_prompt 2>/dev/null || true ;;
    esac
  fi
fi

# Rebuild the session's per-agent icon string from the pane state written above.
"$dir/agent-icons-refresh.sh" "$session" >/dev/null 2>&1 || true
