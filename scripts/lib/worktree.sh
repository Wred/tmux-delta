#!/usr/bin/env bash
# Where a repo's worktrees are. Sourced by both bash and zsh scripts.
#
# Read from `git worktree list --porcelain`, which has each path on a line of
# its own: the other format cannot be taken apart once a path has a space in it.
# Names are compared as a whole, as `fix-1` is also part of `fix-12`.
#
# A path with a newline in it is left out rather than cut at the newline, where
# the rest could name another folder. (`-z` would keep it, but needs git 2.36.)
# It is recognised by what follows: after the path comes `HEAD …` or `bare`.

# delta_main_worktree [dir] — the main worktree's path. Fails when there is none.
delta_main_worktree() {
	local first="" second=""
	{ IFS= read -r first; IFS= read -r second; } \
		< <(git -C "${1:-.}" worktree list --porcelain 2>/dev/null)
	case $second in
		'HEAD '* | bare) printf '%s\n' "${first#worktree }" ;;
		*) return 1 ;;
	esac
}

# _delta_in_progress <worktree> — set _delta_branch to the branch that a worktree
# with a detached HEAD is rebasing or bisecting, or to nothing. It starts no
# process unless there is a bisect: the picker calls it for every such worktree.
_delta_in_progress() {
	local gitdir="$1/.git" name="" f=""
	_delta_branch=''
	# A linked worktree has a file that says where its git directory is.
	if [ -f "$gitdir" ]; then
		IFS= read -r name <"$gitdir" || [ -n "$name" ] || return 0
		gitdir=${name#gitdir: }
		case $gitdir in /*) ;; *) gitdir=$1/$gitdir ;; esac
	fi
	for f in rebase-merge/head-name rebase-apply/head-name; do
		[ -r "$gitdir/$f" ] || continue
		IFS= read -r name <"$gitdir/$f"
		case $name in refs/heads/*) _delta_branch=${name#refs/heads/} ;; esac
		return 0
	done
	[ -r "$gitdir/BISECT_START" ] || return 0
	IFS= read -r name <"$gitdir/BISECT_START"
	# A bisect begun on a detached HEAD has a commit here.
	if git -C "$1" show-ref --verify --quiet "refs/heads/$name"; then _delta_branch=$name; fi
}

# delta_worktrees [dir] — `<branch><TAB><path>` for each worktree, the main one
# first. The branch is the one checked out, rebased or bisected there, and empty
# where there is none. Worktrees whose folder is gone (`prunable`) are left out.
# Take a line apart with ${line%%$'\t'*} and ${line#*$'\t'}: `read` would trim
# tabs off the path.
delta_worktrees() {
	local line="" wt="" ref="" ok=0 next=0 bare=0 _delta_branch=""
	git -C "${1:-.}" worktree list --porcelain 2>/dev/null | while IFS= read -r line; do
		if [ "$next" = 1 ]; then
			next=0
			case $line in 'HEAD '* | bare) ok=1 ;; esac
		fi
		case $line in
			'worktree '*) wt=${line#worktree } ref='' ok=0 next=1 bare=0 ;;
			'branch refs/heads/'*) ref=${line#branch refs/heads/} ;;
			bare) bare=1 ;;
			prunable*) ok=0 ;;
			'')
				if [ "$ok" = 1 ]; then
					if [ -z "$ref" ] && [ "$bare" = 0 ]; then
						_delta_in_progress "$wt"
						ref=$_delta_branch
					fi
					printf '%s\t%s\n' "$ref" "$wt"
				fi
				ok=0
				;;
		esac
	done
}

# delta_worktree_of_branch <branch> [dir] — the path of the worktree that has
# exactly this branch checked out, rebased or bisected. Fails when none has.
delta_worktree_of_branch() {
	local line=""
	[ -n "${1:-}" ] || return 1
	while IFS= read -r line; do
		if [ "${line%%$'\t'*}" = "$1" ]; then
			printf '%s\n' "${line#*$'\t'}"
			return 0
		fi
	done < <(delta_worktrees "${2:-.}")
	return 1
}
