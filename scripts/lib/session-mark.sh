# The sessions tmux-delta makes, and which folder a session is for.
#
# A session is named after its folder, and two folders can give one name
# (`p/repo-feat` and `q/repo-feat`). So a name alone says nothing: before a
# session is switched to or killed, its path is compared too.
#
# @delta_session_dir (session) — the directory tmux-delta made the session for.
# `tmux-apex.sh reap` closes no other.
#
# tmux writes non-ASCII as `_` to a client whose locale is not UTF-8, which no
# name or path would then match: hence LC_ALL where either is read.

source "${${(%):-%x}:A:h}/tmux-literal.sh"

# A picker row is one line, its key ends at a tab, and fzf takes escape sequences
# and other control characters out of it. A folder with any of them in its name
# cannot be in a row: what is left could name another folder. So no list has it,
# and no session is opened or brought back for it.
_NOT_IN_A_ROW='*[[:cntrl:]]*'
_fits_row() { [[ $1 != ${~_NOT_IN_A_ROW} ]] }
# The same for a folder as given and for where it leads.
_fits_dir() { _fits_row "$1" && _fits_row "${1:A}" }

# delta_new_session <name> <dir> — a detached session, marked; its id is left in
# $delta_sid and that of its pane in $delta_pane. It fails only when there is no
# session: one that could not be marked is there all the same, and to `reap` it is
# like one from before the mark.
#
# None for a folder with a newline in its name: $(…) cuts one at the end, and the
# session would be made in, and marked for, the folder with the shorter name.
delta_new_session() {
	local out id
	delta_sid="" delta_pane=""
	[[ $2 != *$'\n'* && ${2:A} != *$'\n'* ]] || return 1
	out=$(tmux new-session -dP -F '#{session_id} #{pane_id}' -s "$(delta_tmux_literal "$1")" \
		-c "$(delta_tmux_literal "$2")") || return
	id=${out%% *}
	delta_sid=${id:-$1}
	[[ $out != *' '* ]] || delta_pane=${out#* }
	# With no id, set-option would mark whichever session is current.
	[[ -z $id ]] || tmux set-option -t "$id" @delta_session_dir "$(delta_tmux_arg "${2:A}")" || true
}

# delta_session_name <dir> — what tmux calls the session of this folder: it takes
# no `.` or `:` in a name, and doubles a backslash.
delta_session_name() {
	local name=${${1:t}//[.:]/_}
	print -r -- "${name//\\/\\\\}"
}

# delta_session_id <name> — the id of the session of exactly this name. Not by
# `-t`: that also takes a name that only begins with it, and reads `a:0` as a
# window of `a`.
delta_session_id() {
	local line
	for line in ${(f)"$(LC_ALL=C.UTF-8 tmux list-sessions -F '#{session_id} #{session_name}' 2>/dev/null)"}; do
		[[ ${line#* } != "$1" ]] || { print -r -- "${line%% *}"; return 0 }
	done
	return 1
}

# A folder with a newline in its name is not read back: $(…) cuts one at the end,
# and what is left can name another folder. tmux gives no path then. For a mark
# it gives a stand-in, as an empty one would count as unmarked.
_DELTA_UNNAMED=/dev/null/newline
delta_session_path() {
	LC_ALL=C.UTF-8 tmux display-message -p -t "$1:" $'#{?#{m:*\n*,#{session_path}},,#{session_path}}' 2>/dev/null
}
_delta_session_mark() {
	LC_ALL=C.UTF-8 tmux display-message -p -t "$1:" \
		$'#{?#{m:*\n*,#{@delta_session_dir}},'"$_DELTA_UNNAMED"',#{@delta_session_dir}}' 2>/dev/null
}

# delta_session_is <id> <dir> — is it this folder's session: is that its path,
# and, if it has a mark, what it was made for?
delta_session_is() {
	local at=$(delta_session_path "$1") mark=$(_delta_session_mark "$1")
	[[ -n $at && ${at:A} == "${2:A}" && ( -z $mark || ${mark:A} == "${2:A}" ) ]]
}

# delta_session_in <id> <worktree> — the same, but a folder inside that working
# tree counts too, though not one inside a worktree or repo nested in it. For a
# session that was named, as the one to delete: ask while the folder is there.
delta_session_in() {
	local dir top at=$(delta_session_path "$1")
	[[ -n $at ]] || return 1
	for dir in "$at" "$(_delta_session_mark "$1")"; do
		[[ -n $dir ]] || continue
		# The x keeps a newline at the end: a symlink can lead to such a folder.
		top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null && print -n x) || return 1
		top=${top%$'\n'x}
		[[ ${top:A} == "${2:A}" ]] || return 1
	done
}

# delta_session_of <dir> — print the id of the folder's session. 1 when no
# session has its name; 2, still printing the id, when the one that has it is
# not this folder's.
delta_session_of() {
	local id
	id=$(delta_session_id "$(delta_session_name "$1")") || return 1
	print -r -- "$id"
	delta_session_is "$id" "$1" || return 2
}

# delta_session_folder <id> <dir> — what makes it not <dir>'s: its path, or, when
# that is <dir>, the folder in its mark.
delta_session_folder() {
	local at=$(delta_session_path "$1")
	[[ -z $at || ${at:A} != "${2:A}" ]] || at=$(_delta_session_mark "$1")
	[[ -n $at && $at != "$_DELTA_UNNAMED" ]] || at='a folder with a newline in its name'
	print -r -- "$at"
}

# delta_open_session <dir> — the folder's session, made if there is none. Sets
# $delta_sid, $delta_sname (its name), $delta_made (true or false) and, for one
# made here, $delta_pane. Fails, saying why, when another folder's session has the
# name.
delta_open_session() {
	local id="" rc=0
	delta_made=false delta_sid="" delta_sname="" delta_pane=""
	if ! _fits_dir "$1"; then
		print -u2 -r -- "Error: no session for ${(qqqq)1}: a folder with a tab, a newline or another control character in its name could be taken for another. Rename it to open it here."
		return 1
	fi
	id=$(delta_session_of "$1") || rc=$?
	if (( rc == 1 )); then
		if delta_new_session "${${1:t}//[.:]/_}" "$1" 2>/dev/null; then
			delta_made=true id=$delta_sid rc=0
			# tmux-dev-layout.sh is to be run here, also if a second start has put
			# its agent beside this pane by then.
			[[ -z $delta_pane ]] || tmux set-option -p -t "$delta_pane" @delta_layout_due 1 || true
		else
			# Another start can have made it since the look above.
			rc=0
			id=$(delta_session_of "$1") || rc=$?
		fi
	fi
	case $rc in
		0) delta_sid=$id ;;
		2)
			print -u2 -r -- "Error: session '$(delta_session_name "$1")' is for $(delta_session_folder "$id" "$1"), not $1. Not switching to it; close or rename that session first."
			return 1
			;;
		*)
			print -u2 -r -- "Error: tmux made no session for $1."
			return 1
			;;
	esac
	delta_sname=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$delta_sid:" '#{session_name}' 2>/dev/null)
	[[ -n $delta_sname ]] || delta_sname=$(delta_session_name "$1")
}
