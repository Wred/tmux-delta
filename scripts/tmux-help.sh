#!/usr/bin/env bash
# tmux-help.sh — what tmux-delta is, every shortcut it binds, and how to run
# apex mode. Opened as a popup by the `help` preset key (M-/ by default); also
# fine to run in a shell: `tmux-help.sh` (paged) or `tmux-help.sh --plain`.
#
# The keys shown are the ones in force: the picker key and every preset key are
# read from tmux, so an override in tmux.conf shows up here, and an empty
# override shows as "unbound". Outside tmux the defaults are shown.

SELF="${BASH_SOURCE[0]}"

# ─── Keys ────────────────────────────────────────────────────────────────────

_opt() { tmux show-option -gqv "$1" 2>/dev/null; }

# The preset: name, default keys. Keep in step with the _delta_keybind calls in
# tmux-delta.tmux (tests/help.test.sh checks that every name there is listed).
# A case and not `declare -A`: macOS has bash 3.2, which has no associative arrays.
default_keys() {
	case $1 in
		session_prev) printf '%s' M-y ;;
		session_next) printf '%s' M-o ;;
		session_home) printf '%s' M-g ;;
		session_kill) printf '%s' M-d ;;
		session_delete) printf '%s' M-x ;;
		window_new) printf '%s' C-y ;;
		window_prev) printf '%s' M-u ;;
		window_next) printf '%s' M-i ;;
		split_left) printf '%s' C-h ;;
		split_down) printf '%s' C-j ;;
		split_up) printf '%s' C-k ;;
		split_right) printf '%s' C-l ;;
		pane_left) printf '%s' 'M-h M-Left' ;;
		pane_down) printf '%s' 'M-j M-Down' ;;
		pane_up) printf '%s' 'M-k M-Up' ;;
		pane_right) printf '%s' 'M-l M-Right' ;;
		swap_left) printf '%s' M-H ;;
		swap_down) printf '%s' M-J ;;
		swap_up) printf '%s' M-K ;;
		swap_right) printf '%s' M-L ;;
		move_left) printf '%s' M-C-h ;;
		move_down) printf '%s' M-C-j ;;
		move_up) printf '%s' M-C-k ;;
		move_right) printf '%s' M-C-l ;;
		even_width) printf '%s' M-m ;;
		help) printf '%s' M-/ ;;
	esac
}

# key <name> — the keys bound to a preset action, as `a|b`, or "unbound".
key() {
	local raw
	raw=$(default_keys "$1")
	if [[ -n $(tmux show-option -gq "@tmux_delta_key_$1" 2>/dev/null) ]]; then
		raw=$(_opt "@tmux_delta_key_$1")
	fi
	[[ -z $raw ]] && { printf 'unbound'; return; }
	printf '%s' "${raw// /|}"
}

# ─── Layout ──────────────────────────────────────────────────────────────────

if [[ -t 1 || -n ${TMUX_DELTA_HELP_COLOR:-} ]]; then
	B=$'\033[1m' D=$'\033[2m' H=$'\033[1;38;5;183m' K=$'\033[38;5;151m' R=$'\033[0m'
else
	B= D= H= K= R=
fi

h1()  { printf '\n%s%s%s\n' "$H" "$1" "$R"; }
note() { printf '%s%s%s\n' "$D" "$1" "$R"; }
# row <keys> <description>
row() { printf '  %s%-22s%s %s\n' "$K" "$1" "$R" "$2"; }
# cmd <command> [<comment>]
cmd() { printf '  %s%-52s%s %s%s%s\n' "$K" "$1" "$R" "$D" "${2:-}" "$R"; }

render() {
	local picker preset
	picker=$(_opt @tmux_delta_picker_key); picker=${picker:-C-g}
	preset=$(_opt @tmux_delta_keys)

	printf '%stmux-delta%s  %s— help%s\n' "$B" "$R" "$D" "$R"
	note "q closes · space/b page · / searches · C- is Ctrl, M- is Alt (the left Alt, on layouts with AltGr)"

	h1 "What it is"
	cat <<EOF
  A tmux plugin built around many sessions: one per git worktree, issue or
  coding agent. It gives you
    - a picker (fzf popup) over sessions, directories, worktrees, GitHub issues
      and pull requests, to jump to or create any of them in one step
    - a status bar with git, PR/CI state, kube context and a pill per session,
      with an activity indicator for the coding agent running in it
    - gwta/gwtrm: git worktree helpers that create and remove a worktree, its
      branch and its session together
    - apex mode: one agent plans the work, spawns worker agents in their own
      worktrees and tracks who is blocked and what is ready to merge
EOF

	h1 "Picker  ($picker)"
	row "$picker" "open the picker"
	row "ctrl-h / ctrl-l" "previous / next tab"
	row "ctrl-s" "Sessions tab"
	row "ctrl-f" "Directories tab"
	row "ctrl-w" "Worktrees tab"
	row "ctrl-i" "Issues tab"
	row "ctrl-p" "PRs tab"
	row "ctrl-r" "Ready-for-review PRs tab"
	row "enter" "open the selection (creates the session / worktree if needed)"
	row "ctrl-a" "autonomous agent on the issue (Issues) / review all (Ready)"
	row "ctrl-o" "open in the browser (over ssh: shows a link and copies it)"
	row "ctrl-e" "open in the file explorer"
	row "ctrl-x" "delete: session, worktree (+branch) or root repo; asks first"

	h1 "Session, window and pane keys"
	if [[ $preset == on ]]; then
		note "  The key preset is on. Override one with set -g @tmux_delta_key_<name> 'M-z'."
	else
		note "  The key preset is OFF, so none of these are bound. Turn it on in tmux.conf:"
		note "      set -g @tmux_delta_keys on"
	fi
	row "$(key session_prev) / $(key session_next)" "previous / next session"
	row "$(key session_home)" "go to the 'home' session (created in ~ if missing)"
	row "$(key session_kill)" "kill the session (asks if the worktree has uncommitted changes)"
	row "$(key session_delete)" "delete the session like ctrl-x: worktree + branch, or a root repo"
	row "" "  (a root repo that still has worktrees is refused)"
	row "$(key window_new)" "new window in the pane's directory"
	row "$(key window_prev) / $(key window_next)" "previous / next window, no wrap"
	row "$(key split_left) $(key split_down)" "split left / down, in the pane's directory"
	row "$(key split_up) $(key split_right)" "split up / right"
	row "$(key pane_left)" "select the pane to the left"
	row "$(key pane_down)" "select the pane below"
	row "$(key pane_up)" "select the pane above"
	row "$(key pane_right)" "select the pane to the right"
	row "$(key swap_left) $(key swap_down)" "swap with the neighbour pane (left / down)"
	row "$(key swap_up) $(key swap_right)" "swap with the neighbour pane (up / right)"
	row "$(key move_left) $(key move_down)" "move the neighbour here and flip the split"
	row "$(key move_up) $(key move_right)" "  (up / right)"
	row "$(key even_width)" "even out pane widths"
	row "$(key help)" "this help"
	note "  While a pane runs ssh these keys go to the remote tmux instead."
	row "PageUp" "copy mode on a shell prompt; full-screen apps and agents get the key"

	h1 "Worktree commands  (shell)"
	cmd "gwta <branch>" "create a worktree + branch (or check one out)"
	cmd "gwtrm [-f] <path-or-branch>" "remove the worktree and delete its branch"
	cmd "gwtl" "list worktrees"
	cmd "gwtp" "prune stale worktree refs"

	h1 "Apex mode: one manager, many worker agents"
	cat <<EOF
  The manager is a normal agent session that plans work into GitHub issues and
  spawns each one into its own worktree + session. It may spawn, instruct,
  kill and reap; it may only merge if you grant that, per repo (default: no).

  Start it, in the session that should be the manager:
    1. Once: make sure the agent hooks and skills are installed. They are wired
       automatically whenever tmux loads the plugin; check with
       tmux-apex.sh doctor
    2. In that session's coding agent, run the skill:
         claude   /delta-apex
         pi       /skill:delta-apex
         any      "turn on apex mode"
       The agent then drives tmux-apex.sh for you. Or do it by hand:
EOF
	cmd "tmux-apex.sh init" "this session becomes the manager"
	cmd "tmux-apex.sh profiles" "list agent/model presets"
	cmd "tmux-apex.sh spawn --issue 42 --profile standard" "worker on issue #42"
	cmd "tmux-apex.sh spawn --review-pr 17 --profile hard" "reviewer on PR #17"
	cmd "tmux-apex.sh status" "who is working, blocked or done"
	cmd "tmux-apex.sh send <session> \"rebase on main\"" "message a member's agent"
	cmd "tmux-apex.sh link --worker S:%3 --reviewer S:%7" "automatic fix/re-review loop"
	cmd "tmux-apex.sh authority [--grant|--revoke]" "may apex merge in this repo?"
	cmd "tmux-apex.sh reap --yes" "remove finished members (and their worktrees)"
	cmd "tmux-apex.sh recover [--yes]" "recreate panes a tmux crash took out"
	cmd "tmux-apex.sh stop" "leave manager mode (members keep running)"
	note "  Members show as extra pills; the manager is pinged when one finishes or is stuck."

	h1 "More"
	cmd "tmux-delta-doctor.sh" "check tools and tmux settings"
	cmd "tmux-apex.sh doctor" "check the agent hook wiring"
	note "  Everything above is explained in full in the README (Key bindings, Apex mode)."
}

if [[ ${1:-} == --plain || ! -t 1 ]]; then
	render
elif command -v less >/dev/null 2>&1; then
	TMUX_DELTA_HELP_COLOR=1 render | less -R
else
	render
	read -r -n1 -s -p "Press any key to close. "
fi
