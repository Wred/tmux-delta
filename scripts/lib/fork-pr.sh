#!/usr/bin/env zsh

# The worktree of a pull request from a fork, or from any other repo than `origin`: in
# a clone of one's own fork, a branch of the `upstream` is not origin's either.
#
# A stranger wrote what is in it, so nothing of it may run just because the
# worktree is made or opened. The `git status` for the status line would already be
# enough: with a relative core.hooksPath, git takes its hooks from the worktree, and
# a relative filter command too. And direnv loads an .envrc unasked where the user
# has whitelisted the folder above. So both are off there before the PR's files are
# written, and tmux-dev-layout.sh asks before it starts an editor or an agent.
#
# What is off is in `tmux-delta.config` in the worktree's git directory. The repo's
# config includes that file for this worktree only. It also says what the worktree
# is, whatever branch is checked out there later:
#
#   tmux-delta.forkPr       the PR's number, for delta_fork_pr (lib/worktree.sh)
#   tmux-delta.forkInclude  the key in the repo's config, for gwtrm to remove
#
# Needs gwt.zsh.

# _delta_fork_guard <main tree> <worktree> <number> — write that file and include it.
# Fails when git does not go by it: a config.worktree, which git copies into a new
# worktree, comes after it.
_delta_fork_guard() {
	local main=$1 dir=$2 gitdir cfg include key
	local -a filters
	gitdir=$(git -C "$dir" rev-parse --absolute-git-dir) || return 1
	cfg=$gitdir/tmux-delta.config
	# From the repo's config, so that it still holds when the repo is moved.
	include="includeIf.gitdir:./worktrees/${gitdir:t}.path"
	git config -f "$cfg" core.hooksPath /dev/null \
		&& git config -f "$cfg" core.fsmonitor false \
		&& git config -f "$cfg" tmux-delta.forkPr "$3" \
		&& git config -f "$cfg" tmux-delta.forkInclude "$include" || return 1
	# A filter's command runs in the worktree, for the files that the PR's
	# .gitattributes names. Git LFS is a program of its own, and stays.
	filters=(${(f)"$(git -C "$main" config --name-only --get-regexp '^filter\..*\.(clean|smudge|process)$')"})
	filters=(${filters:#filter.lfs.*})
	for key in $filters; do
		git config -f "$cfg" "$key" "" && git config -f "$cfg" "${key%.*}.required" false || return 1
	done
	git -C "$main" config "$include" "worktrees/${gitdir:t}/tmux-delta.config" || return 1
	for key in $filters; do
		[[ -z $(git -C "$dir" config "$key") ]] || return 1
	done
	[[ $(delta_fork_pr "$dir") == "$3" && $(git -C "$dir" config core.hooksPath) == /dev/null \
		&& $(git -C "$dir" config core.fsmonitor) == false ]]
}

_delta_direnv_loads() {
	[[ $(direnv exec "$1" sh -c 'echo "probe=${TMUX_DELTA_PROBE:-}"' 2>/dev/null) == *probe=1* ]]
}

# Is direnv set to read .env files too? `status` runs nothing.
_delta_direnv_reads_env() {
	local dir found
	dir=$(mktemp -d "${TMPDIR:-/tmp}/tmux-delta.XXXXXX") || return 1
	: >"$dir/.env"
	found=$(builtin cd -q -- "$dir" && direnv status 2>/dev/null)
	rm -rf -- "${dir:?}"
	[[ $found == *"RC path "*"${dir:t}/.env"* ]]
}

# _delta_fork_no_direnv <worktree> [new] — have direnv load nothing from it: `deny`
# goes by the path of each file, and comes before a whitelist, which counts for all
# that is below a folder. Done for the files in the index. With `new` none is written
# yet: then a file of our own takes its place for a moment, also at the top where the
# PR may have none. Fails, having said why, when direnv loads that one all the same, as
# it does before 2.33 where a whitelist has the folder. Also when there are very many:
# a PR must not make this slow.
#
# `deny` gets the folder. With a file that is a link, it would go by what that leads to.
_delta_fork_no_direnv() {
	local dir=$1 new=${2:-} file name rc=0
	# As `<folder>/<name>`, and `./<name>` at the top.
	local -a names=(.envrc)
	local -aU files=()
	(( $+commands[direnv] )) || return 0
	# If direnv does not read .env, `deny` would take the .envrc of a folder above.
	! _delta_direnv_reads_env || names+=(.env)
	for name in $names; do
		[[ -z $new ]] || files+=("./$name")
		# In capitals it is the same file on some systems, and none for direnv on others.
		for file in ${(0)"$(git -C "$dir" ls-files -z -- ":(icase,glob)**/$name")"}; do
			files+=("${file:h}/$name")
		done
	done
	if (( ${#files} > 100 )); then
		print -r -- "It has ${#files} files for direnv, and no more than 100 are blocked one by one."
		return 1
	fi
	for file in $files; do
		if [[ -n $new ]]; then
			# git refuses such a path too, but only when it writes the files.
			[[ /${file:l}/ != */(..|.git)/* ]] || return 1
			mkdir -p -- "$dir/${file:h}" && print 'export TMUX_DELTA_PROBE=1' >"$dir/$file" || return 1
		elif [[ ! -f $dir/$file ]]; then
			continue
		fi
		direnv deny "$dir/${file:h}" 2>/dev/null
		[[ -n $new ]] || continue
		[[ $file != ./* ]] || ! _delta_direnv_loads "$dir" || rc=1
		rm -f -- "$dir/$file"
	done
	(( ! rc )) || print -r -- "Your direnv.toml whitelists this folder, and this direnv loads an .envrc there even after \`direnv deny\`. Version 2.33 and later do not."
	return $rc
}

# delta_fork_worktree <number> <head> <remote> — the worktree of this PR, whose head
# is the commit <head>, made there if there is none. Its path is left in
# $delta_fork_wt and, if the PR has moved on since, what to say about that in
# $delta_fork_note. Fails, having said why and with nothing left behind, when it
# cannot be at that commit or cannot be protected.
#
# Its branch is `fork-pr-<number>`: not the PR's own name for it, which can also be
# that of a branch here. It tracks the PR, so `git pull` and gh know it, and `git
# push` has nowhere to go.
delta_fork_worktree() {
	local number=$1 head=$2 remote=$3 branch="fork-pr-$1" ref="refs/pull/$1/head"
	local main dir include at="" new=false
	typeset -g delta_fork_wt="" delta_fork_note=""
	if ! main=$(delta_main_worktree); then
		print "Error: cannot read the main worktree's path"
		return 1
	fi
	dir="${main:h}/${main:t}-$branch"

	if ! _gwt_has_ref "refs/heads/$branch" "$main"; then
		new=true
		if _gwt_has_ref "refs/remotes/origin/$branch" "$main"; then
			print -r -- "Error: origin has a branch '$branch', the name that PR #$number would get here. Nothing opened."
			return 1
		fi
	elif [[ $(git -C "$main" config "branch.$branch.merge") != "$ref" ]]; then
		print -r -- "Error: there is a branch '$branch' already, and it is not for PR #$number. Rename it to open the PR. Nothing opened."
		return 1
	elif at=$(delta_worktree_of_branch "$branch" "$main") && [[ $(delta_fork_pr "$at") != "$number" ]]; then
		print -r -- "Error: '$branch' is checked out at $at, where its hooks and .envrc are not turned off. If you have moved the repository, run \`git worktree repair\`. Otherwise remove that worktree to open the PR. Nothing opened."
		return 1
	fi

	if [[ -z $at ]]; then
		if [[ -e $dir || -L $dir ]]; then
			print -r -- "Error: $dir is there already, without the branch '$branch'. Nothing opened."
			return 1
		fi
		if [[ $'\n'$(git -C "$main" worktree list --porcelain)$'\n' == *$'\n'"worktree $dir"$'\n'* ]]; then
			print -r -- "Error: $dir was a worktree, and the folder is gone. Run \`git worktree prune\` and open PR #$number again. Nothing opened."
			return 1
		fi
		if ! { git -C "$main" fetch -q --no-tags --no-recurse-submodules -- "$remote" "$ref" \
			&& git -C "$main" cat-file -e "$head^{commit}" 2>/dev/null }; then
			print -r -- "Error: could not get commit ${head[1,12]}, the head of PR #$number, from $ref at '$remote'. Nothing opened."
			return 1
		fi
		local -a what=("$dir" "$branch")
		! $new || what=(-b "$branch" "$dir" "$head")
		if ! { git -C "$main" -c core.hooksPath=/dev/null worktree add -q --no-checkout "${what[@]}" \
			&& git -C "$main" config "branch.$branch.remote" "$remote" \
			&& git -C "$main" config "branch.$branch.merge" "$ref" \
			&& git -C "$main" config "branch.$branch.pushRemote" "/dev/null/PR-$number-is-from-another-repository" \
			&& _delta_fork_guard "$main" "$dir" "$number" \
			&& git -C "$dir" read-tree HEAD \
			&& _delta_fork_no_direnv "$dir" new \
			&& GIT_LFS_SKIP_SMUDGE=1 git -C "$dir" reset -q --hard --no-recurse-submodules }; then
			include=$(git -C "$dir" config tmux-delta.forkInclude 2>/dev/null)
			git -C "$main" worktree remove --force "$dir" 2>/dev/null
			# Not --remove-section, which finds none with a `]` in its name.
			[[ -z $include ]] || git -C "$main" config --unset "$include" 2>/dev/null
			! $new || git -C "$main" branch -q -D -- "$branch" 2>/dev/null
			print -r -- "Error: could not make a worktree for PR #$number in which nothing of it runs by itself. Nothing opened."
			return 1
		fi
		at=$dir
		print -r -- "Worktree created at: $at"
	elif ! _delta_fork_no_direnv "$at"; then
		print -r -- "Error: could not keep direnv from loading files of PR #$number in $at. Nothing opened."
		return 1
	fi

	delta_fork_wt=$at
	git -C "$at" merge-base --is-ancestor "$head" HEAD 2>/dev/null \
		|| delta_fork_note="PR #$number has moved on: its head is ${head[1,12]} now, and this worktree is at $(git -C "$at" rev-parse --short=12 HEAD). It is left as it is. To get the new commits, run in it: git pull --ff-only"
	return 0
}
