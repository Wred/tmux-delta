#!/usr/bin/env bash
# tmux-delta.tmux — TPM plugin entry point
#
# catppuccin/tmux is optional: if loaded (any order, any flavor), tmux-delta
# auto-detects it and matches its active palette exactly; if absent, it falls
# back to its own built-in palette (Catppuccin Mocha-equivalent by default).
#
# User options (set in tmux.conf before loading TPM):
#   @tmux_delta_picker_key       — keybind for the picker popup (default: C-g)
#   @tmux_delta_keys             — `on` binds the session/window/pane key preset (default: off)
#   @tmux_delta_key_<name>       — override (or, when empty, skip) one preset key
#   @tmux_delta_pageup           — `off` leaves PageUp to tmux (default: on)
#   @tmux_delta_modules_right    — right-side status modules (default: date+host)
#   @tmux_delta_color_*          — palette used when catppuccin is absent
#   @tmux_delta_separator_left   — left segment separator when catppuccin is absent
#   @tmux_delta_separator_right  — right segment separator when catppuccin is absent
#
# status-interval is set to 5 when it is still tmux's default (15); any other
# value is left alone.

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="${CURRENT_DIR}/scripts"

# Export for scripts that need to find siblings at runtime
tmux set-environment -g TMUX_DELTA_SCRIPTS "$SCRIPTS"
tmux set-option -g @tmux_delta_scripts "$SCRIPTS"

# Put scripts/ on PATH for new panes/sessions so tools like tmux-apex.sh can
# be invoked by name (agents follow SKILL.md instructions that assume this).
# Only new shells pick this up — existing panes keep whatever PATH they
# already inherited, so a `tmux source` alone won't retroactively fix them.
# Query tmux's own global environment (not this script's process PATH) so
# repeated reloads don't keep re-deriving from a stale value.
TMUX_GLOBAL_PATH="$(tmux show-environment -g PATH 2>/dev/null | sed -n 's/^PATH=//p')"
[[ -z "$TMUX_GLOBAL_PATH" ]] && TMUX_GLOBAL_PATH="$PATH"
case ":${TMUX_GLOBAL_PATH}:" in
  *":${SCRIPTS}:"*) ;;
  *) tmux set-environment -g PATH "${SCRIPTS}:${TMUX_GLOBAL_PATH}" ;;
esac

# ─── Hooks ───────────────────────────────────────────────────────────────────
# Refresh git, kube, and PR caches on every focus change.
# run-shell -b spawns in the background so hooks never block input.
# Nothing run-shell starts may print into a pane: see scripts/lib/run-shell.sh.
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tmux-delta"
RUN_SHELL_LOG="${CACHE_DIR}/run-shell.log"
source "${SCRIPTS}/lib/tmux-literal.sh"
source "${SCRIPTS}/lib/run-shell.sh"

# quiet <script> [args] — the run-shell command for one of scripts/. The args
# are sh, as written. In a hook it goes through delta_sh_quote once more.
quiet() {
  delta_quiet "$RUN_SHELL_LOG" "$1" "$(delta_tmux_literal "$(delta_sh_quote "${SCRIPTS}/$1")")${2:+ $2}"
}

# quiet_hook — quiet, as one argument of a hook's command.
quiet_hook() { delta_sh_quote "$(quiet "$@")"; }

hook_cmd="run-shell -b $(quiet_hook tmux-kube-status-refresh.sh); \
run-shell -b $(quiet_hook tmux-git-status-refresh.sh); \
run-shell -b $(quiet_hook tmux-pr-status-refresh.sh --current)"
tmux set-hook -g after-select-pane      "$hook_cmd"
tmux set-hook -g after-select-window    "$hook_cmd"
# Acknowledge the notification icons when the user actually switches into the
# session. --ack clears the flags and rebuilds that session's icons itself; no
# other icon refresh belongs in these hooks, both because agent state only
# changes via the agent's own hooks (which refresh their own session) and
# because a concurrent --all would race --ack and could write back the
# attention glyph it just cleared.
tmux set-hook -g client-session-changed "run-shell -b $(quiet_hook agent-icons-refresh.sh '--ack #{q:session_name}'); $hook_cmd"

# tmux's default Ctrl+click on a status pill swaps windows between sessions,
# which silently exchanges two sessions' contents. Never wanted here.
tmux unbind -n C-MouseDown1Status

# ─── Picker keybind ──────────────────────────────────────────────────────────
is_ssh="ps -o comm= -t '#{pane_tty}' | grep -iqE '^ssh$'"
picker_key=$(tmux show-option -gqv @tmux_delta_picker_key 2>/dev/null)
[[ -z "$picker_key" ]] && picker_key="C-g"
# No border; the popup background is #191828, the dark gray-blue NvChad's
# catppuccin theme gives its file tree (base46 darker_black), so the picker
# reads as a sidebar-like panel. fzf leaves its background at the default, so
# it shows through.
# Width: tmux's default 50%, capped at 140 columns so it does not sprawl on a
# wide screen (the cap takes over past a 280-column client, where 50% would
# exceed it). display-popup does not expand formats in -w, so the choice is
# made one level up with if -F.
picker_popup() { printf "display-popup -EE -B -s 'bg=#191828' -w %s -d '#{pane_current_path}' '%s/tmux-picker.sh'" "$1" "$SCRIPTS"; }
tmux bind -n "$picker_key" \
  if-shell "$is_ssh" "send-keys $picker_key" \
  "if -F '#{e|>:#{client_width},280}' \"$(picker_popup 140)\" \"$(picker_popup 50%)\""
unset -f picker_popup

# ─── Key preset and PageUp ───────────────────────────────────────────────────
# Everything bound here is recorded in @tmux_delta_keys_bound and carries the key
# note "tmux-delta", so a reload first unbinds what the previous load bound: no
# stacking, nothing left behind when the preset is turned off or a key is
# re-pointed. Only keys that still carry the note are unbound: tmux.conf runs
# before this and a binding of the user's own (or the picker's) replaces ours
# and drops the note. None of these keys has a root-table default in tmux (PageUp
# is only bound in the prefix table), so unbinding is also restoring the default.
read -ra _delta_prev <<<"$(tmux show-option -gqv @tmux_delta_keys_bound 2>/dev/null)"
for _delta_k in "${_delta_prev[@]}"; do
  [[ "$(tmux list-keys -N -T root "$_delta_k" 2>/dev/null)" == *" tmux-delta" ]] \
    && tmux unbind -n "$_delta_k"
done
_delta_bound=

# _delta_keybind <name> <default keys> <command>
# @tmux_delta_key_<name> holds space-separated tmux key names; an explicitly
# empty value skips the binding. `show-option -gqv` can't tell empty from unset,
# so `-gq` (prints `@name ""` when set, nothing when unset) decides which.
_delta_keybind() {
  local raw="$2" keys k
  if [[ -n "$(tmux show-option -gq "@tmux_delta_key_$1" 2>/dev/null)" ]]; then
    raw=$(tmux show-option -gqv "@tmux_delta_key_$1" 2>/dev/null)
  fi
  read -ra keys <<<"$raw"
  for k in "${keys[@]}"; do
    tmux bind -N tmux-delta -n "$k" if-shell "$is_ssh" "send-keys $k" "$3"
    _delta_bound="$_delta_bound $k"
  done
}

if [[ "$(tmux show-option -gqv @tmux_delta_keys 2>/dev/null)" == on ]]; then
  cwd="-c '#{pane_current_path}'"
  _delta_keybind session_prev M-y "switch-client -p"
  _delta_keybind session_next M-o "switch-client -n"
  _delta_keybind session_home M-g "new-session -A -c $(delta_sh_quote "$(delta_tmux_literal "$HOME")") -s home"
  # Ask first, unless the script can tell that the active pane's worktree has
  # nothing to lose. It is found through TMUX_DELTA_SCRIPTS and gets the pane,
  # not its path: no path has to be quoted here, for tmux or for the shell.
  # Only fixed text goes into a confirm-before or command-prompt, never a path or
  # what git says: tmux 3.4 and 3.6 loop for ever on bytes that are not whole
  # UTF-8, and every session of the server is lost.
  _delta_keybind session_kill M-d "set-option -pqu @tmux_delta_kill_dirty ; if-shell 'sh \"\$TMUX_DELTA_SCRIPTS/tmux-safe-to-kill.sh\" #{pane_id}' kill-session \"confirm-before -p '#{?@tmux_delta_kill_dirty,Uncommitted changes,Could not check for uncommitted changes}, kill session? (y/n)' kill-session\""
  # Alt+x: remove the session and, for a linked worktree, the worktree
  # and its branch, as ctrl-x does in the picker (a root repo is deleted too,
  # once it has no worktrees). The session and path travel as options, see
  # _delete_here.
  _delta_keybind session_delete M-x "set -gF @tmux_delta_here_session '#{session_name}' ; set -gF @tmux_delta_here_path '#{pane_current_path}' ; display-popup -E -B -s 'bg=#191828' -w 80% -h 60% -d '#{pane_current_path}' '$SCRIPTS/tmux-picker.sh --delete-here'"

  _delta_keybind window_new  C-y "new-window $cwd"
  _delta_keybind window_prev M-u "if -F '#{window_start_flag}' '' 'previous-window'"
  _delta_keybind window_next M-i "if -F '#{window_end_flag}' '' 'next-window'"

  _delta_keybind split_left  C-h "split-window -h -b $cwd"
  _delta_keybind split_down  C-j "split-window -v $cwd"
  _delta_keybind split_up    C-k "split-window -v -b $cwd"
  _delta_keybind split_right C-l "split-window -h $cwd"

  _delta_keybind pane_left  'M-h M-Left'  "if -F '#{pane_at_left}' '' 'select-pane -L'"
  _delta_keybind pane_down  'M-j M-Down'  "select-pane -D"
  _delta_keybind pane_up    'M-k M-Up'    "select-pane -U"
  _delta_keybind pane_right 'M-l M-Right' "if -F '#{pane_at_right}' '' 'select-pane -R'"

  _delta_keybind swap_left  M-H "swap-pane -s '{left-of}'"
  _delta_keybind swap_down  M-J "swap-pane -s '{down-of}'"
  _delta_keybind swap_up    M-K "swap-pane -s '{up-of}'"
  _delta_keybind swap_right M-L "swap-pane -s '{right-of}'"

  # Move the neighbour pane next to this one on the other axis (flips the split).
  _delta_keybind move_left  M-C-h "move-pane -v -s '{left-of}'"
  _delta_keybind move_down  M-C-j "move-pane -h -s '{down-of}'"
  _delta_keybind move_up    M-C-k "move-pane -h -s '{up-of}'"
  _delta_keybind move_right M-C-l "move-pane -v -s '{right-of}'"

  _delta_keybind even_width M-m "select-layout even-horizontal"
  # What tmux-delta is, every key and how to run apex mode (scripts/tmux-help.sh).
  # Same width rules as the picker: 50%, capped at 140 columns.
  help_popup() { printf "display-popup -E -B -s 'bg=#191828' -w %s -h 90%% '%s/tmux-help.sh'" "$1" "$SCRIPTS"; }
  _delta_keybind help M-/ "if -F '#{e|>:#{client_width},280}' \"$(help_popup 140)\" \"$(help_popup 50%)\""
  unset -f help_popup
  unset cwd
fi

# PageUp: full-screen apps (anything on the alternate screen: less, man, top,
# k9s, a remote tmux over ssh), vim/nvim and agent TUIs scroll their own history,
# so they get the key; a pane on the main screen enters copy mode. Agents are
# matched against the live value of @tmux_delta_apex_agent_cmds, so editing it
# needs no reload; that list covers agents that draw inline. A PageUp binding
# the user already made is left alone.
if [[ "$(tmux show-option -gqv @tmux_delta_pageup 2>/dev/null)" != off ]] \
    && ! tmux list-keys -T root PageUp >/dev/null 2>&1; then
  tmux bind -N tmux-delta -n PageUp if-shell -F \
    '#{||:#{alternate_on},#{||:#{m/r:^g?(view|n?vim?x?)(diff)?$,#{pane_current_command}},#{m:* #{pane_current_command} *, #{@tmux_delta_apex_agent_cmds} }}}' \
    "send-keys PageUp" "copy-mode -u"
  _delta_bound="$_delta_bound PageUp"
fi
tmux set-option -g @tmux_delta_keys_bound "${_delta_bound# }"
unset _delta_prev _delta_k _delta_bound

# ─── Internal color palette (fallback when catppuccin/tmux is absent) ────────
# Each option below is user-overridable and defaults to Catppuccin Mocha, so
# existing catppuccin users see no visual change. When catppuccin/tmux IS
# loaded, the format strings below defer to its @thm_*/@catppuccin_* tokens
# instead (see resolve() below) — resolved dynamically at render time so it
# stays correct regardless of load order or later @catppuccin_flavor changes.
for _delta_default in \
    green:'#a6e3a1' crust:'#11111b' fg:'#cdd6f4' surface_0:'#313244' \
    mauve:'#cba6f7' peach:'#fab387' pink:'#f5c2e7' \
    pr_green:'#a6e3a1' pr_red:'#f38ba8' pr_peach:'#fab387' \
    pr_muted:'#6c7086' pr_sky:'#89dceb' pr_lavender:'#b4befe' \
    agent_idle:'#cdd6f4' agent_active:'#cba6f7' \
    agent_selected:'#11111b'; do
  _delta_key="${_delta_default%%:*}"
  _delta_val="${_delta_default#*:}"
  _delta_existing=$(tmux show-option -gqv "@tmux_delta_color_${_delta_key}" 2>/dev/null)
  [[ -z "$_delta_existing" ]] && tmux set-option -g "@tmux_delta_color_${_delta_key}" "$_delta_val"
done
unset _delta_default _delta_key _delta_val _delta_existing

# Apex mode (see scripts/tmux-apex.sh).
#   _icon       glyph marking the manager session's pill
#   _agent_cmds pane commands tmux-apex.sh will deliver send-keys messages to
# Most agent icons drawn in one pill before the rest collapse into "+N".
_delta_existing=$(tmux show-option -gqv @tmux_delta_agent_icons_max 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -g @tmux_delta_agent_icons_max 4

_delta_existing=$(tmux show-option -gqv @tmux_delta_apex_icon 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -g @tmux_delta_apex_icon '󱇖'
# Material Design ships no outline variant of md-strategy, so the selected
# pill reuses the filled marker; override this if you pick an icon that has one.
_delta_existing=$(tmux show-option -gqv @tmux_delta_apex_icon_outline 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -gF @tmux_delta_apex_icon_outline '#{@tmux_delta_apex_icon}'
_delta_existing=$(tmux show-option -gqv @tmux_delta_apex_agent_cmds 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -g @tmux_delta_apex_agent_cmds 'node bun claude codex gemini pi opencode'
unset _delta_existing

_delta_existing=$(tmux show-option -gqv @tmux_delta_separator_left 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -g @tmux_delta_separator_left ''
_delta_existing=$(tmux show-option -gqv @tmux_delta_separator_right 2>/dev/null)
[[ -z "$_delta_existing" ]] && tmux set-option -g @tmux_delta_separator_right ''
unset _delta_existing

# When catppuccin IS present, snapshot its active flavor's colors into the PR
# status daemon's palette so tmux-pr-status-refresh.sh (a standalone script,
# outside tmux's format-string engine) matches it too. Known limitation:
# changing @catppuccin_flavor without reloading tmux-delta won't repaint the
# PR icon colors until the next reload.
if [[ -n "$(tmux show-option -gqv @catppuccin_flavor 2>/dev/null)" ]]; then
  for _delta_pr_pair in green:pr_green red:pr_red peach:pr_peach \
      overlay0:pr_muted sky:pr_sky lavender:pr_lavender \
      fg:agent_idle mauve:agent_active \
      crust:agent_selected; do
    _delta_thm="${_delta_pr_pair%%:*}"
    _delta_dst="${_delta_pr_pair##*:}"
    _delta_val=$(tmux show-option -gqv "@thm_${_delta_thm}" 2>/dev/null)
    [[ -n "$_delta_val" ]] && tmux set-option -g "@tmux_delta_color_${_delta_dst}" "$_delta_val"
  done
  unset _delta_pr_pair _delta_thm _delta_dst _delta_val
fi

# resolve <name> — emits a tmux format-string ternary that prefers catppuccin's
# @thm_<name> when catppuccin is loaded, else falls back to
# @tmux_delta_color_<name>.
resolve() { printf '#{?#{@catppuccin_flavor},#{@thm_%s},#{@tmux_delta_color_%s}}' "$1" "$1"; }
resolve_sep_left()  { printf '#{?#{@catppuccin_flavor},#{@catppuccin_status_left_separator},#{@tmux_delta_separator_left}}'; }
resolve_sep_right() { printf '#{?#{@catppuccin_flavor},#{@catppuccin_status_right_separator},#{@tmux_delta_separator_right}}'; }

C_GREEN=$(resolve green); C_CRUST=$(resolve crust); C_FG=$(resolve fg)
C_SURFACE0=$(resolve surface_0); C_MAUVE=$(resolve mauve)
C_PEACH=$(resolve peach); C_PINK=$(resolve pink)
SEP_L=$(resolve_sep_left); SEP_R=$(resolve_sep_right)

# ─── Catppuccin kube module override ─────────────────────────────────────────
# Reads direnv-aware cache populated by tmux-kube-status-refresh.sh instead of
# tmux-kubectx's #{kubectx_*} tokens — this is what makes per-directory
# direnv KUBECONFIG overrides work correctly. Only meaningful when catppuccin
# (which owns @catppuccin_kube_text) is loaded; inert otherwise.
tmux set-option -gF @catppuccin_kube_text \
  "#{?#{@catppuccin_flavor}, #{l:#[fg=#{@catppuccin_kube_context_color}]#{@kube_context_cache}#[fg=default]:#[fg=#{@catppuccin_kube_namespace_color}]#{@kube_namespace_cache}},}"

# ─── Catppuccin git branch module ────────────────────────────────────────────
# Icon (#{@git_icon_cache}) is set dynamically based on the remote hostname;
# branch (#{@git_branch_cache}) is the current branch. Both populated by
# tmux-git-status-refresh.sh.
tmux set-option -gF  @catppuccin_status_git "#[fg=${C_GREEN}]#[bg=default]${SEP_L}#[fg=${C_CRUST},bg=${C_GREEN}]"
tmux set-option -ag  @catppuccin_status_git '#{@git_icon_cache} '
tmux set-option -agF @catppuccin_status_git "#[fg=${C_FG},bg=${C_SURFACE0}] "
tmux set-option -ag  @catppuccin_status_git '#{@git_branch_cache}'
tmux set-option -agF @catppuccin_status_git "#[fg=${C_SURFACE0}]#[bg=default]${SEP_R}"

# ─── Catppuccin repo name module ─────────────────────────────────────────────
# Displays the main worktree name (repo root folder), hidden when not in a git
# repo. Populated by tmux-git-status-refresh.sh into @git_repo_cache.
tmux set-option -gF  @catppuccin_status_repo "#[fg=${C_GREEN}]#[bg=default]${SEP_L}#[fg=${C_CRUST},bg=${C_GREEN}]"
tmux set-option -ag  @catppuccin_status_repo '#{@git_icon_cache} '
tmux set-option -agF @catppuccin_status_repo "#[fg=${C_FG},bg=${C_SURFACE0}] "
tmux set-option -ag  @catppuccin_status_repo '#{@git_repo_cache}'
tmux set-option -agF @catppuccin_status_repo "#[fg=${C_SURFACE0}]#[bg=default]${SEP_R}"

# ─── Catppuccin PR number module ─────────────────────────────────────────────
# Shown only when the current branch has an open PR. Populated by
# tmux-git-status-refresh.sh into @git_pr_number_cache.
tmux set-option -gF  @catppuccin_status_pr_number "#[fg=${C_GREEN}]#[bg=default]${SEP_L}#[fg=${C_CRUST},bg=${C_GREEN}]"
tmux set-option -ag  @catppuccin_status_pr_number '# '
tmux set-option -agF @catppuccin_status_pr_number "#[fg=${C_FG},bg=${C_SURFACE0}] "
tmux set-option -ag  @catppuccin_status_pr_number '#{@git_pr_number_cache}'
tmux set-option -agF @catppuccin_status_pr_number "#[fg=${C_SURFACE0}]#[bg=default]${SEP_R}"

# ─── Catppuccin PR author module ─────────────────────────────────────────────
# Shown only when the current branch has an open PR. Populated by
# tmux-git-status-refresh.sh into @git_pr_author_cache.
tmux set-option -gF  @catppuccin_status_pr_author "#[fg=${C_GREEN}]#[bg=default]${SEP_L}#[fg=${C_CRUST},bg=${C_GREEN}]"
tmux set-option -ag  @catppuccin_status_pr_author '󰀄 '
tmux set-option -agF @catppuccin_status_pr_author "#[fg=${C_FG},bg=${C_SURFACE0}] "
tmux set-option -ag  @catppuccin_status_pr_author '#{@git_pr_author_cache}'
tmux set-option -agF @catppuccin_status_pr_author "#[fg=${C_SURFACE0}]#[bg=default]${SEP_R}"

# ─── Catppuccin PR title / branch module ─────────────────────────────────────
# Shows the current branch's open PR title, falling back to the raw branch
# name when there's no PR. Populated by tmux-git-status-refresh.sh into
# @git_pr_title_cache.
tmux set-option -gF  @catppuccin_status_pr_title "#[fg=${C_GREEN}]#[bg=default]${SEP_L}#[fg=${C_CRUST},bg=${C_GREEN}]"
tmux set-option -ag  @catppuccin_status_pr_title '󰘬 '
tmux set-option -agF @catppuccin_status_pr_title "#[fg=${C_FG},bg=${C_SURFACE0}] "
tmux set-option -ag  @catppuccin_status_pr_title '#{@git_pr_title_cache}'
tmux set-option -agF @catppuccin_status_pr_title "#[fg=${C_SURFACE0}]#[bg=default]${SEP_R}"

# ─── Status right ────────────────────────────────────────────────────────────
# The leading #() is a polling fallback: tmux re-runs it on every
# status-interval tick, keeping caches fresh when context/branch changes
# while staying in the same pane (e.g. `git switch`, `kubectl use-context`).
modules_right=$(tmux show-option -gqv @tmux_delta_modules_right 2>/dev/null)
[[ -z "$modules_right" ]] && modules_right='#{?#{@catppuccin_flavor},#{E:@catppuccin_status_date_time} #{E:@catppuccin_status_host},#[fg=default]#{d:} #H}'

# The polling above only runs once per status-interval, and tmux's default (15 s)
# makes the branch and kube pills lag. tmux-sensible sets 5, so a machine without
# it silently got the slow default. Only replace that default: any other value is
# the user's choice. shortcut: an explicit `status-interval 15` reads as the
# default and is bumped too, upgrade when tmux can tell "set" from "default".
[[ "$(tmux show-option -gqv status-interval 2>/dev/null)" == 15 ]] && tmux set-option -g status-interval 5

tmux set-option -g status-left-length 100
tmux set-option -g status-right-length 100
tmux set-option -g status-right "#(${SCRIPTS}/tmux-kube-status-refresh.sh >/dev/null 2>&1; ${SCRIPTS}/tmux-git-status-refresh.sh >/dev/null 2>&1; echo)${modules_right}"

# ─── Dual status bar ─────────────────────────────────────────────────────────
# Top bar  (format[0]): session pills on left, right-side modules on right.
# Bottom bar (format[1]): repo pill + window list on left, kube context on right.
tmux set-option -g status 2
tmux set-option -g status-position top
# Two independent icon slots per pill: the apex marker (@apex_role == manager)
# and the per-agent icons (@agent_icons, one glyph per agent pane, built by
# scripts/agent-icons-refresh.sh). A manager session that also runs an agent
# shows both.
APEX_ICON=$(tmux show-option -gqv @tmux_delta_apex_icon 2>/dev/null)
APEX_ICON_ACTIVE=$(tmux show-option -gqv @tmux_delta_apex_icon_outline 2>/dev/null)
[[ -z "$APEX_ICON_ACTIVE" ]] && APEX_ICON_ACTIVE="$APEX_ICON"
# Attention is signalled by a per-agent icon now, not by repainting the whole
# pill peach (which could only ever express one state for a session that may
# host several agents), so the inactive pill colours are plain constants.
PILL_BG_INACTIVE="${C_SURFACE0}"
PILL_FG_INACTIVE="${C_FG}"
PILL_BG_ACTIVE="${C_MAUVE}"
# q/h, as a `#[...]` in a session's name would be a style. The label is escaped
# where it is set (delta_tmux_text).
status_fmt0="#{S/n:#[range=session|#{session_id}]#[fg=${PILL_BG_INACTIVE}]#[bg=default]${SEP_L}#[fg=${PILL_FG_INACTIVE} bg=${PILL_BG_INACTIVE}]#{?#{==:#{@session_type},folder},󰉋,#{?#{==:#{@session_type},worktree},󰘬,󰊢}} #{?#{@session_label},#{@session_label},#{q/h:session_name}}#{?#{==:#{@apex_role},manager}, #[fg=${C_PINK}]${APEX_ICON}#[fg=${PILL_FG_INACTIVE}],}#{?#{@pr_icons}, #{@pr_icons},}#{?#{@agent_icons}, #{@agent_icons}#[fg=${PILL_FG_INACTIVE}],} #[fg=${PILL_BG_INACTIVE}]#[bg=default]${SEP_R}#[fg=default bg=default]#[norange] ,#[range=session|#{session_id}]#[fg=${PILL_BG_ACTIVE}]#[bg=default]${SEP_L}#[fg=${C_CRUST} bg=${PILL_BG_ACTIVE}]#{?#{==:#{@session_type},folder},󰉋,#{?#{==:#{@session_type},worktree},󰘬,󰊢}} #{?#{@session_label},#{@session_label},#{q/h:session_name}}#{?#{==:#{@apex_role},manager}, #[fg=${C_CRUST}]${APEX_ICON_ACTIVE}#[fg=${C_CRUST}],}#{?#{@pr_icons}, #{@pr_icons},}#{?#{@agent_icons_outline}, #{@agent_icons_outline}#[fg=${C_CRUST}],} #[fg=${PILL_BG_ACTIVE}]#[bg=default]${SEP_R}#[fg=default bg=default]#[norange] }#[align=right]#{E:status-right}"
tmux set-option -g 'status-format[0]' "$status_fmt0"
tmux set-option -g 'status-format[1]' '#{?#{!=:#{@git_repo_cache},},#{E:@catppuccin_status_repo} ,}#{?#{!=:#{@git_pr_number_cache},},#{E:@catppuccin_status_pr_number} ,}#{?#{!=:#{@git_pr_author_cache},},#{E:@catppuccin_status_pr_author} ,}#{?#{!=:#{@git_pr_title_cache},},#{E:@catppuccin_status_pr_title},} #{W:#[range=window|#{window_index}]#{E:window-status-format}#[norange default] ,#[range=window|#{window_index}]#{E:window-status-current-format}#[norange default] }#[align=right]#{?#{!=:#{@kube_context_cache},},#{E:@catppuccin_status_kube},}'

# ─── Post-load style overrides ───────────────────────────────────────────────
# Must come after catppuccin/TPM to win; catppuccin sets these on load.
tmux set-option -g pane-active-border-style "fg=${C_PINK}"
tmux set-option -g status-style bg=black
[[ -n "$(tmux show-option -gqv @catppuccin_flavor 2>/dev/null)" ]] && \
  tmux set-option -gF @_ctp_status_bg 'black'

# ─── PR status background daemon ─────────────────────────────────────────────
# Refreshes all sessions every 60 s. Safe to call on every config reload —
# exits immediately if already running.
# Seed every session's agent icons once per load; from here on each session is
# refreshed by its own agent hooks and by apex member registration.
tmux run-shell -b "$(quiet agent-icons-refresh.sh --all)"

tmux run-shell -b "$(quiet tmux-pr-status-bg.sh)"

# ─── Agent hook install/repair ───────────────────────────────────────────────
# Wires Claude Code/pi/opencode/codex hooks (outside this repo, so `git clone`
# never carries them) and self-heals ones left pointing at a relocated clone
# or a stale verb. Upsert-by-marker makes it a no-op once wired, so it's safe
# to call on every load; backgrounded so a slow/missing jq never blocks
# startup. Output goes to a log: run-shell would
# show it over a pane.
#
# Sources ~/.zshrc (non-interactively) first so `command -v pi/opencode/codex`
# sees the same PATH your login shell has (pnpm/asdf/etc. bin dirs are
# typically only added there) — the tmux server's own PATH is whatever it
# inherited at server-start, not that, and detection would silently miss
# agents installed after tmux started or added via an rc-file PATH line.
# Deliberately `zsh -c`, not `-ic`: sourcing without `-i` still runs the
# PATH exports but skips zsh's own interactive-only subsystems (zle,
# job-control monitor mode, prompt/gitstatus init), which error under
# run-shell's tty-less background execution.
mkdir -p "$CACHE_DIR"
install_cmd="source ~/.zshrc >/dev/null 2>&1; $(delta_sh_quote "${SCRIPTS}/install-agent-hooks.sh")"
tmux run-shell -b "$(delta_quiet "$RUN_SHELL_LOG" install-agent-hooks.sh \
  "$(delta_tmux_literal "zsh -c $(delta_sh_quote "$install_cmd") >$(delta_sh_quote "${CACHE_DIR}/install-agent-hooks.log") 2>&1")")"
