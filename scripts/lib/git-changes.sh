# shellcheck shell=sh
# Sourced by sh, bash and zsh scripts: what a question before a delete has to
# know. "Clean" and "could not check" are never the same answer (issue #181).
#
# Through gwt.zsh this runs in the user's own shell: no `cd`, which their hooks
# follow, `command` before what they can have as a function or alias, and in zsh
# not with their options.

# delta_git_dot <dir> — succeeds when there is a .git at or above <dir>, and sets
# DELTA_GIT_DOT to the folder that holds the nearest one. It goes up by `/..`,
# which the kernel resolves through symlinks as git does.
delta_git_dot() {
	[ -z "${ZSH_VERSION-}" ] || emulate -L sh
	local d="$1" up=0
	while [ "$up" -lt 100 ]; do
		if [ -e "$d/.git" ] || [ -h "$d/.git" ]; then
			DELTA_GIT_DOT=$d
			return 0
		fi
		[ ! "$d" -ef "$d/.." ] || break
		d=$d/..
		up=$((up + 1))
	done
	DELTA_GIT_DOT=''
	return 1
}

# delta_git_why <git's output> — sets DELTA_GIT_WHY to its first `fatal:` line, or
# its first line, without control characters, which a path in it can hold.
delta_git_why() {
	[ -z "${ZSH_VERSION-}" ] || emulate -L sh
	local why="$1" nl='
'
	case $why in *'fatal: '*) why=${why#*fatal: } ;; esac
	why=${why%%"$nl"*}
	case $why in
		*[[:cntrl:]]*) why=$(command printf '%s' "$why" | LC_ALL=C command tr '[:cntrl:]' ' ') ;;
	esac
	DELTA_GIT_WHY=${why:-git failed}
}

# delta_git_locked <worktree> — succeeds when it is a linked worktree that is
# locked (`git worktree lock`), and sets DELTA_GIT_LOCK to the reason git has for
# that, on one line and without control characters, or to nothing. git removes no
# such worktree, also not with one --force, so nothing offers to.
delta_git_locked() {
	[ -z "${ZSH_VERSION-}" ] || emulate -L sh
	local admin why
	DELTA_GIT_LOCK=''
	admin=$(command git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
	case $admin in */worktrees/*) ;; *) return 1 ;; esac
	[ -e "$admin/locked" ] || return 1
	why=$(command cat "$admin/locked" 2>/dev/null) || why=''
	case $why in
		*[[:cntrl:]]*) why=$(command printf '%s' "$why" | LC_ALL=C command tr '[:cntrl:]' ' ') ;;
	esac
	DELTA_GIT_LOCK=$why
	return 0
}

# delta_git_changes <dir> [as-configured] — 0: clean. 1: uncommitted changes. 2: no repository,
# or a bare one, which has no files to change. 3: could not check, and
# DELTA_GIT_WHY says why. Untracked files are changes whatever
# status.showUntrackedFiles says, as before a delete; with `as-configured`, for
# what deletes no file, that setting counts.
delta_git_changes() {
	[ -z "${ZSH_VERSION-}" ] || emulate -L sh
	local dir="$1" out top='' untracked=--untracked-files=normal nl='
'
	DELTA_GIT_WHY=''
	[ "${2-}" != as-configured ] || untracked=--
	if ! command -v git >/dev/null 2>&1; then
		DELTA_GIT_WHY='git was not found'
		return 3
	fi
	# git passes over a .git that it cannot read or that is damaged: it says there
	# is no repository, or answers for the repository around it.
	if delta_git_dot "$dir"; then
		top=$DELTA_GIT_DOT/.git
		if [ ! -r "$top" ] || { [ -d "$top" ] && [ ! -x "$top" ]; }; then
			delta_git_why "cannot read $top"
			return 3
		fi
	fi
	if ! out=$(LC_ALL=C command git -C "$dir" status --porcelain "$untracked" 2>&1); then
		case $out in
			# With the "(": a worktree whose repository is gone says "not a git
			# repository: <path>", and may well hold work.
			*'not a git repository ('*) [ -n "$DELTA_GIT_DOT" ] || return 2 ;;
			*'must be run in a work tree'*)
				# Not bare, whatever core.bare says, when git uses the .git
				# directory beside the files.
				[ -d "$top" ] && [ "$(command git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" -ef "$top" ] ||
					[ "$(command git -C "$dir" rev-parse --is-bare-repository 2>/dev/null)" != true ] || return 2 ;;
		esac
		delta_git_why "$out"
		return 3
	fi
	if [ -n "$DELTA_GIT_DOT" ]; then
		# The x keeps a newline at the end of a folder name, which $(…) would cut.
		top=$(command git -C "$dir" rev-parse --show-toplevel 2>/dev/null && echo x)
		if [ ! "${top%"${nl}x"}" -ef "$DELTA_GIT_DOT" ]; then
			delta_git_why "git does not answer for $DELTA_GIT_DOT/.git"
			return 3
		fi
	fi
	case $nl$out in *"$nl"[\ MTADRCU?!][\ MTADRCU?!]\ *) return 1 ;; esac
	# Not all was seen. Other warnings say nothing about the files.
	case $nl$out in
		*"${nl}warning: could not open directory "*)
			delta_git_why "warning: could not open directory ${out#*warning: could not open directory }"
			return 3 ;;
	esac
	return 0
}
