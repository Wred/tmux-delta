# Git worktree helper functions

source "${${(%):-%x}:A:h}/lib/worktree.sh"

# Is there a ref of exactly this name? `show-ref` also finds one that differs in
# case only, on a file system that ignores case. grep reads to the end: one that
# stops early kills git, which `pipe_fail` in the user's shell reads as "no".
_gwt_has_ref() {
  [[ -n $(git -C "${2:-.}" for-each-ref --format='%(refname)' refs/heads refs/remotes/origin 2>/dev/null | grep -xF -- "$1") ]]
}

# The branch `gwta <name>` uses. Refs are case-sensitive: an existing branch
# (e.g. a PR's scratch/STRY…) keeps its case; only new ones are lowercased.
_gwt_branch() {
  local branch=${${1// /-}#origin/}
  _gwt_has_ref "refs/heads/$branch" || _gwt_has_ref "refs/remotes/origin/$branch" || branch=${branch:l}
  print -r -- "$branch"
}

# Create a worktree for a branch
gwta() {
  if ! git rev-parse --git-dir &>/dev/null; then
    echo "Error: Not inside a git repository"
    return 1
  fi

  local branch=$(_gwt_branch "$1")
  if [[ -z $branch ]]; then
    echo "Usage: gwta <branch-name>"
    return 1
  fi

  # Use the main worktree path so this works from any worktree
  local main_tree=$(delta_main_worktree)
  if [[ -z $main_tree ]]; then
    echo "Error: cannot read the main worktree's path"
    return 1
  fi
  local dir="$(dirname "$main_tree")/$(basename "$main_tree")-${${branch//\//-}:l}"

  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git worktree add "$dir" "$branch"
  elif git show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    git worktree add "$dir" -b "$branch" "origin/$branch"
  else
    # New branch — always base on the repo's default branch, not current HEAD
    local default_branch
    default_branch=$(git -C "$main_tree" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
    default_branch=${default_branch#origin/}
    if [[ -z $default_branch ]]; then
      for candidate in main master; do
        if git -C "$main_tree" show-ref --verify --quiet "refs/remotes/origin/$candidate"; then
          default_branch=$candidate
          break
        fi
      done
    fi
    if [[ -n $default_branch ]]; then
      git worktree add "$dir" -b "$branch" "origin/$default_branch"
    else
      git worktree add "$dir" -b "$branch"
    fi
  fi
  # A folder of that name may be another branch's: leave it alone.
  (( $? == 0 )) || return 1

  if [[ -f "$main_tree/.envrc" && ! -f "$dir/.envrc" ]]; then
    cp "$main_tree/.envrc" "$dir/.envrc"
    command -v direnv &>/dev/null && direnv allow "$dir/.envrc"
  fi

  echo "Worktree created at: $dir"
}

# List all worktrees
gwtl() {
  git worktree list
}

# Remove a worktree by branch name
gwtrm() {
  if ! git rev-parse --git-dir &>/dev/null; then
    echo "Error: Not inside a git repository"
    return 1
  fi

  # -f: no questions, and changes are removed too. -y: no questions either, but
  # git refuses a worktree with modified or untracked files (`reap`).
  local force=false keep_changes=false
  if [[ $1 == "-f" ]]; then
    force=true
    shift
  elif [[ $1 == "-y" ]]; then
    keep_changes=true
    shift
  fi

  local arg=$1
  if [[ -z $arg ]]; then
    echo "Usage: gwtrm [-f] <path-or-branch>"
    return 1
  fi

  # Capture main tree path now, before any removal — needed for git commands
  # that run after the worktree directory is deleted (CWD may become invalid).
  local main_tree=$(delta_main_worktree)
  # `git -C ""` would act on whatever folder this is.
  if [[ -z $main_tree ]]; then
    echo "Error: cannot read the main worktree's path"
    return 1
  fi

  local dir branch
  if [[ -d $arg ]]; then
    # Argument is a worktree path — use it directly and look up the branch
    dir=$arg
    branch=$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)
  else
    # Argument is a branch name
    branch=${arg// /-}
    _gwt_has_ref "refs/heads/$branch" || branch=${branch:l}
    if ! _gwt_has_ref "refs/heads/$branch"; then
      echo "Error: no branch named '$branch'. To remove a worktree, pass its path."
      return 1
    fi
    # Only the folder gwta would have made is removed by a branch's name.
    dir="$(dirname "$main_tree")/$(basename "$main_tree")-${${branch//\//-}:l}"
    local line held="" elsewhere="" there=false
    while IFS= read -r line; do
      if [[ ${line#*$'\t'} == "$dir" ]]; then
        there=true held=${line%%$'\t'*}
      elif [[ ${line%%$'\t'*} == "$branch" ]]; then
        elsewhere=${line#*$'\t'}
      fi
    done < <(delta_worktrees)
    if [[ $there == true && $held == "$branch" ]]; then
      :
    elif [[ -n $elsewhere ]]; then
      # The main worktree on its own branch is handled below: nothing is deleted.
      if [[ $elsewhere != "$main_tree" || $(git -C "$main_tree" symbolic-ref --short HEAD 2>/dev/null) != "$branch" ]]; then
        local hint="pass that path to remove it"
        [[ $elsewhere != "$main_tree" ]] || hint="that is the main worktree, which stays"
        echo "Error: '$branch' is checked out at $elsewhere. Nothing removed; $hint."
        return 1
      fi
      dir=""
    elif [[ $there == true && -z $held ]]; then
      echo "Error: $dir has no branch checked out, so it may not be '$branch'. Nothing removed; pass the path."
      return 1
    else
      dir=""
    fi
  fi

  if [[ -d $dir && $keep_changes == true ]]; then
    # git looks with `git status`, which this setting keeps untracked files from.
    if ! git -C "$main_tree" -c status.showUntrackedFiles=normal worktree remove "$dir"; then
      echo "Error: failed to remove worktree '$dir'."
      return 1
    fi
    echo "Worktree removed: $dir"
  elif [[ -d $dir ]]; then
    if [[ $force != true ]]; then
      echo "This will remove worktree '$dir' and delete branch '$branch'."
      read -q "reply?Are you sure? [y/N] "
      echo
      if [[ $reply != "y" ]]; then
        echo "Aborted."
        return 2
      fi
    fi
    local dirty=$(git -C "$dir" status --porcelain 2>/dev/null)
    if [[ -n $dirty ]]; then
      echo "Warning: worktree has uncommitted changes:"
      git -C "$dir" status --short
      echo
      # -f skips this too. It used to prompt regardless, which meant a caller
      # with no tty (tmux-apex.sh's `reap`) hit a `read` that could not succeed,
      # fell through to "Aborted." and got exit 0 for a worktree that was still
      # there. Callers that want a human in the loop for dirty state ask for it
      # themselves — see tmux-picker.sh's _delete_wt.
      if [[ $force != true ]]; then
        read -q "force_reply?Remove anyway? [y/N] "
        echo
        if [[ $force_reply != "y" ]]; then
          echo "Aborted."
          return 2
        fi
      fi
      if ! git -C "$main_tree" worktree remove --force "$dir"; then
        echo "Error: failed to remove worktree '$dir'."
        return 1
      fi
    else
      if ! git -C "$main_tree" worktree remove "$dir"; then
        echo "Error: failed to remove worktree '$dir'."
        return 1
      fi
    fi
    echo "Worktree removed: $dir"
  fi

  git -C "$main_tree" worktree prune

  # Determine the repo's main/default branch to avoid deleting it
  local main_branch
  main_branch=$(git -C "$main_tree" symbolic-ref --short HEAD 2>/dev/null)

  # `reap` gives the commit it judged: a branch that has moved since is kept.
  local at=${TMUX_DELTA_BRANCH_AT:-}
  if [[ -n $branch && $branch != "$main_branch" ]] && ! _gwt_has_ref "refs/heads/$branch" "$main_tree"; then
    echo "Note: there is no branch named exactly '$branch', so none is deleted"
  elif [[ -n $branch && $branch != "$main_branch" && -z $at ]]; then
    git -C "$main_tree" branch -D "$branch" && echo "Branch deleted: $branch"
  elif [[ -n $branch && $branch != "$main_branch" ]]; then
    # update-ref compares and deletes in one step, but unlike `branch -D` does
    # not mind that another worktree has the branch.
    if [[ -n $(git -C "$main_tree" worktree list --porcelain | grep -xF "branch refs/heads/$branch") ]]; then
      echo "Branch kept: $branch is checked out in another worktree"
    elif git -C "$main_tree" update-ref -d "refs/heads/$branch" "$at" 2>/dev/null; then
      git -C "$main_tree" config --remove-section "branch.$branch" 2>/dev/null
      echo "Branch deleted: $branch"
    else
      echo "Branch kept: $branch is not at ${at:0:12} any more"
    fi
  elif [[ $branch == "$main_branch" ]]; then
    echo "Note: worktree was on '$branch' (default branch), skipping branch deletion"
  else
    echo "Note: could not determine branch name, skipping branch deletion"
  fi
}

# Prune stale worktree references
gwtp() {
  git worktree prune -v
}
