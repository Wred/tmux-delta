# shellcheck shell=sh
# Sourced by sh, bash and zsh scripts: what a question before a delete has to
# know. "Clean" and "could not check" are never the same answer (issue #181).

# delta_git_unreadable <dir> — succeed, and print it, when the nearest .git at
# or above <dir> cannot be read. git passes over such a .git directory: it says
# there is no repository, or answers for the repository around it.
delta_git_unreadable() {
	local d
	# The x keeps a newline at the end of a folder name, which $(…) would cut.
	d=$(CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P && echo x) || return 1
	d=${d%??}
	while :; do
		if [ -e "${d%/}/.git" ] || [ -h "${d%/}/.git" ]; then
			if [ -d "${d%/}/.git" ]; then
				[ -r "${d%/}/.git" ] && [ -x "${d%/}/.git" ] && return 1
			else
				[ -r "${d%/}/.git" ] && return 1
			fi
			printf '%s' "${d%/}/.git"
			return 0
		fi
		case $d in ''|/) return 1 ;; esac
		d=${d%/*}
	done
}

# delta_git_why <git's output> — sets DELTA_GIT_WHY to its first `fatal:` line,
# or its first line: one line, without `#`, which tmux would take for a style.
delta_git_why() {
	local why=$1 nl='
'
	case $why in *'fatal: '*) why=${why#*fatal: } ;; esac
	why=${why%%"$nl"*}
	while :; do
		case $why in *'#'*) why=${why%%'#'*}?${why#*'#'} ;; *) break ;; esac
	done
	# A path in it can hold control characters.
	if command -v tr >/dev/null 2>&1; then
		why=$(printf '%s' "$why" | LC_ALL=C tr '[:cntrl:]' ' ')
	else
		case $why in *[[:cntrl:]]*) why='git failed' ;; esac
	fi
	DELTA_GIT_WHY=$(printf '%.160s' "${why:-git failed}")
}

# delta_git_changes <dir> — 0: clean. 1: uncommitted changes. 2: no repository.
# 3: could not check, and DELTA_GIT_WHY says why (delta_git_why).
delta_git_changes() {
	local out why nl='
'
	DELTA_GIT_WHY=''
	if ! command -v git >/dev/null 2>&1; then
		DELTA_GIT_WHY='git was not found'
		return 3
	fi
	if why=$(delta_git_unreadable "$1"); then
		why="cannot read $why"
	elif out=$(LC_ALL=C git -C "$1" status --porcelain 2>&1); then
		[ -n "$out" ] || return 0
		case $nl$out in *"$nl"[\ MTADRCU?!][\ MTADRCU?!]\ *) return 1 ;; esac
		# Only warnings, as for a directory it cannot open: not all was seen.
		why=$out
	else
		# With the "(": a worktree whose repository is gone says "not a git
		# repository: <path>", and may well hold work.
		case $out in *'not a git repository ('*) return 2 ;; esac
		why=$out
	fi
	delta_git_why "$why"
	return 3
}
