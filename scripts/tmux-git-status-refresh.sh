#!/usr/bin/env bash
# Updates @git_branch_cache, @git_icon_cache, and @git_repo_cache on the tmux
# server based on the active pane's current directory and its git remote.
#
# Service detection (fast path, by hostname pattern):
#   github.com                        → GitHub public
#   *gitlab* / *bitbucket* / *gitea*  → respective service
#
# For any hostname not caught by the fast path, probes the service API and
# caches the result in ~/.cache/tmux-git-service/<hostname> so the network
# is only hit once per host. This covers enterprise GitHub/GitLab/Gitea
# instances with non-obvious hostnames.

set -u

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPTS}/lib/pr-cache.sh"
source "${SCRIPTS}/lib/worktree.sh"
source "${SCRIPTS}/lib/tmux-literal.sh"

ICON_GITHUB=$'\xef\x82\x9b'   # U+F09B  nf-fa-github
ICON_GITLAB=$'\xef\x8a\x96'   # U+F296  nf-fa-gitlab
ICON_BITBUCKET=$'\xef\x85\xb1' # U+F171  nf-fa-bitbucket
ICON_GITEA=$'\xef\x8c\xb9'    # U+F339  nf-md-tea
ICON_GENERIC=$'\xee\x82\xa0'  # U+E0A0  nf-pl-branch

pane_path=$(tmux display-message -p -F '#{pane_current_path}' 2>/dev/null || true)
[[ -n "${pane_path:-}" && -d "$pane_path" ]] || pane_path="$HOME"

branch=$(cd "$pane_path" && git rev-parse --abbrev-ref HEAD 2>/dev/null || true)

if [[ -n "$branch" ]]; then
  remote_url=$(cd "$pane_path" && git remote get-url origin 2>/dev/null || true)
  # Extract scheme and hostname (preserving port) from SSH or HTTP(S) remote URLs.
  # SSH:   git@host:path  → scheme=https, host=host  (port unknown, assume standard)
  # HTTP:  http://host:port/path → scheme=http, host=host:port
  # HTTPS: https://host/path    → scheme=https, host=host
  if [[ "$remote_url" == git@* ]]; then
    scheme="https"
    authority="${remote_url#git@}"; authority="${authority%%:*}"
  elif [[ "$remote_url" == http://* ]]; then
    scheme="http"
    authority="${remote_url#http://}"; authority="${authority%%/*}"
  elif [[ "$remote_url" == https://* ]]; then
    scheme="https"
    authority="${remote_url#https://}"; authority="${authority%%/*}"
  else
    scheme="https"; authority=""
  fi
  # A URL can hold a user and a password. They are no part of the host's name, and
  # must not get into the name of its cache file.
  hostname="${authority##*@}"

  # Fast path: well-known hostnames and explicit env var lists
  icon=""
  if [[ "$hostname" == "github.com" ]]; then
    icon="$ICON_GITHUB"
  fi

  if [[ -z "$icon" ]]; then
    case "$hostname" in
      *gitlab*)    icon="$ICON_GITLAB" ;;
      *bitbucket*) icon="$ICON_BITBUCKET" ;;
      *gitea*)     icon="$ICON_GITEA" ;;
    esac
  fi

  # Slow path: probe service API for unknown hostnames, cache result per host
  if [[ -z "$icon" && -n "$hostname" ]]; then
    cache_dir="${HOME}/.cache/tmux-git-service"
    cache_file="${cache_dir}/${hostname//[:\/]/_}"
    mkdir -p "$cache_dir"

    if [[ -f "$cache_file" ]]; then
      cached_service=$(cat "$cache_file")
    else
      cached_service="generic"
      base="${scheme}://${authority}"
      if curl -sf --max-time 3 "${base}/api/v3/meta" 2>/dev/null \
          | grep -qE '"github_services_sha"|"installed_version"'; then
        cached_service="github"
      elif curl -sf --max-time 3 "${base}/api/v4/version" 2>/dev/null \
          | grep -q '"version"'; then
        cached_service="gitlab"
      elif curl -sf --max-time 3 "${base}/api/v1/version" 2>/dev/null \
          | grep -q '"version"'; then
        cached_service="gitea"
      fi
      printf '%s' "$cached_service" > "$cache_file"
    fi

    case "$cached_service" in
      github)    icon="$ICON_GITHUB" ;;
      gitlab)    icon="$ICON_GITLAB" ;;
      gitea)     icon="$ICON_GITEA" ;;
      *)         icon="$ICON_GENERIC" ;;
    esac
  fi

  [[ -z "$icon" ]] && icon="$ICON_GENERIC"
else
  icon=""
fi

# Derive main worktree (repo root) name for the @git_repo_cache pill.
# git worktree list always prints the main tree first; its basename is
# the repo name regardless of which worktree the pane is currently in.
if [[ -n "$branch" ]]; then
  main_wt_path=$(delta_main_worktree "$pane_path")
  repo="${main_wt_path##*/}"
else
  repo=""
fi

# Fetch the current branch's PR number + title (if any) for their own status
# pills. Title falls back to the raw branch name when there's no open PR,
# since a real title is far more readable than a dash-separated branch slug.
pr_number=""
pr_title=""
pr_author=""
if [[ -n "$branch" ]] && command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  # An existing entry is used however old it is: refreshing it is
  # tmux-pr-status-refresh.sh's job, and a rewrite from here would drop the
  # state and icons and make the entry look fresh to that script.
  if [[ -f $(pr_cache_file "$pane_path" "$branch") ]]; then
    cached=$(pr_cache_read "$pane_path" "$branch")
    pr_number=$(printf '%s' "$cached" | jq -r '.pr_number // empty')
    pr_title=$(printf '%s' "$cached" | jq -r "$DELTA_JQ_CLEAN"'.title | clean')
    pr_author=$(printf '%s' "$cached" | jq -r "$DELTA_JQ_CLEAN"'.author | clean')
  else
    # Cache miss: tmux-pr-status-refresh.sh is the primary writer, but
    # do a minimal one-off fetch so a brand-new session isn't left blank.
    # It will normally be overwritten with the full record within the same
    # refresh cycle (both scripts are triggered by the same hook).
    pr_json=$(cd "$pane_path" && gh pr view --json number,title,url,author 2>/dev/null || true)
    if [[ -n "$pr_json" ]]; then
      pr_number=$(printf '%s' "$pr_json" | jq -r '.number // empty')
      pr_title=$(printf '%s' "$pr_json" | jq -r "$DELTA_JQ_CLEAN"'.title | clean')
      pr_url=$(printf '%s' "$pr_json" | jq -r '.url // empty')
      pr_author=$(printf '%s' "$pr_json" | jq -r "$DELTA_JQ_CLEAN"'.author.login | clean')
    fi
    pr_cache_write "$pane_path" "$branch" "$(jq -n \
      --argjson pr_number "${pr_number:-null}" \
      --arg title "${pr_title:-}" \
      --arg url "${pr_url:-}" \
      --arg author "${pr_author:-}" \
      --argjson updated_at "$(date +%s)" \
      '{pr_number: $pr_number, title: $title, url: $url, author: $author, updated_at: $updated_at}')"
  fi
fi

if [[ -z "$pr_title" ]]; then
  pr_title="$branch"
fi


# Determine session type: folder (no git), git-main (main worktree), or worktree (linked).
if [[ -z "$branch" ]]; then
  session_type="folder"
else
  actual_wt=$(cd "$pane_path" && git rev-parse --show-toplevel 2>/dev/null || true)
  if [[ "$actual_wt" == "$main_wt_path" ]]; then
    session_type="git-main"
  else
    session_type="worktree"
  fi
fi

current_session=$(delta_tmux_arg "$(tmux display-message -p '#S' 2>/dev/null || true)")
prev_session_type=""
[[ -n "$current_session" ]] && prev_session_type=$(tmux show-option -t "$current_session" -qv @session_type 2>/dev/null || true)

# Before the comparison below, since the options hold them like this too.
branch=$(delta_tmux_text "$branch")
repo=$(delta_tmux_text "$repo")
pr_title=$(delta_tmux_text "$pr_title")
pr_author=$(delta_tmux_text "$pr_author")

prev_branch=$(tmux show-option -gqv @git_branch_cache)
prev_icon=$(tmux show-option -gqv @git_icon_cache)
prev_repo=$(tmux show-option -gqv @git_repo_cache)
prev_pr_number=$(tmux show-option -gqv @git_pr_number_cache)
prev_pr_title=$(tmux show-option -gqv @git_pr_title_cache)
prev_pr_author=$(tmux show-option -gqv @git_pr_author_cache)

if [[ "$branch" != "$prev_branch" || "$icon" != "$prev_icon" || "$repo" != "$prev_repo" || "$pr_number" != "$prev_pr_number" || "$pr_title" != "$prev_pr_title" || "$pr_author" != "$prev_pr_author" || "$session_type" != "$prev_session_type" ]]; then
  tmux set-option -g @git_branch_cache    "$(delta_tmux_arg "$branch")"
  tmux set-option -g @git_icon_cache      "$icon"
  tmux set-option -g @git_repo_cache      "$(delta_tmux_arg "$repo")"
  tmux set-option -g @git_pr_number_cache "$pr_number"
  tmux set-option -g @git_pr_title_cache  "$(delta_tmux_arg "$pr_title")"
  tmux set-option -g @git_pr_author_cache "$(delta_tmux_arg "$pr_author")"
  [[ -n "$current_session" ]] && tmux set-option -t "$current_session" @session_type "$session_type" 2>/dev/null || true
  tmux refresh-client -S 2>/dev/null || true
fi
