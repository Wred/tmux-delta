# Git worktree helper functions

source "${${(%):-%x}:A:h}/lib/worktree.sh"
source "${${(%):-%x}:A:h}/lib/git-changes.sh"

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

# The branch checked out at <dir>, or nothing. From the full ref: the short form
# of one that shares its name with a tag is `heads/<name>`, which can be the
# name of another branch.
_gwt_head_branch() {
  local ref=$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null)
  print -r -- "${ref#refs/heads/}"
}

# _gwt_keeps <branch> <main tree> — why gwtrm does not delete this branch, or
# fails when it may. The default branch is the one origin/HEAD names. `main` and
# `master` are kept whatever it says: git does not update it after the clone, so
# after a rename it still names the old branch.
_gwt_keeps() {
  local default=$(git -C "$2" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null)
  default=${default#refs/remotes/origin/}
  if [[ $1 == "$default" || ( -z $default && $1 == (main|master) ) ]]; then
    print -r -- "the default branch"
  elif [[ $1 == (main|master) ]]; then
    print -r -- "a usual default branch"
  elif [[ $1 == "$(_gwt_head_branch "$2")" ]]; then
    print -r -- "checked out in the main worktree"
  else
    return 1
  fi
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
  # git would take it for an option.
  if [[ $branch == -* ]]; then
    print -r -- "Error: a branch name cannot begin with '-': $branch"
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

# _gwt_says_locked <worktree> — succeeds when it is locked, having said so, with
# git's reason and how to unlock it. Before any question about removing it.
_gwt_says_locked() {
  delta_git_locked "$1" || return 1
  print -r -- "Not removing $1: the worktree is locked (${DELTA_GIT_LOCK:-no reason given})."
  print -r -- "If it need not be, unlock it with: git -C ${(q)1} worktree unlock ${(q)1}"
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

  local dir="" branch="" line=""
  # A folder is taken for the worktree it is, and for no other: `git worktree
  # remove` also takes the end of a path, so `docs` would remove `x/docs`.
  if [[ -d $arg ]]; then
    while IFS= read -r line; do
      local listed=${line#*$'\t'}
      [[ ${listed:A} != "${arg:A}" ]] || dir=$listed
    done < <(delta_worktrees)
    if [[ -z $dir ]] && ! _gwt_has_ref "refs/heads/$arg"; then
      print -r -- "Error: '$arg' is not a worktree of this repository, nor a branch. Nothing removed."
      return 1
    fi
  fi

  if [[ -n $dir ]]; then
    branch=$(_gwt_head_branch "$dir")
    # `app-x` can be both a folder here and another branch.
    if [[ $arg != (/|./|../)* && $arg != (.|..) && $arg != "$branch" ]] \
        && _gwt_has_ref "refs/heads/$arg"; then
      print -r -- "Error: '$arg' is both a folder here and a branch. Nothing removed; pass ./$arg for the folder, or run this from another folder for the branch."
      return 1
    fi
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
    local held="" elsewhere="" there=false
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
      if [[ $elsewhere != "$main_tree" || $(_gwt_head_branch "$main_tree") != "$branch" ]]; then
        local hint="pass that path to remove it"
        [[ $elsewhere != "$main_tree" ]] || hint="that is the main worktree, which stays"
        print -r -- "Error: '$branch' is checked out at $elsewhere. Nothing removed; $hint."
        return 1
      fi
      dir=""
    elif [[ $there == true && -z $held ]]; then
      print -r -- "Error: $dir has no branch checked out, so it may not be '$branch'. Nothing removed; pass the path."
      return 1
    else
      dir=""
    fi
  fi

  local kept="" by_hand=""
  if [[ -n $branch ]]; then
    kept=$(_gwt_keeps "$branch" "$main_tree") || kept=""
    by_hand="git -C ${(q)main_tree} branch -D ${(q)branch}"
  fi
  # Named, with no worktree to remove: the branch is all there is to do.
  if [[ -n $kept && ! -d $dir ]]; then
    print -r -- "Nothing removed: '$branch' is $kept. To delete the branch by hand: $by_hand"
    return 1
  fi

  # git refuses it, also with --force: no question whose yes cannot be acted on.
  if [[ -d $dir ]] && _gwt_says_locked "$dir"; then
    return 1
  fi

  if [[ -d $dir && $keep_changes == true ]]; then
    # git looks with `git status`, which this setting keeps untracked files from.
    if ! git -C "$main_tree" -c status.showUntrackedFiles=normal worktree remove "$dir"; then
      print -r -- "Error: failed to remove worktree '$dir'."
      return 1
    fi
    print -r -- "Worktree removed: $dir"
  elif [[ -d $dir ]]; then
    if [[ $force != true ]]; then
      local checked=0
      delta_git_changes "$dir" || checked=$?
      (( checked < 2 )) || print -r -- "Could not check for uncommitted changes: ${DELTA_GIT_WHY:-no repository found}"
      if [[ -n $kept ]]; then
        print -r -- "This will remove worktree '$dir'. Branch '$branch' stays: it is $kept."
      else
        print -r -- "This will remove worktree '$dir' and delete branch '$branch'."
      fi
      read -q "reply?Are you sure? [y/N] "
      echo
      if [[ $reply != "y" ]]; then
        echo "Aborted."
        return 2
      fi
    fi
    # Also where status.showUntrackedFiles is `no`: git would remove them.
    local dirty=$(git -C "$dir" status --porcelain --untracked-files=normal 2>/dev/null)
    if [[ -n $dirty ]]; then
      echo "Warning: worktree has uncommitted changes:"
      git -C "$dir" status --short --untracked-files=normal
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
        print -r -- "Error: failed to remove worktree '$dir'."
        return 1
      fi
    else
      # git refuses a clean one too while a submodule is checked out in it, unless
      # forced. Only `reap --force` asks for that: nothing here looks into one. Then
      # git does not look at the rest either, so only if that was just seen to be clean.
      local -a how=()
      if [[ -n ${TMUX_DELTA_WITH_SUBMODULES:-} ]] \
          && dirty=$(git -C "$dir" -c status.showUntrackedFiles=normal status --porcelain 2>/dev/null) \
          && [[ -z $dirty ]]; then
        how=(--force)
      fi
      if ! git -C "$main_tree" worktree remove "${how[@]}" "$dir"; then
        print -r -- "Error: failed to remove worktree '$dir'."
        return 1
      fi
    fi
    print -r -- "Worktree removed: $dir"
  fi

  git -C "$main_tree" worktree prune

  # `reap` gives the commit it judged: a branch that has moved since is kept.
  local at=${TMUX_DELTA_BRANCH_AT:-}
  if [[ -n $kept ]]; then
    print -r -- "Branch kept: $branch is $kept. To delete it by hand: $by_hand"
  elif [[ -n $branch ]] && ! _gwt_has_ref "refs/heads/$branch" "$main_tree"; then
    echo "Note: there is no branch named exactly '$branch', so none is deleted"
  elif [[ -n $branch && -z $at ]]; then
    git -C "$main_tree" branch -D -- "$branch" && echo "Branch deleted: $branch"
  elif [[ -n $branch ]]; then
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
  else
    echo "Note: could not determine branch name, skipping branch deletion"
  fi
}

# Prune stale worktree references
gwtp() {
  git worktree prune -v
}
