#!/usr/bin/env bash
# tmux-pr-status-bg.sh
#
# Persistent background daemon that refreshes PR status icons for all tmux
# sessions every 60 seconds. Ensures only one instance runs at a time via a
# PID file. Started by tmux-delta.tmux after TPM loads; safe to call on every
# config reload since a live daemon causes the new attempt to exit.

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIDFILE="${HOME}/.cache/tmux-pr-status/.daemon.pid"
REFRESH="${SCRIPTS}/tmux-pr-status-refresh.sh"

LOG="${XDG_CACHE_HOME:-$HOME/.cache}/tmux-delta/run-shell.log"
source "${SCRIPTS}/lib/tmux-literal.sh"
source "${SCRIPTS}/lib/run-shell.sh"

mkdir -p "$(dirname "$PIDFILE")"

# Exit if a daemon is already running
if [[ -f "$PIDFILE" ]]; then
  old_pid=$(cat "$PIDFILE" 2>/dev/null)
  if [[ -n "$old_pid" ]] && kill -0 "$old_pid" 2>/dev/null; then
    exit 0
  fi
fi

printf '%d' "$$" > "$PIDFILE"
trap 'rm -f "$PIDFILE"' EXIT

# What this was started with stays open as long as it runs, and after a rotation
# is the old file. So the log is opened only for what may write to it.
exec >/dev/null 2>&1
trim=$(delta_log_trim "$(delta_sh_quote "$LOG")")

while true; do
  sleep 60
  # Stop if tmux server has gone away
  tmux list-sessions >/dev/null 2>&1 || exit 0
  eval "$trim"
  if true 2>/dev/null >>"$LOG"; then
    "$REFRESH" >>"$LOG" 2>/dev/null
  else
    "$REFRESH"
  fi
done
