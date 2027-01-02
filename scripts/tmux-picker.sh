#!/usr/bin/env zsh

# Unified tmux session picker with tabbed fzf interface.
# Tabs: Directories | Worktrees | Issues | PRs
# Non-git directories show only the Directories tab.
#
# Bound to @tmux_delta_picker_key (default: C-g) in tmux-delta.tmux.

SELF="${0:A}"
SCRIPTS="${SELF:h}"
export TMUX_PICKER="$SELF"

# Extra KEY=VALUE session env passed by non-interactive --spawn-* callers.
typeset -ga _spawn_env=()
_APEX_SPAWN=""

source "${SCRIPTS}/gwt.zsh"
source "${SCRIPTS}/lib/pr-cache.sh"
source "${SCRIPTS}/lib/agent-default.sh"
source "${SCRIPTS}/lib/session-mark.sh"
source "${SCRIPTS}/lib/run-shell.sh"
source "${SCRIPTS}/lib/fork-pr.sh"

# _run_status_refresh <session> <script> — through run-shell, in that session.
_run_status_refresh() {
	tmux run-shell -b -t "$1" "$(delta_quiet "${XDG_CACHE_HOME:-$HOME/.cache}/tmux-delta/run-shell.log" "$2" "$(delta_tmux_literal "$(delta_sh_quote "$SCRIPTS/$2")")")"
}

# ─── Folders in rows ─────────────────────────────────────────────────

# A row is one line, its key ends at a tab, and fzf takes escape sequences and
# other control characters out of it. A folder with any of them in its name
# cannot be in a row: what is left could name another folder. So no list has it.
_NOT_IN_A_ROW='*[[:cntrl:]]*'
_fits_row() { [[ $1 != ${~_NOT_IN_A_ROW} ]] }

# `<name>:<path>` for each session, and an empty line for one whose path does not
# fit a row. tmux has to tell: in its list a newline has already cut the path.
_session_rows() {
	LC_ALL=C.UTF-8 tmux list-sessions -F "#{?#{m:$_NOT_IN_A_ROW,#{session_path}},,#{session_name}:#{session_path}}" 2>/dev/null
}

# ─── Directory history ───────────────────────────────────────────────

_HIST_FILE="${XDG_CACHE_HOME:-$HOME/.cache}/tmux/sessionizer-history"
mkdir -p "${_HIST_FILE:h}"

_record_dir_history() {
	# Not `path`: in zsh that name is PATH, here and in _open_finder.
	local dir="$1"
	# A newline would leave a line that names another folder.
	_fits_row "$dir" || return 0
	local -a lines=("$dir")
	if [[ -f $_HIST_FILE ]]; then
		while IFS= read -r line; do
			[[ $line == $dir ]] && continue
			[[ -d $line ]] || continue
			lines+=("$line")
			(( ${#lines} >= 50 )) && break
		done < "$_HIST_FILE"
	fi
	printf '%s\n' "${lines[@]}" >| "$_HIST_FILE"
}

# ─── GitHub auth helpers ─────────────────────────────────────────────

_gh_repo_host() {
	local remote_url
	remote_url=$(git remote get-url origin 2>/dev/null) || return 1
	# Extract hostname from SSH (git@host:...) or HTTPS (https://host/...) remotes
	if [[ $remote_url =~ '^git@([^:]+):' ]]; then
		echo "${match[1]}"
	elif [[ $remote_url =~ '^https?://([^/]+)/' ]]; then
		echo "${match[1]}"
	fi
}

_gh_check_auth() {
	local host
	host=$(_gh_repo_host 2>/dev/null)
	if [[ -n $host ]]; then
		if ! gh auth status --hostname "$host" >/dev/null 2>&1; then
			printf '\t\033[31mgh not authenticated for %s — run: gh auth login --hostname %s\033[0m\n' "$host" "$host"
			return 1
		fi
	elif ! gh auth status >/dev/null 2>&1; then
		printf '\t\033[31mgh not authenticated — run: gh auth login\033[0m\n'
		return 1
	fi
	return 0
}

# ─── List generators (called by fzf reload) ─────────────────────────

_list_sessions() {
	local active_paths=$(_session_rows | cut -d: -f2-)
	_session_rows \
		| while IFS= read -r line; do
			[[ -n $line ]] || continue
			# Not `read` into two: it would drop a ':' that ends the path.
			local session_name=${line%%:*} session_path=${line#*:}
			printf 'session:%s:%s\t\033[33m%s\033[0m\n' "$session_name" "$session_path" "${session_path:h:t}/${session_path:t}"
		done
	if [[ -f $_HIST_FILE ]]; then
		while IFS= read -r dir; do
			_fits_row "$dir" && [[ -d $dir ]] || continue
			print -r -- "$active_paths" | grep -qxF "$dir" && continue
			local label="${dir:h:t}/${dir:t}"
			printf 'dir:%s\t%s\n' "$dir" "$label"
		done < "$_HIST_FILE"
	fi
}

_list_dirs() {
	local directories=${TMUX_SESSIONIZER_SEARCH_DIRS:-"$HOME/work"}
	local extra_dirs=${TMUX_SESSIONIZER_EXTRA_DIRS:-""}
	local active_paths=$(_session_rows | cut -d: -f2-)
	{ find $directories -mindepth 2 -maxdepth 2 -type d -print0; printf '%s\0' ${=extra_dirs}; } \
		| while IFS= read -r -d '' dir; do
			_fits_row "$dir" || continue
			local label="${dir:h:t}/${dir:t}"
			if print -r -- "$active_paths" | grep -qxF "$dir" 2>/dev/null; then
				printf 'dir:%s\t\033[33m%s\033[0m\n' "$dir" "$label"
			else
				printf 'dir:%s\t%s\n' "$dir" "$label"
			fi
		done
}

_list_worktrees() {
	local active_paths=$(_session_rows | cut -d: -f2-)
	delta_worktrees | while IFS= read -r line; do
		local branch=${line%%$'\t'*}
		local wt_path=${line#*$'\t'}
		# delta_worktrees leaves out most paths with a newline. One that goes on
		# with a line like git's own (`HEAD …`) still comes through, cut.
		_fits_row "$wt_path" || continue
		local folder=${wt_path:t}
		# Neither a bare repo nor a submodule's main worktree has a .git in it.
		[[ -n $branch ]] || { [[ -e $wt_path/.git || $(git -C "$wt_path" rev-parse --is-bare-repository 2>/dev/null) != true ]] && branch='(detached)' || branch='(bare)' }
		if print -r -- "$active_paths" | grep -qxF "$wt_path" 2>/dev/null; then
			printf 'wt:%s\t\033[33m%s  \033[2m%s\033[0m\n' "$wt_path" "$branch" "$folder"
		else
			printf 'wt:%s\t%s  \033[2m%s\033[0m\n' "$wt_path" "$branch" "$folder"
		fi
	done
}

_list_issues() {
	_gh_check_auth || return
	local mine_only="$1"
	local -a gh_args=(--state open --limit 1000 --json number,title,labels,assignees)
	[[ $mine_only == mine ]] && gh_args+=(--author "@me")
	local issues_json
	issues_json=$(gh issue list "${gh_args[@]}" 2>/dev/null)
	if [[ -z $issues_json || $issues_json == "[]" ]]; then
		if [[ $mine_only == mine ]]; then
			printf '\t\033[2mNo open issues authored by you\033[0m\n'
		else
			printf '\t\033[2mNo open issues\033[0m\n'
		fi
		return
	fi

	local active_paths=$(tmux list-sessions -F '#{session_path}' 2>/dev/null || true)
	local -a active_issue_nums=()
	while IFS= read -r wt_line; do
		local branch=${wt_line%%$'\t'*}
		local wt_path=${wt_line#*$'\t'}
		if [[ $branch =~ -issue-([0-9]+)$ ]]; then
			local num=$match[1]
			print -r -- "$active_paths" | grep -qxF "$wt_path" 2>/dev/null && active_issue_nums+=($num)
		fi
	done < <(delta_worktrees)

	print -r -- "$issues_json" | jq -r "$DELTA_JQ_CLEAN"'
		.[] |
		(.labels | map(.name | clean) | join(",")) as $labels |
		(.assignees | map("@" + .login | clean) | join(",")) as $assignees |
		(if $labels == "" then "" else "  [2m[\($labels)][0m" end) as $labels_col |
		(if $assignees == "" then "" else "  [2m\($assignees)[0m" end) as $assignees_col |
		"issue:\(.number)\t#\(.number)  \(.title | clean)\($labels_col)\($assignees_col)"
	' | while IFS= read -r line; do
		local num=${line#issue:}
		num=${num%%$'\t'*}
		if (( ${active_issue_nums[(Ie)$num]} )); then
			local key=${line%%$'\t'*}
			local display=${line#*$'\t'}
			printf '%s\t\033[33m%s\033[0m\n' "$key" "$display"
		else
			printf '%s\n' "$line"
		fi
	done
}

# A PR goes by its number, in the rows and in all that follows from one: its branch
# can have the name of another PR's, of one of yours, or of a number.
#
# `local_branch`, for jq, is the branch a PR is opened in here. That is its own only
# if it is a branch of $here, the repo `origin` is. isCrossRepository does not say: gh
# can list the PRs of an `upstream`, and a branch of that one is not in origin.
_PR_FIELDS=number,headRefName,headRepository,headRepositoryOwner,url
_JQ_PR='def from_here: ("\(.headRepositoryOwner.login)/\(.headRepository.name)" | ascii_downcase) == $here;
	def local_branch: if from_here then .headRefName else "fork-pr-\(.number)" end;
'

# _repo_of_url <url> — its last two parts, `owner/name`, in lower case.
_repo_of_url() {
	local url=${${${1%/}%.git}:l}
	local owner=${url%/*}
	print -r -- "${owner##*[:/]}/${url##*/}"
}
# _origin_repo <url of a PR> — the repo `origin` is, in the same way. If that is not
# the one with the PR, GitHub is asked: after a rename, origin can have the old name.
_origin_repo() {
	local now host=${${1#*://}%%/*} repo=$(_repo_of_url "$(git remote get-url origin 2>/dev/null)")
	if [[ $repo != "$(_repo_of_url "${1%/pull/*}")" ]]; then
		now=$(gh repo view "$host/$repo" --json nameWithOwner --jq .nameWithOwner 2>/dev/null)
		repo=${${now:l}:-$repo}
	fi
	print -r -- "$repo"
}
# _here_for <PRs, as JSON> — _origin_repo, for a list.
_here_for() { _origin_repo "$(print -r -- "$1" | jq -r '.[0].url // empty')" }

# _mark_active — of rows `<branch here><TAB><key><TAB><text>`, the last two, in
# yellow where a session is open for a worktree of that branch.
_mark_active() {
	local line active_paths=$(tmux list-sessions -F '#{session_path}' 2>/dev/null || true)
	local -A active_branches=()
	while IFS= read -r line; do
		print -r -- "$active_paths" | grep -qxF "${line#*$'\t'}" 2>/dev/null && active_branches[${line%%$'\t'*}]=1
	done < <(delta_worktrees)
	while IFS= read -r line; do
		local branch=${line%%$'\t'*} row=${line#*$'\t'}
		if (( ${+active_branches[$branch]} )); then
			printf '%s\t\033[33m%s\033[0m\n' "${row%%$'\t'*}" "${row#*$'\t'}"
		else
			printf '%s\n' "$row"
		fi
	done
}

_list_prs_closed() {
	_gh_check_auth || return
	local prs_json
	prs_json=$(gh pr list --state closed --limit 1000 \
		--json number,title,author,mergedAt 2>/dev/null)
	if [[ -z $prs_json || $prs_json == "[]" ]]; then
		printf '\t\033[2mNo closed PRs\033[0m\n'
		return
	fi

	print -r -- "$prs_json" | jq -r "$DELTA_JQ_CLEAN"'
		.[] |
		(.author.login | clean) as $author |
		(if .mergedAt != null then "  [32m⎇ merged[0m"
		 else "  [31m✗ closed[0m" end) as $status |
		"pr:\(.number)\t#\(.number)  \(.title | clean)  [2m@\($author)[0m\($status)"
	'
}

_list_prs_ready() {
	_gh_check_auth || return
	local prs_json
	prs_json=$(gh pr list --state open --limit 1000 \
		--json "$_PR_FIELDS,title,author,isDraft,reviewDecision,statusCheckRollup" 2>/dev/null)
	if [[ -z $prs_json || $prs_json == "[]" ]]; then
		printf '\t\033[2mNo open PRs\033[0m\n'
		return
	fi

	local filtered
	filtered=$(print -r -- "$prs_json" | jq -r --arg here "$(_here_for "$prs_json")" "$DELTA_JQ_CLEAN$_JQ_PR"'
		.[] |
		select(
			.isDraft == false and
			.reviewDecision != "APPROVED" and
			(.statusCheckRollup | length > 0) and
			(.statusCheckRollup | all(
				if .__typename == "CheckRun" then
					.conclusion != null and
					(.conclusion | IN("FAILURE", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE") | not)
				elif .__typename == "StatusContext" then .state == "SUCCESS"
				else true end
			))
		) |
		(.author.login | clean) as $author |
		(if .reviewDecision == "CHANGES_REQUESTED" then "  [31m✗[0m"
		 else "" end) as $review |
		"\(local_branch)\tpr:\(.number)\t#\(.number)  \(.title | clean)  [2m@\($author)[0m\($review)"
	')

	if [[ -z $filtered ]]; then
		printf '\t\033[2mNo PRs ready for review\033[0m\n'
		return
	fi

	print -r -- "$filtered" | _mark_active
}

_list_prs() {
	_gh_check_auth || return
	local prs_json
	prs_json=$(gh pr list --state open --limit 1000 \
		--json "$_PR_FIELDS,title,author,isDraft,reviewDecision" 2>/dev/null)
	if [[ -z $prs_json || $prs_json == "[]" ]]; then
		printf '\t\033[2mNo open PRs\033[0m\n'
		return
	fi

	print -r -- "$prs_json" | jq -r --arg here "$(_here_for "$prs_json")" "$DELTA_JQ_CLEAN$_JQ_PR"'
		.[] |
		(.author.login | clean) as $author |
		(if .isDraft then "[2m[draft][0m " else "" end) as $draft |
		(if .reviewDecision == "APPROVED" then "  [32m✓[0m"
		 elif .reviewDecision == "CHANGES_REQUESTED" then "  [31m✗[0m"
		 else "" end) as $review |
		"\(local_branch)\tpr:\(.number)\t#\(.number)  \($draft)\(.title | clean)  [2m@\($author)[0m\($review)"
	' | _mark_active
}

# ─── Tab header ──────────────────────────────────────────────────────

_tab_header() {
	local active=$1
	local reset=$'\033[0m'
	local on=$'\033[1;7m'
	local off=$'\033[2m'
	local s d w i p c r
	[[ $active == sessions ]]  && s=$on || s=$off
	[[ $active == dirs ]]      && d=$on || d=$off
	[[ $active == worktrees ]] && w=$on || w=$off
	[[ $active == issues ]]    && i=$on || i=$off
	[[ $active == prs ]]       && p=$on || p=$off
	[[ $active == closed ]]    && c=$on || c=$off
	[[ $active == ready ]]     && r=$on || r=$off
	local tabs repo_name=""
	if git rev-parse --git-dir &>/dev/null; then
		tabs="${s} s:Sessions ${reset}  ${d} f:Dirs ${reset}  ${i} i:Issues ${reset}  ${w} w:Worktrees ${reset}  ${p} p:PRs ${reset}  ${c} Closed PRs ${reset}  ${r} r:Ready ${reset}"
		local main_tree=$(delta_main_worktree)
		repo_name=${main_tree:t}
	else
		tabs="${s} s:Sessions ${reset}  ${d} f:Dirs ${reset}"
	fi
	local hints
	case $active in
		sessions)  hints="ctrl-x: delete · ctrl-e: open explorer · ctrl-o: open browser (git repos) · ctrl-h/l: switch" ;;
		worktrees) hints="ctrl-x: delete · ctrl-e: open explorer · ctrl-o: open browser · ctrl-h/l: switch" ;;
		issues)    hints="ctrl-a: autonomous · ctrl-y: toggle mine · ctrl-o: open browser · ctrl-h/l: switch" ;;
		prs)       hints="ctrl-o: open browser · ctrl-h/l: switch" ;;
		closed)    hints="ctrl-o: open browser · ctrl-h/l: switch" ;;
		ready)     hints="ctrl-a: review all · ctrl-o: open browser · ctrl-h/l: switch" ;;

		dirs)      hints="ctrl-e: open explorer · ctrl-h/l: switch" ;;
		*)         hints="ctrl-h/l: switch" ;;
	esac
	if [[ -n $repo_name ]]; then
		printf '%s\n%s\n\033[33m%s\033[0m' "$tabs" "$hints" "$repo_name"
	else
		printf '%s\n%s' "$tabs" "$hints"
	fi
}

# ─── fzf transform subcommands ──────────────────────────────────────

_switch_tab() {
	local tab=$1
	case $tab in
		sessions)  echo "change-prompt(  Sessions> )+reload($TMUX_PICKER --list-sessions)+transform-header($TMUX_PICKER --tab-header sessions)+clear-query" ;;
		dirs)      echo "change-prompt(  Directories> )+reload($TMUX_PICKER --list-dirs)+transform-header($TMUX_PICKER --tab-header dirs)+clear-query" ;;
		worktrees)
			local current_wt pos=1
			current_wt=$(git rev-parse --show-toplevel 2>/dev/null)
			if [[ -n $current_wt ]]; then
				local i=0
				while IFS= read -r line; do
					(( i++ ))
					[[ ${line%%$'\t'*} == "wt:${current_wt}" ]] && pos=$i && break
				done < <("$TMUX_PICKER" --list-worktrees 2>/dev/null)
			fi
			echo "change-prompt(  Worktrees> )+reload-sync($TMUX_PICKER --list-worktrees)+transform-header($TMUX_PICKER --tab-header worktrees)+clear-query+pos($pos)"
			;;
		issues)    echo "change-prompt(  Issues> )+reload-sync($TMUX_PICKER --list-issues)+transform-header($TMUX_PICKER --tab-header issues)+clear-query" ;;
		"issues-mine") echo "change-prompt(  Issues (mine)> )+reload-sync($TMUX_PICKER --list-issues mine)+transform-header($TMUX_PICKER --tab-header issues)+clear-query" ;;
		prs)       echo "change-prompt(  PRs> )+reload-sync($TMUX_PICKER --list-prs)+transform-header($TMUX_PICKER --tab-header prs)+clear-query" ;;
		closed)    echo "change-prompt(  Closed PRs> )+reload-sync($TMUX_PICKER --list-prs-closed)+transform-header($TMUX_PICKER --tab-header closed)+clear-query" ;;
		ready)     echo "change-prompt(  Ready> )+reload-sync($TMUX_PICKER --list-prs-ready)+transform-header($TMUX_PICKER --tab-header ready)+clear-query" ;;
	esac
}

_cycle_left() {
	if git rev-parse --git-dir &>/dev/null; then
		case "$1" in
			"  Sessions> ")    _switch_tab prs ;;
			"  Directories> ") _switch_tab sessions ;;
			"  Issues> ")      _switch_tab dirs ;;
			"  Issues (mine)> ") _switch_tab dirs ;;
			"  Worktrees> ")   _switch_tab issues ;;
			"  PRs> ")         _switch_tab worktrees ;;
			"  Closed PRs> ")  _switch_tab prs ;;
			"  Ready> ")       _switch_tab closed ;;
		esac
	else
		case "$1" in
			"  Sessions> ")    _switch_tab dirs ;;
			"  Directories> ") _switch_tab sessions ;;
		esac
	fi
}

_cycle_right() {
	if git rev-parse --git-dir &>/dev/null; then
		case "$1" in
			"  Sessions> ")    _switch_tab dirs ;;
			"  Directories> ") _switch_tab issues ;;
			"  Issues> ")      _switch_tab worktrees ;;
			"  Issues (mine)> ") _switch_tab worktrees ;;
			"  Worktrees> ")   _switch_tab prs ;;
			"  PRs> ")         _switch_tab closed ;;
			"  Closed PRs> ")  _switch_tab ready ;;
			"  Ready> ")       _switch_tab dirs ;;
		esac
	else
		case "$1" in
			"  Sessions> ")    _switch_tab dirs ;;
			"  Directories> ") _switch_tab sessions ;;
		esac
	fi
}

_on_enter() {
	case "$1" in
		"  Sessions> ")    echo "become(printf '%s\n%s' select {s1})" ;;
		"  Directories> ") echo "become(printf '%s\n%s' select {s1})" ;;
		"  Worktrees> ")   echo "become(printf '%s\n%s\n%s' select {s1} {q})" ;;
		"  Issues> ")      echo "become(printf '%s\n%s' interactive {1})" ;;
		"  Issues (mine)> ") echo "become(printf '%s\n%s' interactive {1})" ;;
		"  PRs> ")         echo "become(printf '%s\n%s' select {1})" ;;
		"  Closed PRs> ")  echo "become(printf '%s\n%s' select {1})" ;;
		"  Ready> ")       echo "become(printf '%s\n%s' select {1})" ;;
	esac
}

_on_ctrl_a() {
	case "$1" in
	"  Issues> ") echo "become(printf '%s\n%s' autonomous {1})" ;;
	"  Issues (mine)> ") echo "become(printf '%s\n%s' autonomous {1})" ;;
	"  Ready> ")  echo "become(printf 'review-all\n')" ;;
esac
}

_on_ctrl_y() {
	case "$1" in
		"  Issues> ")        _switch_tab issues-mine ;;
		"  Issues (mine)> ") _switch_tab issues ;;
	esac
}

_on_ctrl_x() {
	case "$1" in
		"  Sessions> ")  echo "execute($TMUX_PICKER --delete-session {s1})+abort" ;;
		"  Worktrees> ") echo "execute($TMUX_PICKER --delete-wt {s1})+abort" ;;
	esac
}

_on_ctrl_e() {
	case "$1" in
		"  Sessions> ")    echo "execute($TMUX_PICKER --open-finder {s1})+abort" ;;
		"  Directories> ") echo "execute($TMUX_PICKER --open-finder {s1})+abort" ;;
		"  Worktrees> ")   echo "execute($TMUX_PICKER --open-finder {s1})+abort" ;;
	esac
}

_open_finder() {
	local selected="$1"
	local dir
	case "$selected" in
		session:*)
			local rest="${selected#session:}"
			dir="${rest#*:}"
			;;
		dir:*)
			dir="${selected#dir:}"
			;;
		wt:*)
			dir="${selected#wt:}"
			;;
		*)
			return 0
			;;
	esac
	if [[ -d $dir ]]; then
		local opener
		[[ -x /usr/bin/open ]] && opener=/usr/bin/open || opener=xdg-open
		"$opener" "$dir"
	fi
}

# Hands the item back through become() rather than opening from an execute():
# execute()+abort left a failure with nowhere to be seen, since fzf was torn
# down before anything printed could be read. Coming back as a mode instead,
# the open runs after fzf is gone but while the popup is still up, so a failure
# can print there and wait to be dismissed.
_on_ctrl_o() {
	case "$1" in
		"  Sessions> "|"  Issues> "|"  Issues (mine)> "|"  PRs> "|"  Closed PRs> "|"  Ready> "|"  Worktrees> ")
			echo "become(printf '%s\n%s' browse {s1})" ;;
	esac
}

# Records why an open failed, for _browse_or_report to show in the popup once
# fzf has gone. Nothing is printed here: these run while fzf still owns the
# terminal, where a stray line would be overwritten or read as an action.
_picker_notify() {
	_picker_error=${(j: :)${(f)1}}
}

# Attempts the open with fzf already closed but the popup still alive, so a
# failure has somewhere to be read. The popup is `display-popup -EE`, which
# closes the moment this script exits — hence the wait for a keypress.
_browse_or_report() {
	_open_browser "$1" && return 0
	print -r -- ""
	print -r -- "  ⚠ ${_picker_error:-could not open that in a browser}"
	print -r -- ""
	print -rn -- "  press any key to close "
	read -k 1 2>/dev/null
	return 1
}

# _gh_url <dir> <gh ...> — resolve a URL, keeping gh's stderr so an
# unreachable host (VPN off, a GitHub Enterprise instance down for
# maintenance) explains itself instead of collapsing into an empty string.
# Leaves the url in _gh_url_out and the last stderr line in _gh_url_err.
_gh_url() {
	local dir="$1"; shift
	local out rc
	out=$(cd "$dir" && "$@" 2>&1); rc=$?
	_gh_url_out=; _gh_url_err=
	local -a lines
	lines=(${(f)out})
	if (( rc == 0 )) && [[ -n ${out//[[:space:]]/} ]]; then
		_gh_url_out=${lines[1]}
		return 0
	fi
	lines=(${(M)lines:#*[^[:space:]]*})
	_gh_url_err=${lines[-1]}
	return 1
}

# _open_gh_url <label> <dir> <gh ...>
_open_gh_url() {
	local label="$1" dir="$2"; shift 2
	if _gh_url "$dir" "$@"; then
		_open_url "$_gh_url_out" "$label"
	else
		_picker_notify "delta: cannot open $label — ${_gh_url_err:-gh returned no URL}"
		return 1
	fi
}

# True when there is no desktop to hand a URL to: an SSH session, or a Linux
# box with neither an X nor a Wayland display, or no xdg-open installed.
_is_headless() {
	[[ "$(uname)" == "Darwin" ]] && return 1
	[[ -n ${SSH_CONNECTION:-}${SSH_TTY:-} ]] && return 0
	[[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]] && return 0
	(( $+commands[xdg-open] )) || return 0
	return 1
}

# Copy text to the client's clipboard with OSC 52. Inside tmux, set-buffer -w
# lets tmux forward it (honours set-clipboard); the raw sequence on the tty
# covers plain terminals and is harmless if the popup swallows it. Payloads
# stay tiny — some terminals (Termux) abort OSC strings over ~8 KB.
_copy_to_clipboard() {
	local b64
	b64=$(printf '%s' "$1" | base64 | tr -d '\n') || return 1
	[[ -n $TMUX ]] && tmux set-buffer -w -- "$(delta_tmux_arg "$1")" 2>/dev/null
	printf '\033]52;c;%s\a' "$b64" >/dev/tty 2>/dev/null || return 1
}

# Headless fallback: show the URL (as an OSC 8 hyperlink plus plain text, so
# the terminal can make it clickable) and wait for a key. Runs inside the
# picker's own popup via fzf's execute(), which owns the tty.
_show_url_popup() {
	local url="$1"
	printf '\n  \033[1mOpen in your browser:\033[0m\n\n'
	printf '  \033]8;;%s\033\\\033[4;34m%s\033[0m\033]8;;\033\\\n' "$url" "$url"
	_copy_to_clipboard "$url" && printf '\n  \033[2mcopied to clipboard · press any key to close\033[0m\n' \
		|| printf '\n  \033[2mpress any key to close\033[0m\n'
	read -rsk1 </dev/tty 2>/dev/null
	return 0   # shown, not a failure: _browse_or_report would add an error popup
}

_open_url() {
	local url="$1" label="${2:-page}"
	if [[ -z $url ]]; then
		_picker_notify "delta: cannot open $label — no URL available"
		return 1
	fi
	if _is_headless; then
		_show_url_popup "$url"
	elif [[ "$(uname)" == "Darwin" ]]; then
		open "$url"
	else
		xdg-open "$url" &>/dev/null &
	fi
}

_browse_repo() {
	# Open PR if branch has one, otherwise open branch in browser
	local repo_path="$1"
	local branch="$2"
	local session_name="${3:-}"
	local url
	local pr_number
	# A cached PR number+url is safe to reuse even if stale — a PR's number
	# and url never change once assigned. Only fall back to a live `gh pr
	# view` when the cache has no PR on record yet (e.g. just opened, no
	# refresh cycle has run).
	local cached
	cached=$(pr_cache_read "$repo_path" "$branch")
	if [[ -n $cached ]]; then
		pr_number=$(printf '%s' "$cached" | jq -r '.pr_number // empty')
		[[ -n $pr_number ]] && url=$(printf '%s' "$cached" | jq -r '.url // empty')
	fi
	# A failing `gh pr view` here is ambiguous — the branch may simply have no
	# PR — so stay quiet and let the `gh browse` fallback below be the one that
	# reports, since it fails for exactly the same reason when the host is down.
	if [[ -z $pr_number ]]; then
		if _gh_url "$repo_path" gh pr view --json number,url --jq '"\(.number)\t\(.url)"'; then
			pr_number=${_gh_url_out%%$'\t'*}
			url=${_gh_url_out#*$'\t'}
		fi
	fi
	if [[ -z $pr_number && -n $session_name ]]; then
		local issue_number
		local id=$(delta_session_id "$session_name")
		[[ -z $id ]] || issue_number=$(tmux show-environment -t "$id" CODING_AGENT_ISSUE 2>/dev/null | sed 's/CODING_AGENT_ISSUE=//')
		if [[ -n $issue_number && $issue_number != -* ]]; then
			_gh_url "$repo_path" gh issue view "$issue_number" --json url --jq '.url' && url=$_gh_url_out
		fi
	fi
	if [[ -z $url ]]; then
		if _gh_url "$repo_path" gh browse --branch "$branch" --no-browser; then
			url=$_gh_url_out
		else
			_picker_notify "delta: cannot open $branch — ${_gh_url_err:-gh returned no URL}"
			return 1
		fi
	fi
	_open_url "$url" "$branch"
}

_open_browser() {
	local selected="$1"
	case "$selected" in
		issue:*) _open_gh_url "issue #${selected#issue:}" . gh issue view "${selected#issue:}" --json url --jq '.url' ;;
		pr:*)    _open_gh_url "PR #${selected#pr:}" . gh pr view "${selected#pr:}" --json url --jq '.url' ;;
		session:*)
			local rest="${selected#session:}"
			local session_name="${rest%%:*}"
			local repo_path="${rest#*:}"
			local branch=$(git -C "$repo_path" branch --show-current 2>/dev/null)
			[[ -n $branch ]] && _browse_repo "$repo_path" "$branch" "$session_name"
			;;
		dir:*)
			local repo_path="${selected#dir:}"
			local branch=$(git -C "$repo_path" branch --show-current 2>/dev/null)
			[[ -n $branch ]] && _browse_repo "$repo_path" "$branch"
			;;
		wt:*)
			local wt_path="${selected#wt:}"
			local branch=$(git -C "$wt_path" branch --show-current 2>/dev/null)
			[[ -n $branch ]] && _browse_repo "$wt_path" "$branch"
			;;
	esac
}

# ─── Shared confirm helper ──────────────────────────────────────────

# Applies extra KEY=VALUE session environment supplied by a non-interactive
# caller (tmux-apex.sh), so tmux-dev-layout.sh sees it before it launches the
# coding agent. Reads the _spawn_env array set by the --spawn-* subcommands.
_apply_spawn_env() {
	local session_name="$1" kv
	for kv in "${_spawn_env[@]}"; do
		[[ $kv == *=* ]] || continue
		tmux set-environment -t "$session_name" "${kv%%=*}" "$(delta_tmux_arg "${kv#*=}")"
	done
}

# Machine-readable handoff line so tmux-apex.sh learns the created session
# without having to re-derive the branch slug.
_report_spawn() {
	[[ -n $_APEX_SPAWN ]] || return 0
	printf 'apex-session\t%s\t%s\n' "$1" "$2"
}

# _add_agent_pane <session> <worktree> <role> <task> <manager> <model> <perm> <mode> <agent> <prompt> <issue> <pr>
#
# Adds an EXTRA agent pane to a session some other apex member already owns,
# instead of colliding with it. Unlike the first agent pane (created
# asynchronously inside a fresh session by tmux-dev-layout.sh, well after
# this process has already returned), this one is created right here,
# synchronously, so its pane id is known immediately and it can register
# itself with apex without any env-var round-trip.
_add_agent_pane() {
	local session="$1" worktree="$2" role="$3" task="$4" manager="$5"
	local model="$6" perm="$7" mode="$8" agent="${9:-$DELTA_DEFAULT_AGENT}" prompt="${10}"
	local issue="${11}" pr="${12}" name="${13:-$1}"

	# Idempotency: reuse an existing pane already doing this exact task
	# instead of splitting a duplicate one (e.g. re-triggering the same
	# review spawn twice).
	local p existing_task
	for p in ${(f)"$(tmux list-panes -t "$session" -F '#{pane_id}' 2>/dev/null)"}; do
		existing_task=$(tmux show-option -p -t "$p" -qv @apex_task 2>/dev/null)
		[[ -n $task && $existing_task == "$task" ]] || continue
		_report_spawn "${name}:${p}" "$worktree"
		return 0
	done

	local adapter="${SCRIPTS}/lib/agent-adapter.sh"
	source "${SCRIPTS}/lib/agent-launch.sh"
	source "${SCRIPTS}/lib/agent-prompts.sh"
	# An extra pane is as managed as a first pane: without the appended system
	# prompt it waits on a human who isn't coming, and it will happily merge its
	# own PR. tmux-dev-layout.sh gives the first pane in a fresh session exactly
	# this; this path used to pass an empty system prompt.
	local system
	system=$(delta_managed_prompt "$role" "$manager")
	local inner
	# Managed marker (last argument). Always set at this call site — both
	# callers already sit inside an `[[ -n $_APEX_SPAWN ]]` guard, so no human
	# path reaches this function; a human's own open goes through
	# tmux-dev-layout.sh, where the equivalent derivation from
	# CODING_AGENT_APEX_SESSION is the load-bearing one. The gate is kept for
	# defence in depth, so a future non-apex caller cannot silently inherit the
	# marker and turn prompt suggestions off in a pane a human types into (#45).
	inner=$(delta_agent_launch_cmd "${(q)agent}" "$model" "$perm" "$system" "$prompt" "$worktree" "$adapter" "" "${_APEX_SPAWN:+1}") || return 1

	local pane
	pane=$(tmux split-window -t "$session" -h -p $DELTA_AGENT_PANE_PCT_EXTRA \
		-c "$(delta_tmux_literal "$worktree")" -P -F '#{pane_id}' \
		direnv exec "$(delta_tmux_arg "$worktree")" zsh -ic "$inner")
	if [[ -z $pane ]]; then
		echo "Error: failed to create agent pane in session '$name'"
		return 1
	fi

	"${SCRIPTS}/tmux-apex.sh" _register-member "$pane" "$manager" "$role" "$task" "$worktree" \
		"$model" "$perm" "$mode" "$agent" "" "$issue" "$pr" >/dev/null 2>&1

	_report_spawn "${name}:${pane}" "$worktree"
}

_confirm() {
	local prompt="$1"
	# Non-interactive callers (tmux-apex.sh) have no tty: decline by default so
	# nothing ever blocks on stdin, unless they explicitly opted in.
	if [[ -n $TMUX_DELTA_ASSUME_YES ]]; then
		return 0
	fi
	if [[ ! -t 0 ]]; then
		echo "${prompt} [y/N] n  (non-interactive)"
		return 1
	fi
	read -q "reply?${prompt} [y/N] "
	echo
	[[ $reply == "y" ]]
}

# ─── Session / history delete (runs inside fzf execute) ────────────

_delete_session() {
	local raw="$1"
	case "$raw" in
		session:*)
			local rest="${raw#session:}"
			local session_name="${rest%%:*}"
			local session_path="${rest#*:}"
			# If the session is rooted in a linked git worktree, do the full
			# worktree delete (removes folder, branch, and session).
			# Resolve to the actual worktree root — session_path may be a
			# subdirectory if the active pane navigated away from the root.
			local wt_root main_tree passed_over=false
			# The x keeps a newline at the end of the root, which $(…) would cut:
			# the rest can be another folder. git answers with the real path, so a
			# symlink that fits a row can lead to one.
			wt_root=$(git -C "$session_path" rev-parse --show-toplevel 2>/dev/null && print -n x)
			wt_root=${wt_root%$'\n'x}
			# git answers for the repository around a .git it cannot read or use.
			! delta_git_dot "$session_path" || [[ -z $wt_root || $DELTA_GIT_DOT -ef $wt_root ]] || { wt_root="" passed_over=true }
			local check_path=${wt_root:-$session_path}
			if [[ $check_path == *$'\n'* ]]; then
				print -r -- "Not deleting ${(qqqq)check_path}: a folder with a newline in its name could be taken for another. Delete it by hand."
				_pause
				return 1
			fi
			main_tree=""
			$passed_over || main_tree=$(delta_main_worktree "$check_path")
			local sid=$(delta_session_id "$session_name")
			if [[ -n $main_tree && $check_path != $main_tree ]]; then
				# The session named goes with the worktree, if it is in it. M-x gives
				# the folder of a pane, which can be another than the session's.
				local goes=false
				[[ -z $sid ]] || ! delta_session_in "$sid" "$check_path" || goes=true
				_delete_wt "wt:$check_path" "$sid" $goes
			elif [[ -n $wt_root && $wt_root == $main_tree ]]; then
				_delete_root "$wt_root" "$session_name"
			else
				# A folder that is gone holds nothing to check.
				if [[ -d $session_path ]]; then
					local checked=0
					delta_git_changes "$session_path" || checked=$?
					(( checked != 3 )) || _say_unchecked
				fi
				if ! _confirm "Kill session '$session_name'?"; then
					echo "Aborted."
					sleep 0.5
					return 0
				fi
				[[ -n $sid ]] && tmux kill-session -t "$sid" 2>/dev/null \
					&& echo "Session '$session_name' killed." \
					|| echo "Session '$session_name' not found."
				sleep 0.5
			fi
			;;
		dir:*)
			local dir="${raw#dir:}"
			if ! _confirm "Remove '$dir:t' from history?"; then
				echo "Aborted."
				sleep 0.3
				return 0
			fi
			if [[ -f $_HIST_FILE ]]; then
				local -a lines=()
				while IFS= read -r line; do
					[[ $line == $dir ]] && continue
					lines+=("$line")
				done < "$_HIST_FILE"
				printf '%s\n' "${lines[@]}" >| "$_HIST_FILE"
				echo "Removed '$dir:t' from history."
			fi
			sleep 0.3
			;;
		*)
			echo "Nothing to delete for '$raw'."
			sleep 0.5
			;;
	esac
}

# ─── Root repo delete, and the current-session entry point ──────────
#
# One delete for ctrl-x (Sessions and Worktrees tabs) and the session_delete key
# (M-x, `--delete-here`): a linked worktree goes with its branch and session
# (_delete_wt), a root repo goes with its folder (_delete_root), anything else
# just has its session killed. All of them warn about uncommitted changes and
# ask first.

_pause() {
	# A spawn's output is captured, so no one would see what is waited for.
	[[ -t 0 && -z ${_APEX_SPAWN:-} ]] || return 0
	print -n "Press any key to close. "
	read -k1 -s
}

# An open or a switch was refused, and it has been said why. Where someone read
# it, the picker then ends with 0: its popup (-EE) stays open on any other status.
_refused() {
	[[ -t 0 && -z ${_APEX_SPAWN:-} ]] || return 1
	_pause
	typeset -g _refusal_read=1
	return 1
}

# What is said before a question when delta_git_changes could not tell.
_say_unchecked() {
	print -r -- $'\e[31m'"Could not check for uncommitted changes: ${DELTA_GIT_WHY:-no repository found}"$'\e[0m'
}

# _say_stays <session id> <folder> — it has the name or was named, but is not
# for the folder that was removed.
_say_stays() {
	local name=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$1:" '#{session_name}' 2>/dev/null)
	print -r -- "Session '$name' stays open: it is for $(delta_session_folder "$1" "$2"), not $2."
	_pause
}

# Whether anyone is there to answer a prompt (the same test _confirm makes).
_has_human() { [[ -z ${TMUX_DELTA_ASSUME_YES:-} && -t 0 ]] }

# _delete_root <root> [<session>]: delete a root repo's folder and its session.
# Refused while linked worktrees still exist: their `.git` files point into
# <root>/.git/worktrees/<name>, so they would be left broken. Needs a human:
# the folder holds the only copy of whatever was never pushed, so no unattended
# caller (TMUX_DELTA_ASSUME_YES, no tty) can reach the rm.
_delete_root() {
	local root="$1" session_name="${2:-}"
	if [[ -z $root || $root == / || $root == $HOME || ! -d $root/.git ]]; then
		echo "Refusing to delete '$root': not a plain repo checkout."
		_pause
		return 1
	fi
	# Linked worktrees of this root, minus the ones whose folder is already gone
	# (`prunable`): git forgets those on its own.
	local -a linked=("${(@f)$(git -C "$root" worktree list --porcelain | awk '
		BEGIN { RS = ""; FS = "\n" }
		NR > 1 { skip = 0
			for (i = 1; i <= NF; i++) if ($i ~ /^prunable/) skip = 1
			if (!skip) { sub(/^worktree /, "", $1); print $1 } }')}")
	linked=("${(@)linked:#}")
	if (( ${#linked} )); then
		# Not print -P: it would expand what is in the folder's name.
		print -r -- $'\e[31m'"Refusing to delete '${root:t}': it still has ${#linked} worktree(s):"$'\e[0m'
		printf '  %s\n' "${(@)linked[1,8]}"
		(( ${#linked} > 8 )) && print "  ... and $(( ${#linked} - 8 )) more"
		print "\nTheir git data lives in this repo's .git, so remove them first"
		print "(ctrl-x on each in the picker, or gwtrm)."
		_pause
		return 1
	fi
	if ! _has_human; then
		echo "Refusing to delete root repo '${root:t}' without a human to confirm."
		return 1
	fi
	local checked=0
	delta_git_changes "$root" || checked=$?
	if (( checked == 1 )); then
		echo "Warning: repo has uncommitted changes:"
		git -C "$root" status --short --untracked-files=normal
		echo
	elif (( checked )); then
		_say_unchecked
	fi
	# Commits that exist on no remote vanish with the folder.
	local unpushed log_ok=true
	unpushed=$(LC_ALL=C git -C "$root" log --branches --not --remotes --oneline 2>&1) || log_ok=false
	# git can pass over a broken ref and go on: its commits are not seen. Other
	# warnings say nothing about the commits.
	local -a said=(${(M)${(f)unpushed}:#(warning: ignoring|error:) *})
	if ! $log_ok || (( ${#said} )); then
		$log_ok && delta_git_why "${said[1]}" || delta_git_why "$unpushed"
		print -r -- $'\e[31m'"Could not check for commits that are not on any remote: $DELTA_GIT_WHY"$'\e[0m'
		$log_ok || unpushed=""
	fi
	# What git said beside the commits is not one of them.
	unpushed=${(F)${(f)unpushed}:#(warning|error|hint): *}
	if [[ -n $unpushed ]]; then
		echo "Warning: commits that are not on any remote:"
		print -r -- "$unpushed" | head -10
		echo
	fi
	if ! _confirm "Delete repo '${root:t}' and everything in $root?"; then
		echo "Aborted."
		sleep 0.5
		return 0
	fi
	# Which sessions are the repo's: asked while it is there.
	local -aU goes=() stays=()
	local own="" named="" found=0
	own=$(delta_session_of "$root") || found=$?
	(( found != 0 )) || goes+=($own)
	(( found != 2 )) || stays+=($own)
	if [[ -n $session_name ]] && named=$(delta_session_id "$session_name"); then
		if delta_session_in "$named" "$root"; then goes+=($named); else stays+=($named); fi
	fi
	# The shell may be standing in the folder being removed.
	cd /
	rm -rf -- "$root"
	if [[ -e $root ]]; then
		echo "Repo still present: $root"
		return 1
	fi
	echo "Repo deleted: $root"
	if [[ -f $_HIST_FILE ]]; then
		local -a lines=()
		while IFS= read -r line; do
			[[ $line == $root ]] && continue
			lines+=("$line")
		done < "$_HIST_FILE"
		printf '%s\n' "${lines[@]}" >| "$_HIST_FILE"
	fi
	local s
	for s in ${stays:|goes}; do
		_say_stays "$s" "$root"
	done
	for s in $goes; do
		tmux has-session -t "$s" 2>/dev/null && tmux kill-session -t "$s"
	done
	sleep 0.5
	return 0
}

# _delete_here [<session> <path>]: M-x. The key binding hands both over as
# tmux options (display-popup does not expand formats in its command, and this
# keeps them off any shell line).
_delete_here() {
	local session_name="${1:-$(LC_ALL=C.UTF-8 tmux show-option -gqv @tmux_delta_here_session)}"
	local pane_path="${2:-}"
	if [[ -z $pane_path ]]; then
		# In another locale tmux gives a tab or a newline back as `_`, which can
		# name another folder. The x keeps a newline at the end, which $(…) cuts.
		pane_path=$(LC_ALL=C.UTF-8 tmux show-option -gqv @tmux_delta_here_path; print -n x)
		pane_path=${${pane_path%x}%$'\n'}
	fi
	[[ -d $pane_path ]] || pane_path=$PWD
	_delete_session "session:${session_name}:${pane_path}"
}

# ─── Worktree delete (runs inside fzf execute) ──────────────────────

# _delete_wt <row> [<session id> <true|false>] — the session that was named with
# it, and whether that one goes along.
_delete_wt() {
	local raw="$1" named="${2:-}" goes="${3:-false}"
	local wt_path="${raw#wt:}"
	# The Worktrees tab lists the root checkout too.
	local main_tree=$(delta_main_worktree "$wt_path")
	if [[ -n $main_tree && $wt_path == $main_tree ]]; then
		_delete_root "$wt_path"
		return
	fi
	local branch=$(_gwt_head_branch "$wt_path")
	# gwtrm -f no longer prompts a second time for a dirty worktree, so the
	# uncommitted-changes warning it used to give a human belongs here, in the
	# one confirmation this path still shows.
	local checked=0
	[[ ! -d $wt_path ]] || delta_git_changes "$wt_path" || checked=$?
	if (( checked == 1 )); then
		echo "Warning: worktree has uncommitted changes:"
		git -C "$wt_path" status --short --untracked-files=normal
		echo
	# git knows of no repository: a bare one has its .git, and nothing to check.
	elif (( checked == 3 )) || { (( checked == 2 )) && [[ ! -e $wt_path/.git ]] }; then
		_say_unchecked
		# The yes below is nobody's (`reap`), so it is not one to this.
		if [[ -n ${TMUX_DELTA_ASSUME_YES:-} ]]; then
			print -r -- "Not removing $wt_path: remove it by hand."
			return 1
		fi
	fi
	local ask="Remove worktree '${wt_path:t}' and delete branch '$branch'?" kept=""
	[[ -n $branch ]] || ask="Remove worktree '${wt_path:t}'?"
	[[ -z $branch ]] || kept=$(_gwt_keeps "$branch" "$main_tree") || kept=""
	[[ -z $kept ]] || ask="Remove worktree '${wt_path:t}'? Branch '$branch' stays: it is $kept."
	if ! _confirm "$ask"; then
		echo "Aborted."
		sleep 0.5
		return 0
	fi
	# Which session is the worktree's: asked while it is there.
	local sid="" other="" found=0
	sid=$(delta_session_of "$wt_path") || found=$?
	(( found != 2 )) || other=$sid
	(( ! found )) || sid=""
	# `reap` without --force leaves a worktree with changes to git to refuse.
	local how=-f
	[[ -z ${TMUX_DELTA_KEEP_CHANGES:-} ]] || how=-y
	gwtrm $how "$wt_path"
	local rc=$?
	# Only forget the worktree if it is actually gone.
	if [[ ! -d $wt_path && -f $_HIST_FILE ]]; then
		local -a lines=()
		while IFS= read -r line; do
			[[ $line == $wt_path ]] && continue
			lines+=("$line")
		done < "$_HIST_FILE"
		printf '%s\n' "${lines[@]}" >| "$_HIST_FILE"
	fi
	# `reap` closes the sessions itself: which ones it may is more than a name.
	if [[ -z ${TMUX_DELTA_KEEP_SESSION:-} && ! -d $wt_path ]]; then
		local -aU kills=() stays=()
		[[ -z $sid ]] || kills+=($sid)
		[[ -z $other ]] || stays+=($other)
		if [[ -n $named ]]; then
			if $goes; then kills+=($named); else stays+=($named); fi
		fi
		local s name
		# First, while there is still a popup: the session it is in may go.
		for s in ${stays:|kills}; do
			tmux has-session -t "$s" 2>/dev/null && _say_stays "$s" "$wt_path"
		done
		for s in $kills; do
			tmux has-session -t "$s" 2>/dev/null || continue
			name=$(LC_ALL=C.UTF-8 tmux display-message -p -t "$s:" '#{session_name}' 2>/dev/null)
			tmux kill-session -t "$s" && print -r -- "Session '$name' killed."
			sleep 0.5
		done
	fi
	# Report the truth to non-interactive callers: gwtrm can return 0 having
	# removed nothing, and a caller that then discards its own bookkeeping
	# (tmux-apex.sh's `reap`) orphans the worktree it thinks it deleted.
	if [[ -d $wt_path ]]; then
		print -r -- "Worktree still present: $wt_path"
		return 1
	fi
	return $rc
}

# ─── Session handlers ───────────────────────────────────────────────

# Set @session_label on a tmux session to the branch-only portion of its name
# (strips the repo-root prefix that gwta prepends to worktree folder names).
# Falls back gracefully: non-git sessions or the main worktree keep their
# full name so the status-format conditional stays correct.
_set_session_label() {
	source "${SCRIPTS}/lib/session-label.sh"
	delta_session_label "$@"
}

_switch_session() {
	local name="$1"
	[[ -z $name ]] && exit 0
	local id
	if ! id=$(delta_session_id "$name"); then
		print -u2 -r -- "Error: there is no session '$name' any more."
		_refused
		return 1
	fi
	local tmux_running=$(pgrep tmux)
	if [[ -z $TMUX ]] && [[ -z $tmux_running ]]; then
		tmux attach-session -t "$id"
	else
		tmux switch-client -t "$id"
	fi
}

_open_session() {
	local selected="$1"
	[[ -z $selected ]] && exit 0
	_record_dir_history "$selected"
	local tmux_running=$(pgrep tmux)
	local is_git=false
	git -C "$selected" rev-parse --git-dir &>/dev/null && is_git=true
	delta_open_session "$selected" || { _refused; return 1 }
	local sid=$delta_sid selected_name=$delta_sname newly_created=$delta_made
	if [[ -z $TMUX ]] && [[ -z $tmux_running ]]; then
		_set_session_label "$selected_name" "$selected"
		tmux attach-session -t "$sid"
		if $newly_created && $is_git; then
			sleep 0.5
			tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
		fi
		exit 0
	fi
	tmux switch-client -t "$sid"
	_set_session_label "$selected_name" "$selected"
	# The picker runs inside display-popup, so the client-session-changed hook
	# resolves pane_current_path against the popup's originating pane rather
	# than the new session. Re-run the refresh scripts targeted at the new
	# session so the pills reflect the worktree's directory.
	_run_status_refresh "$sid:" tmux-kube-status-refresh.sh
	_run_status_refresh "$sid:" tmux-git-status-refresh.sh
	if $newly_created && $is_git; then
		sleep 0.5
		tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
	fi
}

_create_branch() {
	local query="$1"
	while true; do
		read "reply?Branch '$query' not found. Create a new worktree? (Y/n) "
		[[ -z $reply || $reply == [yY] ]] && break
		[[ $reply == [nN] ]] && exit 0
		echo "Invalid input. Please enter y or n."
	done
	echo
	# Before gwta: afterwards the name may resolve differently.
	local branch=$(_gwt_branch "$query")
	gwta "$query"
	local selected=$(delta_worktree_of_branch "$branch")
	if [[ -z $selected ]]; then
		echo "Error: Failed to find newly created worktree"
		exit 1
	fi
	_open_session "$selected"
}

# _make_pr_branch <branch> <number> <head> <remote> — make this branch of origin here,
# at the PR's head commit. It tracks origin's, if that has not been deleted. Fails,
# having said why and with no branch made.
_make_pr_branch() {
	local branch=$1 number=$2 head=$3 remote=$4 why tracks=true
	local -a get=(git fetch -q --no-tags --no-recurse-submodules)
	if ! why=$($get origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>&1); then
		git ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1
		if (( $? != 2 )); then
			print -ru2 -- "$why"
			print -ru2 -- "Error: could not fetch '$branch', the branch of PR #$number, from origin. Nothing opened."
			return 1
		fi
		tracks=false
	fi
	# The branch can have been deleted, or rewritten since GitHub was asked.
	git cat-file -e "$head^{commit}" 2>/dev/null || $get "$remote" "refs/pull/$number/head"
	if ! git cat-file -e "$head^{commit}" 2>/dev/null; then
		print -ru2 -- "Error: could not get commit ${head[1,12]}, the head of PR #$number, from '$remote'. Nothing opened."
		return 1
	fi
	git branch --no-track "$branch" "$head" || return 1
	# Not with --track, which fails if remote.origin.fetch leaves this branch out.
	! $tracks || { git config "branch.$branch.remote" origin && git config "branch.$branch.merge" "refs/heads/$branch" }
}

# _pr_worktree <number> — the worktree of this PR, made if there is none, in $_pr_wt.
# Fails, having said why. A branch of origin is opened by its name, and what is there
# already under that name is kept. So it can be at other code, and then that is said.
_pr_worktree() {
	local number="$1"
	typeset -g _pr_wt=""
	# Nobody sees git ask for a password in a spawn. In the picker it can.
	[[ -z $_APEX_SPAWN ]] || local -x GIT_TERMINAL_PROMPT=0
	# Its head commit, page, the repo of its branch, and the branch.
	local -a pr=("${(@f)$([[ $number == <1-> ]] && gh pr view "$number" --json "$_PR_FIELDS,headRefOid" \
		| jq -r '(.headRefOid, .url, "\(.headRepositoryOwner.login)/\(.headRepository.name)", .headRefName) | tostring')}")
	# To stderr, as apex captures the rest.
	if [[ ${#pr} != 4 || ! $pr[1] =~ '^[0-9a-f]{40,64}$' ]]; then
		print -ru2 -- "Error: could not read PR #$number. Nothing opened."
		return 1
	fi
	local head=$pr[1] url=$pr[2] from=${pr[3]:l} branch=$pr[4]

	# gh can take its PRs from another remote than origin.
	local remote=origin name repo=$(_repo_of_url "${url%/pull/*}")
	for name in ${(f)"$(git remote 2>/dev/null)"}; do
		[[ $(_repo_of_url "$(git remote get-url "$name" 2>/dev/null)") != "$repo" ]] || { remote=$name; break }
	done

	if [[ $from != "$(_origin_repo "$url")" ]]; then
		if [[ -n $_APEX_SPAWN ]]; then
			print -ru2 -- "Error: PR #$number is from another repository than origin. No agent is started in one unattended."
			return 1
		fi
		delta_fork_worktree "$number" "$head" "$remote" || return 1
		_pr_wt=$delta_fork_wt
		[[ -z $delta_fork_note ]] || { print -r -- "$delta_fork_note"; _pause }
		return 0
	fi

	if ! _pr_wt=$(delta_worktree_of_branch "$branch"); then
		local made=false
		# gwta refuses such a name.
		if [[ $branch != -* ]] && ! _gwt_has_ref "refs/heads/$branch"; then
			_make_pr_branch "$branch" "$number" "$head" "$remote" || return 1
			made=true
		fi
		gwta "$branch"
		if ! _pr_wt=$(delta_worktree_of_branch "$branch"); then
			! $made || git branch -q -D -- "$branch"
			print -ru2 -- "Error: could not make a worktree for PR #$number. Nothing opened."
			return 1
		fi
	fi
	if ! git -C "$_pr_wt" merge-base --is-ancestor "$head" HEAD 2>/dev/null; then
		print -ru2 -- "PR #$number's head commit, ${head[1,12]}, is not in this worktree, which is at $(git -C "$_pr_wt" rev-parse --short=12 HEAD). It is left as it is. To get the PR's commits, run in it: git pull --ff-only ${(q)remote} refs/pull/$number/head"
		_pause
	fi
	return 0
}

_open_pr() {
	_pr_worktree "$1" || { _refused; return 1 }
	_open_session "$_pr_wt"
}

_open_pr_review() {
	local pr_number="$1"
	local do_switch="${2:-yes}"
	_pr_worktree "$pr_number" || { _refused; return 1 }
	local selected=$_pr_wt
	[[ -z $_APEX_SPAWN ]] || delta_unattended_ok "$selected" || return 1

	local tmux_running=$(pgrep tmux)
	# One call says whether the session is new: a second start at the same time
	# finds the other's, and adds to it.
	delta_open_session "$selected" || { _refused; return 1 }
	local sid=$delta_sid selected_name=$delta_sname newly_created=$delta_made

	# Clear the other task var: a session name is derived from the worktree, so
	# the same name gets reused for a worker's issue and later for a review of
	# the PR that worker opened. Leaving CODING_AGENT_ISSUE set alongside
	# CODING_AGENT_PR made tmux-dev-layout.sh build the concatenated
	# "issue:Npr:M" task and register one pane as both roles (issue #18).
	_set_pr_env() {
		tmux set-environment -u -t "$sid" CODING_AGENT_ISSUE 2>/dev/null
		tmux set-environment -t "$sid" CODING_AGENT_PR "$pr_number"
		tmux set-environment -t "$sid" CODING_AGENT_MODE "review"
		_apply_spawn_env "$sid"
	}

	# An apex spawn into a session that ALREADY EXISTS always gets its own new
	# pane. Two separate failures made that necessary (github issues #8, #18):
	#
	#   - The old code only took this branch when the session still had a
	#     registered apex member on some pane, and otherwise fell through to the
	#     path below, which only runs tmux-dev-layout.sh for a *newly created*
	#     session. So spawning a reviewer into an existing session with no live
	#     registration (the normal state after a tmux-server crash, where pane
	#     options are gone) reported success and started no agent at all — while
	#     rewriting the session's CODING_AGENT_* env underneath whatever was
	#     there.
	#   - Rewriting that env is itself the collision: the next dev-layout run in
	#     that session picks it up and re-registers an existing pane under the
	#     new task/role.
	#
	# Gated on _APEX_SPAWN: a human picking a PR whose session is already open
	# wants to switch to it, not to accumulate a pane per keypress.
	if [[ -n $_APEX_SPAWN && $newly_created == false ]]; then
		local role=worker manager="" model="" perm="" agent=$DELTA_DEFAULT_AGENT kv
		for kv in "${_spawn_env[@]}"; do
			case "$kv" in
				CODING_AGENT_ROLE=*)             role="${kv#*=}" ;;
				CODING_AGENT_APEX_SESSION=*)     manager="${kv#*=}" ;;
				CODING_AGENT_MODEL=*)            model="${kv#*=}" ;;
				CODING_AGENT_PERMISSION_MODE=*)  perm="${kv#*=}" ;;
				CODING_AGENT=*)                  agent="${kv#*=}" ;;
			esac
		done
		source "${SCRIPTS}/lib/agent-prompts.sh"
		_set_session_label "$selected_name" "$selected" "$pr_number"
		_add_agent_pane "$sid" "$selected" "$role" "pr:${pr_number}" "$manager" \
			"$model" "$perm" review "$agent" \
			"$(delta_task_prompt "" "$pr_number" review "$agent")" "" "$pr_number" "$selected_name"
		return
	fi

	if [[ -z $TMUX ]] && [[ -z $tmux_running ]]; then
		_set_pr_env
		_set_session_label "$selected_name" "$selected" "$pr_number"
		tmux attach-session -t "$sid"
		tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
		exit 0
	fi

	_set_session_label "$selected_name" "$selected" "$pr_number"
	[[ $do_switch == yes ]] && tmux switch-client -t "$sid"
	[[ $do_switch == yes ]] && _run_status_refresh "$sid:" tmux-kube-status-refresh.sh
	[[ $do_switch == yes ]] && _run_status_refresh "$sid:" tmux-git-status-refresh.sh
	_set_pr_env
	if $newly_created; then
		sleep 0.5
		tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
	fi
	_report_spawn "$selected_name" "$selected"
}

_open_all_pr_reviews() {
	local -a numbers=()
	while IFS=$'\t' read -r key _; do
		[[ $key == pr:* ]] || continue
		numbers+=("${key#pr:}")
	done < <(_list_prs_ready)

	local number first=""
	# Create all sessions in the background first
	for number in "${numbers[@]}"; do
		_open_pr_review "$number" no-switch && first=${first:-$number}
	done
	# Then switch to the first one
	[[ -z $first ]] || _open_pr_review "$first" yes
}

# _open_pr_of_issue <issue url> — "number<TAB>branch<TAB>branch to show<TAB>title"
# of an open PR that closes the issue and whose branch is in this repository, or nothing.
# Through the API: no `gh issue view --json` field in gh 2.46 says it. The URL
# names the host and repository that gh itself resolved.
_open_pr_of_issue() {
	[[ $1 =~ '^https?://([^/]+)/([^/]+)/([^/]+)/issues/([0-9]+)$' ]] || {
		print -ru2 -- "gh gave no issue URL"
		return 1
	}
	local host=$match[1] owner=$match[2] name=$match[3] number=$match[4] out
	out=$(gh api graphql --hostname "$host" -f owner="$owner" -f name="$name" -F number="$number" -f query='
		query($owner: String!, $name: String!, $number: Int!) {
			repository(owner: $owner, name: $name) {
				issue(number: $number) {
					closedByPullRequestsReferences(first: 100) {
						nodes { number title headRefName state isCrossRepository repository { nameWithOwner } }
					}
				}
			}
		}') || return 1
	print -r -- "$out" | jq -r --arg repo "$owner/$name" "$DELTA_JQ_CLEAN"'
		[.data.repository.issue.closedByPullRequestsReferences.nodes[]
		 | select(.state == "OPEN" and (.isCrossRepository | not)
			and (.repository.nameWithOwner | ascii_downcase) == ($repo | ascii_downcase))]
		| first // empty | "\(.number)\t\(.headRefName)\t\(.headRefName | clean)\t\(.title | clean)"'
}

_open_issue() {
	local issue_number="$1" mode="$2"
	local do_switch="${3:-switch}"
	[[ $do_switch == yes ]] && do_switch=switch
	[[ ! $issue_number =~ ^[0-9]+$ ]] && exit 0

	local issue_json=$(gh issue view "$issue_number" --json title,url 2>/dev/null)
	if [[ -z $issue_json ]]; then
		echo "Error: Failed to fetch issue #$issue_number"
		exit 1
	fi
	local issue_title=$(print -r -- "$issue_json" | jq -r '.title')

	# Derive branch slug
	local lower_title=${issue_title:l}
	local slug=${lower_title//[^a-z0-9]/-}
	while [[ $slug == *--* ]]; do slug=${slug//--/-}; done
	slug=${slug#-}; slug=${slug%-}
	slug=${slug:0:40}; slug=${slug%-}
	[[ -z $slug ]] && slug="work"
	local branch="${slug}-issue-${issue_number}"

	# Idempotency: find existing worktree for this issue
	local existing="" wt_line
	while IFS= read -r wt_line; do
		[[ ${wt_line%%$'\t'*} == *-issue-${issue_number} ]] || continue
		existing=${wt_line#*$'\t'}
		break
	done < <(delta_worktrees)

	local selected is_new_worktree
	if [[ -n $existing ]]; then
		selected="$existing"
		is_new_worktree=0
		print -r -- "Reusing existing worktree: $selected"
		[[ -z $_APEX_SPAWN ]] || delta_unattended_ok "$selected" || return 1
	else
		# Before creating a new branch, check if this issue already has an open PR
		local linked_pr_data
		if ! linked_pr_data=$(_open_pr_of_issue "$(print -r -- "$issue_json" | jq -r '.url // ""')"); then
			# gh has said why. The popup closes with this script, so wait there.
			print -ru2 -- "⚠  Could not check issue #$issue_number for an open PR."
			if [[ -t 0 && -z $_APEX_SPAWN ]]; then
				local key=""
				print -rn -- "   press any key to make a new branch (Esc or ctrl-c: make none) "
				read -k 1 key
				print
				[[ $key != $'\e' ]] || return 0
			fi
		fi
		if [[ -n $linked_pr_data ]]; then
			local pr_num pr_branch pr_shown pr_title
			IFS=$'\t' read -r pr_num pr_branch pr_shown pr_title <<<"$linked_pr_data"
			local notice="⚠  Issue #$issue_number already has an open PR: #$pr_num  $pr_title"
			if [[ -n $_APEX_SPAWN ]]; then
				# Nobody is asked: stderr is what a spawn's caller sees.
				print -ru2 -- "$notice"
				print -ru2 -- "   Making a new branch, not opening that one ($pr_shown)."
			else
				print -r -- "$notice"
				if _confirm "Open the existing PR branch ($pr_shown) instead?"; then
					_open_pr "$pr_num"
					return
				fi
			fi
		fi
		local made=$(_gwt_branch "$branch")
		gwta "$branch"
		selected=$(delta_worktree_of_branch "$made")
		if [[ -z $selected ]]; then
			echo "Error: Failed to find newly created worktree"
			exit 1
		fi
		is_new_worktree=1
	fi

	local tmux_running=$(pgrep tmux)
	# One call says whether the session is new: a second start at the same time
	# finds the other's, and adds to it.
	delta_open_session "$selected" || { _refused; return 1 }
	local sid=$delta_sid selected_name=$delta_sname newly_created=$delta_made

	# Mirror of _set_pr_env: clear the other task var so a reused session name
	# can't leave both set (issue #18).
	_set_issue_env() {
		tmux set-environment -u -t "$sid" CODING_AGENT_PR 2>/dev/null
		tmux set-environment -t "$sid" CODING_AGENT_ISSUE "$issue_number"
		tmux set-environment -t "$sid" CODING_AGENT_MODE "$mode"
		_apply_spawn_env "$sid"
	}

	# Same rule as _open_pr_review: an apex spawn into an already-existing
	# session gets its own pane rather than rewriting the session's task env and
	# (for a session that isn't newly created) launching nothing at all. See the
	# comment there for the two failure modes this closes (issues #8, #18).
	if [[ -n $_APEX_SPAWN && $newly_created == false ]]; then
		local role=worker manager="" model="" perm="" agent=$DELTA_DEFAULT_AGENT kv
		for kv in "${_spawn_env[@]}"; do
			case "$kv" in
				CODING_AGENT_ROLE=*)             role="${kv#*=}" ;;
				CODING_AGENT_APEX_SESSION=*)     manager="${kv#*=}" ;;
				CODING_AGENT_MODEL=*)            model="${kv#*=}" ;;
				CODING_AGENT_PERMISSION_MODE=*)  perm="${kv#*=}" ;;
				CODING_AGENT=*)                  agent="${kv#*=}" ;;
			esac
		done
		source "${SCRIPTS}/lib/agent-prompts.sh"
		_set_session_label "$selected_name" "$selected"
		[[ $do_switch == switch ]] && tmux switch-client -t "$sid"
		_add_agent_pane "$sid" "$selected" "$role" "issue:${issue_number}" "$manager" \
			"$model" "$perm" "$mode" "$agent" \
			"$(delta_task_prompt "$issue_number" "" "$mode")" "$issue_number" "" "$selected_name"
		return
	fi

	if [[ -z $TMUX ]] && [[ -z $tmux_running ]]; then
		_set_issue_env
		_set_session_label "$selected_name" "$selected"
		tmux attach-session -t "$sid"
		tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
		_report_spawn "$selected_name" "$selected"
		exit 0
	fi

	_set_session_label "$selected_name" "$selected"
	if [[ $do_switch == switch ]]; then
		tmux switch-client -t "$sid"
		_run_status_refresh "$sid:" tmux-kube-status-refresh.sh
		_run_status_refresh "$sid:" tmux-git-status-refresh.sh
	fi
	if $newly_created; then
		_set_issue_env
		sleep 0.5
		tmux send-keys -t "${delta_pane:-$sid:}" "${SCRIPTS}/tmux-dev-layout.sh" Enter
	fi
	_report_spawn "$selected_name" "$selected"
}

# ─── Subcommand dispatch ────────────────────────────────────────────

case "${1:-}" in
	--list-sessions)  _list_sessions;              exit ;;
	--list-dirs)      _list_dirs;                  exit ;;
	--list-worktrees) _list_worktrees;             exit ;;
	--list-issues)    _list_issues "$2";           exit ;;
	--list-prs)        _list_prs;                  exit ;;
	--list-prs-closed) _list_prs_closed;           exit ;;
	--list-prs-ready)  _list_prs_ready;            exit ;;
	--tab-header)     _tab_header "$2";            exit ;;
	--spawn-issue)
		_APEX_SPAWN=1
		shift
		_fl_issue="$1"; _fl_mode="${2:-autonomous}"; _fl_switch="${3:-no-switch}"
		(( $# > 3 )) && shift 3 || shift $#
		_spawn_env=("$@")
		_open_issue "$_fl_issue" "$_fl_mode" "$_fl_switch"
		exit ;;
	--spawn-pr-review)
		_APEX_SPAWN=1
		shift
		_fl_pr="$1"; _fl_switch="${2:-no-switch}"
		(( $# > 2 )) && shift 2 || shift $#
		_spawn_env=("$@")
		_open_pr_review "$_fl_pr" "$_fl_switch"
		exit ;;
	--delete-session) _delete_session "$2";        exit ;;
	--delete-wt)      _delete_wt "$2";             exit ;;
	--delete-here)    _delete_here "$2" "$3";      exit ;;
	--switch-tab)     _switch_tab "$2";            exit ;;
	--cycle-left)     _cycle_left "$2";            exit ;;
	--cycle-right)    _cycle_right "$2";           exit ;;
	--on-enter)       _on_enter "$2";              exit ;;
	--on-ctrl-a)      _on_ctrl_a "$2";             exit ;;
	--on-ctrl-x)      _on_ctrl_x "$2";             exit ;;
	--on-ctrl-e)      _on_ctrl_e "$2";             exit ;;
	--open-finder)    _open_finder "$2";           exit ;;
	--on-ctrl-o)      _on_ctrl_o "$2";             exit ;;
	--on-ctrl-y)      _on_ctrl_y "$2";             exit ;;
esac

# ─── Main ───────────────────────────────────────────────────────────

_common_binds=(
	--bind 'ctrl-s:transform:$TMUX_PICKER --switch-tab sessions'
	--bind 'ctrl-f:transform:$TMUX_PICKER --switch-tab dirs'
	--bind 'ctrl-h:transform:$TMUX_PICKER --cycle-left "$FZF_PROMPT"'
	--bind 'ctrl-l:transform:$TMUX_PICKER --cycle-right "$FZF_PROMPT"'
	--bind 'enter:transform:$TMUX_PICKER --on-enter "$FZF_PROMPT"'
	--bind 'ctrl-x:transform:$TMUX_PICKER --on-ctrl-x "$FZF_PROMPT"'
)

# Pre-generate sessions list and header in parallel to reduce fzf startup latency.
# _tab_header is called as a function (not a subprocess) in the background to avoid
# re-forking the whole script; _list_sessions runs concurrently in the foreground.
_header_file=$(mktemp)
_tab_header sessions >| "$_header_file" &
_header_pid=$!
_sessions_list=$("$SELF" --list-sessions)
wait $_header_pid
_header=$(cat "$_header_file")
rm -f "$_header_file"

_current_session_pos=1
if [[ -n $TMUX ]]; then
	_current=$(tmux display-message -p '#S' 2>/dev/null)
	_pos=0
	while IFS= read -r _line; do
		(( _pos++ ))
		[[ $_line == "session:${_current}:"* ]] && _current_session_pos=$_pos && break
	done <<< "$_sessions_list"
fi

if git rev-parse --git-dir &>/dev/null; then
	output=$(print -r -- "$_sessions_list" | fzf --ansi --margin=0,0,1,0 \
		--delimiter=$'\t' --with-nth=2 \
		--prompt '  Sessions> ' \
		--header "$_header" \
		"${_common_binds[@]}" \
		--bind "load:pos($_current_session_pos)+unbind(load)" \
		--bind 'ctrl-w:transform:$TMUX_PICKER --switch-tab worktrees' \
		--bind 'ctrl-i:transform:$TMUX_PICKER --switch-tab issues' \
		--bind 'ctrl-p:transform:$TMUX_PICKER --switch-tab prs' \
		--bind 'ctrl-r:transform:$TMUX_PICKER --switch-tab ready' \
		--bind 'ctrl-a:transform:$TMUX_PICKER --on-ctrl-a "$FZF_PROMPT"' \
		--bind 'ctrl-e:transform:$TMUX_PICKER --on-ctrl-e "$FZF_PROMPT"' \
		--bind 'ctrl-o:transform:$TMUX_PICKER --on-ctrl-o "$FZF_PROMPT"' \
		--bind 'ctrl-y:transform:$TMUX_PICKER --on-ctrl-y "$FZF_PROMPT"' \
	)
else
	output=$(print -r -- "$_sessions_list" | fzf --ansi --margin=0,0,1,0 \
		--delimiter=$'\t' --with-nth=2 \
		--prompt '  Sessions> ' \
		--header "$_header" \
		"${_common_binds[@]}" \
		--bind "load:pos($_current_session_pos)+unbind(load)" \
	)
fi

[[ -z $output ]] && exit 0

# Parse structured output from become()
# Line 1: mode (select | interactive | autonomous | review | browse)
# Line 2: prefixed item (dir:… | wt:… | issue:…)
# Line 3: fzf query (worktrees tab only)
mode=$(print -r -- "$output" | sed -n '1p')
selected=$(print -r -- "$output" | sed -n '2p')
query=$(print -r -- "$output" | sed -n '3p')

if [[ $mode == review-all ]]; then
	_open_all_pr_reviews
	exit 0
fi

if [[ $mode == browse ]]; then
	_browse_or_report "$selected"
	exit 0
fi

case "$selected" in
	session:*) _switch_session "${${selected#session:}%%:*}" ;;
	dir:*)     _open_session "${selected#dir:}" ;;
	wt:*)      _open_session "${selected#wt:}" ;;
	issue:*)   _open_issue "${selected#issue:}" "$mode" ;;
	pr:*)
		if [[ $mode == review ]]; then
			_open_pr_review "${selected#pr:}"
		else
			_open_pr "${selected#pr:}"
		fi
		;;
	"")        [[ -n $query ]] && _create_branch "$query" ;;
esac
rc=$?
(( ! ${_refusal_read:-0} )) || exit 0
exit $rc
