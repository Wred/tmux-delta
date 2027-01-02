#!/usr/bin/env zsh

# tmux-delta-doctor.sh — report what tmux-delta needs and what this machine has.
#
# One line per check, labelled:
#   ok        present / set as expected
#   warn      something is off; names what breaks and how to fix it
#   MISSING   a required tool is absent or too old (the only thing that exits 1)
#   note      information, not a check
#
# Read-only: installs nothing, edits no config, sets no tmux option. The tmux
# settings are read as effective values from the running server and the current
# client, so it does not matter what set them; outside tmux they are skipped.
#
# Apex hook wiring is a separate report: `tmux-apex.sh doctor`.

source "${0:A:h}/lib/agent-default.sh"

typeset -i n_missing=0

_row()     { printf '%-8s %s\n' "$1" "$2" }
_ok()      { _row ok "$1" }
_note()    { _row note "$1" }
_warn()    { _row warn "$1" }
_missing() { n_missing+=1; _row MISSING "$1" }

_have() { command -v "$1" >/dev/null 2>&1 }

# _too_old <version text> <major> <minor> — true only when a version could be
# read out of the text and is older. A dev build ("tmux master") says nothing
# about its version, and failing a required check on that would be wrong.
_too_old() {
	[[ $1 =~ '([0-9]+)\.([0-9]+)' ]] || return 1
	(( match[1] < $2 || (match[1] == $2 && match[2] < $3) ))
}

# _need <required|recommended|optional> <cmd> <what breaks without it> [package]
_need() {
	local level=$1 cmd=$2 why=$3 pkg=${4:-$2}
	if _have $cmd; then _ok "$cmd"; return 0; fi
	if [[ $level == required ]]; then
		_missing "$cmd not found — without it: $why. fix: install $pkg with your package manager"
	else
		_warn "$cmd not found ($level) — without it: $why. fix: install $pkg with your package manager"
	fi
	return 1
}

# _setting <status of the test, 0 = fine> <name> <value> <what breaks> <fix>
_setting() {
	if (( $1 == 0 )); then _ok "$2 = $3"; else _warn "$2 = ${3:-unset} — $4. fix: $5"; fi
}

if _have tmux; then
	tv=$(tmux -V 2>&1)
	if _too_old "$tv" 3 6; then
		_missing "$tv is too old — tmux-delta needs ≥ 3.6. fix: upgrade tmux"
	else
		_ok "$tv"
	fi
else
	_missing "tmux not found — without it: nothing works. fix: install tmux (≥ 3.6) with your package manager"
fi
_need required zsh "the picker and the gwt helpers"
_need required fzf "the picker (C-g)"
_need required git "git status, worktrees and the repo pills"
_need required jq "PR/issue formatting and all of apex mode"
if _need recommended gh "the Issues/PRs tabs, PR status pills and browser open"; then
	gh auth status >/dev/null 2>&1 \
		|| _warn "gh is not logged in (recommended) — without it: issues, PRs and PR pills cannot load. fix: gh auth login"
	gv=$(gh --version 2>/dev/null)
	_too_old "$gv" 2 46 && _warn "${gv%%$'\n'*} is older than 2.46 (recommended) — GitHub features may fail. fix: upgrade gh"
fi
_need optional kubectl "the kube pill"
_need optional direnv "per-directory KUBECONFIG and agent launch"
words=(${=DEV_EDITOR:-nvim}); editor=$words[1]
_need optional $editor "the dev layout's editor pane (DEV_EDITOR, default nvim)" ${${editor:#nvim}:-neovim}

for a in claude pi codex opencode; do
	if _have $a; then
		words=("${(@f)$($a --version 2>&1 </dev/null)}")
		if [[ $a == opencode ]] && _too_old "$words[1]" 2 0; then
			_warn "opencode ${words[1]##opencode } is not supported (2.x is) — without it: no pill and no apex delivery there. fix: opencode upgrade"
		else
			_ok "$a ${words[1]:-(version unknown)}"
		fi
	else
		_note "$a not installed"
	fi
done
words=(${=CODING_AGENT:-$DELTA_DEFAULT_AGENT}); sel=$words[1]
if _have $sel; then
	_ok "dev layout will launch $sel (CODING_AGENT=${CODING_AGENT:-unset, default})"
else
	_warn "dev layout will launch $sel (CODING_AGENT=${CODING_AGENT:-unset, default}) but it is not installed — the agent pane will fail to start. fix: install $sel, or set CODING_AGENT to an agent you have"
fi
if _have pi; then
	if ! _have node; then
		_warn "node not found — pi needs Node ≥ 22. fix: install node"
	else
		nv=$(node --version 2>&1)
		if _too_old "$nv" 22 0; then
			_warn "node $nv — pi needs Node ≥ 22. fix: upgrade node"
		else
			_ok "node $nv (pi needs ≥ 22)"
		fi
	fi
fi

if [[ -z ${TMUX:-} ]]; then
	_note "not inside tmux — settings not checked. Run this from a tmux pane to check them."
elif ! out=$(tmux display-message -p '#{detach-on-destroy}|#{extended-keys}|#{mouse}|#{status-interval}|#{client_termfeatures}' 2>/dev/null); then
	_note "could not query the tmux server — settings not checked."
else
	s=("${(@s:|:)out}")
	detach=$s[1] keys=$s[2] mouse=$s[3] interval=$s[4] features=$s[5]
	[[ $mouse == (1|on) ]] && mouse=on || mouse=off  # a flag prints as 1/0 in a format
	[[ $detach == off ]]
	_setting $? detach-on-destroy "$detach" "killing the attached session (e.g. the picker's ctrl-x) kicks you out of tmux" "set -g detach-on-destroy off"
	if [[ -z $features ]]; then
		_note "true colour not checked — no attached client to ask."
	else
		[[ ,$features, == *,RGB,* ]] && rgb=RGB || rgb=none
		[[ $rgb == RGB ]]
		_setting $? "true colour" "$rgb" "every hex colour is rounded to 256 colours" "set -as terminal-features ',*:RGB'  (or set -ga terminal-overrides ',*:Tc')"
	fi
	[[ $keys == (on|always) ]]
	_setting $? extended-keys "$keys" "Shift+Enter and Ctrl+Enter do not reach agents" "set -g extended-keys on"
	[[ $mouse == on ]]
	_setting $? mouse "$mouse" "the session pills are not clickable" "set -g mouse on"
	[[ $interval == <-> ]] && (( interval >= 1 && interval <= 5 ))
	_setting $? status-interval "$interval" "git, kube and PR pills lag after a change in the same pane (0 disables the refresh)" "set -g status-interval 5"
fi

_note "Nerd Font: cannot be detected. If the status bar shows boxes or ?, set a Nerd Font in your terminal."
_note "apex hooks (agent ping delivery): run 'tmux-apex.sh doctor'."

(( n_missing )) && { print "\n$n_missing required item(s) missing."; exit 1 }
exit 0
