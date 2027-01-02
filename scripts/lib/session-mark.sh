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

# delta_new_session <name> <dir> — a detached session, marked; its id is left in
# $delta_sid. It fails only when there is no session: one that could not be
# marked is there all the same, and to `reap` it is like one from before the mark.
delta_new_session() {
	local id
	delta_sid=""
	id=$(tmux new-session -dP -F '#{session_id}' -s "$1" -c "$2") || return
	delta_sid=${id:-$1}
	# With no id, set-option would mark whichever session is current.
	[[ -z $id ]] || tmux set-option -t "$id" @delta_session_dir "${2:A}" || true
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

delta_session_path() { LC_ALL=C.UTF-8 tmux display-message -p -t "$1:" '#{session_path}' 2>/dev/null }
_delta_session_mark() { LC_ALL=C.UTF-8 tmux show-option -t "$1" -qv @delta_session_dir 2>/dev/null }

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
		top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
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

# delta_open_session <dir> — the folder's session, made if there is none. Sets
# $delta_sid, $delta_sname (its name) and $delta_made (true or false). Fails,
# saying why, when another folder's session has the name.
delta_open_session() {
	local id rc=0
	delta_made=false delta_sname=""
	id=$(delta_session_of "$1") || rc=$?
	delta_sid=$id
	case $rc in
		0) ;;
		1)
			delta_new_session "${${1:t}//[.:]/_}" "$1" || return 1
			delta_made=true
			;;
		*)
			delta_sid=""
			print -u2 -r -- "Error: session '$(delta_session_name "$1")' is for $(delta_session_path "$id"), not $1. Not switching to it; close or rename that session first."
			return 1
			;;
	esac
	delta_sname=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$delta_sid:" '#{session_name}' 2>/dev/null)
	[[ -n $delta_sname ]] || delta_sname=$(delta_session_name "$1")
}
