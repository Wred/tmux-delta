# Reading Claude Code's input box off a captured pane. Sourced by tmux-apex.sh
# and apex-claude-wait.sh, so the two cannot disagree about what is in it.
#
# The box is whatever sits between the last two horizontal rules:
#
#     ─── ↑ 14 more ──────────────      (the count only on a long draft)
#     ❯ first line
#       second line
#     ────────────────────────────
#       ⏵⏵ auto mode on
#
# Suggestions and the placeholder are painted dim, which is all that tells them
# from typed text, so capture with `capture-pane -e` wherever a draft matters.
#
# No [❯…] character classes and no $'\u…': a hook can run under LC_ALL=C, where
# the first matches single bytes and the second is an error. Literals work in
# any locale.

# _strip_escapes <line> — sets REPLY to <line> without colours and hyperlinks,
# and with no-break spaces as spaces. Claude Code puts one after the caret,
# which [[:space:]] does not match.
_strip_escapes() {
	setopt localoptions extendedglob
	local esc=$'\e'
	REPLY=${1//$esc\]8\;[^$esc$'\a']#($'\a'|$esc\\)/}
	REPLY=${REPLY//$esc\[[0-9;:]#m/}
	REPLY=${REPLY//$'\xc2\xa0'/ }
}

# _strip_dim <line> — _strip_escapes, and the text that is painted dim goes too.
_strip_dim() {
	setopt localoptions extendedglob
	local esc=$'\e' line=$1
	# Colours first, so that a dim run is one run whatever its colour.
	line=${line//$esc\[[34][0-9;]#m/}
	line=${line//$esc\[([0-9;]#\;|)2(\;[0-9;]#|)m[^$esc]#/}
	_strip_escapes "$line"
}

# _claude_box <capture> — sets `reply` to the lines inside the input box, dim
# text and escapes removed, and `claude_box_first` / `claude_box_last` to the
# line numbers of its two rules. 1 when no two rules are on screen.
_claude_box() {
	setopt localoptions extendedglob
	local line REPLY
	local -a lines=("${(@f)1}")
	integer i
	typeset -gi claude_box_first=0 claude_box_last=0
	typeset -ga reply=()
	for (( i = ${#lines}; i > 0; i-- )); do
		_strip_escapes "$lines[i]"
		[[ $REPLY == ───*─[[:space:]]# ]] || continue
		if (( ! claude_box_last )); then claude_box_last=i; else claude_box_first=i; break; fi
	done
	(( claude_box_first )) || return 1
	for line in "${(@)lines[claude_box_first+1,claude_box_last-1]}"; do
		_strip_dim "$line"
		reply+=("$REPLY")
	done
}

# _draft_of <capture with escapes> — the text in Claude Code's input box, or ""
# when it is empty or no box is on screen. Every line counts, not only the
# caret's: a long draft scrolls the caret line out of the box.
_draft_of() {
	setopt localoptions extendedglob
	_claude_box "$1" || return 0
	local plain=${(F)reply}
	plain=${plain##[[:space:]]#}
	plain=${plain#(❯|\>|\!)}
	print -r -- "${${plain##[[:space:]]#}%%[[:space:]]#}"
}
