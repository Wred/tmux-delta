#!/usr/bin/env bash
# tmux-pr-status-refresh.sh
#
# Updates @pr_icons per tmux session, showing GitHub PR status for the branch
# checked out in each session's active pane.
#
# Triggered by tmux hooks on session/pane/window switch and by the hidden #()
# in status-right that runs on every status-interval tick. Results are cached
# in ~/.cache/tmux-pr-status/ (TTL: 60 s) to avoid hammering the GitHub API.
#
# Per-session @pr_icons is set via `set-option -t <session>` (not -g), so it
# resolves correctly per-session inside the #{S/n:...} format iterator.
#
# CI status is sorted here from the PR's statusCheckRollup: GitHub Actions check
# runs and commit statuses. Not with `gh pr checks --json`, which gh 2.46 lacks.
#
# Icon key (Nerd Font FontAwesome range, 3-byte UTF-8):
#   pencil       U+F040  — draft PR (muted grey)
#   eye          U+F06E  — ready for review, no decision yet (sky blue)
#   check        U+F00C  — PR approved (green)
#   refresh      U+F021  — changes requested (orange)
#   check-circle U+F058  — CI passing (green, distinct from plain check)
#   times-circle U+F057  — CI failing (red)
#   clock-o      U+F017  — CI checks pending / in progress (yellow)

set -u

# Nerd Font FontAwesome icons (BMP U+F000–U+F2FF, 3-byte UTF-8)
ICON_DRAFT=$'\xef\x81\x80'     # U+F040  nf-fa-pencil
ICON_READY=$'\xef\x81\xae'     # U+F06E  nf-fa-eye
ICON_APPROVED=$'\xef\x80\x8c'  # U+F00C  nf-fa-check
ICON_CHANGES=$'\xef\x80\xa1'   # U+F021  nf-fa-refresh
ICON_CI_PASS=$'\xef\x81\x98'   # U+F058  nf-fa-check-circle
ICON_CI_FAIL=$'\xef\x81\x97'   # U+F057  nf-fa-times-circle
ICON_CI_PEND=$'\xef\x80\x97'   # U+F017  nf-fa-clock-o
ICON_MERGED=$'\xef\x90\x99'    # U+F419  nf-oct-git-merge

# PR status colors — configurable via @tmux_delta_color_pr_* tmux options.
# tmux-delta.tmux seeds these (matching catppuccin's active flavor when
# catppuccin/tmux is loaded, else Catppuccin Mocha defaults) on plugin load.
COLOR_GREEN=$(tmux show-option -gqv @tmux_delta_color_pr_green 2>/dev/null)
COLOR_RED=$(tmux show-option -gqv @tmux_delta_color_pr_red 2>/dev/null)
COLOR_PEACH=$(tmux show-option -gqv @tmux_delta_color_pr_peach 2>/dev/null)
COLOR_MUTED=$(tmux show-option -gqv @tmux_delta_color_pr_muted 2>/dev/null)   # overlay0 — visually muted for draft
COLOR_SKY=$(tmux show-option -gqv @tmux_delta_color_pr_sky 2>/dev/null)       # sky — ready for review, awaiting decision
COLOR_LAVENDER=$(tmux show-option -gqv @tmux_delta_color_pr_lavender 2>/dev/null) # lavender — PR merged
: "${COLOR_GREEN:=#a6e3a1}"
: "${COLOR_RED:=#f38ba8}"
: "${COLOR_PEACH:=#fab387}"
: "${COLOR_MUTED:=#6c7086}"
: "${COLOR_SKY:=#89dceb}"
: "${COLOR_LAVENDER:=#b4befe}"

CACHE_TTL=60   # seconds between GitHub API re-fetches per session+branch

# One of none | failing | pending | passing, from `gh pr view --json
# statusCheckRollup`. As `gh pr checks` sorts them, but a cancelled run and a
# failed startup are failures. Of runs with one name and workflow only the latest
# counts; one that has not started yet is the latest.
JQ_CI_STATUS='
  (.statusCheckRollup // []) |
  (map(select(.__typename == "CheckRun"))
   | group_by([.workflowName, .name])
   | map(max_by(.startedAt // "" | if . == "" or startswith("0001") then "9" else . end)))
  + map(select(.__typename != "CheckRun"))
  | map(
      (if .__typename != "CheckRun" then .state
       elif .status == "COMPLETED" then .conclusion
       else .status end)
      | if IN("SUCCESS", "NEUTRAL", "SKIPPED") then "passing"
        elif IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE") then "failing"
        else "pending" end)
  | if length == 0 then "none"
    elif index("failing") then "failing"
    elif index("pending") then "pending"
    else "passing" end
'

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPTS}/lib/pr-cache.sh"
source "${SCRIPTS}/lib/worktree.sh"
source "${SCRIPTS}/lib/tmux-literal.sh"

# Bail early if required tools are absent
command -v gh  >/dev/null 2>&1 || exit 0
command -v jq  >/dev/null 2>&1 || exit 0
command -v git >/dev/null 2>&1 || exit 0

# compute_pr_icons <pane_path> <branch>
# Prints a tmux-format icon string (may be empty). Writes result to cache.
compute_pr_icons() {
  local pane_path="$1" branch="$2"

  # Return cached value if still fresh
  local age
  age=$(pr_cache_age "$pane_path" "$branch")
  if [[ $age -lt $CACHE_TTL ]]; then
    local cached
    cached=$(pr_cache_read "$pane_path" "$branch")
    # An entry without icons is tmux-git-status-refresh.sh's minimal one:
    # replace it however new it is.
    if printf '%s' "$cached" | jq -e 'has("icons")' >/dev/null 2>&1; then
      printf '%s|%s' \
        "$(printf '%s' "$cached" | jq -r '.pr_number // ""')" \
        "$(printf '%s' "$cached" | jq -r '.icons // ""')"
      return
    fi
  fi

  # ── Fetch PR state and CI checks, in one call ──────────────────────────────
  local tmp_err pr_json pr_err
  local fields=isDraft,reviewDecision,number,title,url,state,author
  tmp_err=$(mktemp)
  pr_json=$(cd "$pane_path" && gh pr view --json "$fields,statusCheckRollup" 2>"$tmp_err")
  pr_err=$(cat "$tmp_err" 2>/dev/null || true)
  # A token that may not read checks is refused the whole query.
  if [[ -z "$pr_json" && "$pr_err" == *"not accessible"* ]]; then
    pr_json=$(cd "$pane_path" && gh pr view --json "$fields" 2>"$tmp_err")
    pr_err=$(cat "$tmp_err" 2>/dev/null || true)
  fi
  rm -f "$tmp_err"

  if [[ -z "$pr_json" ]]; then
    # Offline and rate-limited give the same empty output as "no PR". Only
    # gh saying so may replace the entry; otherwise keep what we had.
    if [[ "$pr_err" != *"no pull requests found"* ]]; then
      local kept
      kept=$(pr_cache_read "$pane_path" "$branch")
      printf '%s' "$kept" | jq -j '"\(.pr_number // "")|\(.icons // "")"' 2>/dev/null
      return
    fi
    pr_cache_write "$pane_path" "$branch" "$(jq -n --argjson updated_at "$(date +%s)" \
      '{pr_number: null, title: "", url: "", is_draft: false, author: "",
        review_decision: "", ci_status: "none", icons: "", updated_at: $updated_at}')"
    return
  fi

  local is_draft review_decision pr_number title url state author
  is_draft=$(printf '%s' "$pr_json"        | jq -r '.isDraft       // false')
  review_decision=$(printf '%s' "$pr_json" | jq -r '.reviewDecision // ""')
  pr_number=$(printf '%s' "$pr_json"       | jq -r '.number        // ""')
  title=$(printf '%s' "$pr_json"           | jq -r '.title        // ""')
  url=$(printf '%s' "$pr_json"             | jq -r '.url          // ""')
  state=$(printf '%s' "$pr_json"           | jq -r '.state        // ""')
  author=$(printf '%s' "$pr_json"          | jq -r '.author.login // ""')

  local ci_status
  ci_status=$(printf '%s' "$pr_json" | jq -r "$JQ_CI_STATUS")

  # ── Build icon string ───────────────────────────────────────────────────────
  local icons=""

  if [[ "$state" == "MERGED" ]]; then
    icons+="#[fg=${COLOR_LAVENDER}]${ICON_MERGED}#[fg=default] "
  elif [[ "$is_draft" == "true" ]]; then
    icons+="#[fg=${COLOR_MUTED}]${ICON_DRAFT}#[fg=default] "
  else
    case "$review_decision" in
      ""|REVIEW_REQUIRED)
        icons+="#[fg=${COLOR_SKY}]${ICON_READY}#[fg=default] " ;;
      APPROVED)
        icons+="#[fg=${COLOR_GREEN}]${ICON_APPROVED}#[fg=default] " ;;
      CHANGES_REQUESTED)
        icons+="#[fg=${COLOR_PEACH}]${ICON_CHANGES}#[fg=default] " ;;
    esac
  fi

  case "$ci_status" in
    passing) icons+="#[fg=${COLOR_GREEN}]${ICON_CI_PASS}#[fg=default]" ;;
    failing) icons+="#[fg=${COLOR_RED}]${ICON_CI_FAIL}#[fg=default]" ;;
    pending) icons+="#[fg=${COLOR_PEACH}]${ICON_CI_PEND}#[fg=default]" ;;
  esac

  # Trim trailing space (when a review icon was added but CI is none/unknown)
  icons="${icons% }"

  local json
  json=$(jq -n \
    --argjson pr_number "${pr_number:-null}" \
    --arg title "$title" \
    --arg url "$url" \
    --argjson is_draft "$is_draft" \
    --arg review_decision "$review_decision" \
    --arg ci_status "$ci_status" \
    --arg state "$state" \
    --arg icons "$icons" \
    --arg author "$author" \
    --argjson updated_at "$(date +%s)" \
    '{pr_number: $pr_number, title: $title, url: $url, is_draft: $is_draft,
      review_decision: $review_decision, ci_status: $ci_status, state: $state,
      icons: $icons, author: $author, updated_at: $updated_at}')
  pr_cache_write "$pane_path" "$branch" "$json"

  printf '%s|%s' "$pr_number" "$icons"
}

# ── Main ────────────────────────────────────────────────────────────────────
# With --current: only refresh the session owning the active pane (for hooks).
# Without flag:   iterate all sessions (for the background daemon).

if [[ "${1:-}" == "--current" ]]; then
  sessions=$(tmux display-message -p -F '#{session_name}' 2>/dev/null || true)
else
  sessions=$(tmux list-sessions -F '#{session_name}' 2>/dev/null || true)
fi

# Each session is refreshed in its own backgrounded subshell so a slow
# `gh` round-trip for one session's PR (e.g. a slow GHE instance) doesn't
# hold up every other session behind it in a serial loop.
while IFS= read -r session; do
  [[ -z "$session" ]] && continue
  target=$(delta_tmux_arg "$session")

  (
    pane_path=$(tmux display-message -t "${session}:" -p -F '#{pane_current_path}' \
      2>/dev/null || true)
    [[ -n "${pane_path:-}" && -d "$pane_path" ]] || exit 0

    branch=$(cd "$pane_path" && git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    if [[ -z "$branch" || "$branch" == "HEAD" ]]; then
      prev=$(tmux show-option -t "$target" -qv @pr_icons 2>/dev/null || true)
      [[ -n "$prev" ]] && tmux set-option -t "$target" @pr_icons "" 2>/dev/null || true
      exit 0
    fi

    result=$(compute_pr_icons "$pane_path" "$branch")
    pr_number="${result%%|*}"
    icons="${result#*|}"
    # Handle old cache format (no pipe) or non-numeric prefix
    [[ "$pr_number" =~ ^[0-9]+$ ]] || pr_number=""

    prev=$(tmux show-option -t "$target" -qv @pr_icons 2>/dev/null || true)
    [[ "$icons" != "$prev" ]] && tmux set-option -t "$target" @pr_icons "$icons" 2>/dev/null || true

    if [[ -n "$pr_number" ]]; then
      expected_prefix="${pr_number}: "
      current_label=$(tmux show-option -t "$target" -qv @session_label 2>/dev/null || true)
      if [[ "$current_label" != "${expected_prefix}"* ]]; then
        # The option holds `##` for a `#` (delta_tmux_text).
        base_label="${current_label//[#][#]/#}"
        [[ "$base_label" =~ ^[0-9]+:\ (.*)$ ]] && base_label="${BASH_REMATCH[1]}"
        if [[ -z "$base_label" ]]; then
          main_tree=$(delta_main_worktree "$pane_path")
          if [[ -n "$main_tree" ]]; then
            repo_prefix=$(basename "$main_tree" | tr . _)
            base_label="${session#${repo_prefix}-}"
          fi
          [[ -z "$base_label" ]] && base_label="$session"
        fi
        (( ${#base_label} > 20 )) && base_label="${base_label:0:20}…"
        tmux set-option -t "$target" @session_label \
          "$(delta_tmux_arg "$(delta_tmux_text "${expected_prefix}${base_label}")")" 2>/dev/null || true
      fi
    fi
  ) &
done <<< "$sessions"

wait
tmux refresh-client -S 2>/dev/null || true
