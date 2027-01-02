#!/usr/bin/env zsh

# Set up a dev split: nvim (left) + coding agent (right, 50%).
# Picks up CODING_AGENT_ISSUE / CODING_AGENT_PR and CODING_AGENT_MODE
# from tmux session env vars to drive the agent.
#
# Idempotent — does nothing if the window already has multiple panes, except in
# the first pane of a session just made, which gets its layout all the same.
# Called via send-keys from the picker after session creation.
#
# Requires: direnv, nvim
# Optional: CODING_AGENT env var to override the agent command
#           (default: DELTA_DEFAULT_AGENT, see lib/agent-default.sh).
#           Flag spelling per agent lives in lib/agents/<command>.sh.
# Optional: DEV_EDITOR env var to override the left-pane editor command (default: nvim)

SELF=${0:A}

# Must be in tmux
[[ -z $TMUX ]] && exit 0

# The folder is handed to tmux and direnv through $(…), which cuts a newline at
# its end: the agent would start in the folder with the shorter name.
if [[ $PWD == *$'\n'* ]]; then
	print -ru2 -- "tmux-dev-layout: no agent started in ${(qqqq)PWD}: a folder with a newline in its name could be taken for another."
	exit 1
fi

# Idempotency: skip if window already has >1 pane. Not in the first pane of a
# session just made (delta_open_session), where the other one is the agent of a
# second start that came at the same time.
if [[ -n ${TMUX_PANE:-} && -n $(tmux show-option -p -t "$TMUX_PANE" -qv @delta_layout_due 2>/dev/null) ]]; then
	tmux set-option -p -u -t "$TMUX_PANE" @delta_layout_due
else
	(( $(tmux list-panes 2>/dev/null | wc -l) > 1 )) && exit 0
fi

# Read session context from tmux env
session=$(tmux display-message -p '#S')
# The target of what follows: tmux reads a name that ends in `;` as two commands.
sid=$(tmux display-message -p '#{session_id}')
issue=$(tmux show-environment -t "$sid" CODING_AGENT_ISSUE 2>/dev/null | cut -d= -f2-)
pr=$(tmux show-environment -t "$sid" CODING_AGENT_PR 2>/dev/null | cut -d= -f2-)
mode=$(tmux show-environment -t "$sid" CODING_AGENT_MODE 2>/dev/null | cut -d= -f2-)
# Apex mode: per-spawn agent configuration set by tmux-apex.sh.
agent_model=$(tmux show-environment -t "$sid" CODING_AGENT_MODEL 2>/dev/null | cut -d= -f2-)
agent_perm=$(tmux show-environment -t "$sid" CODING_AGENT_PERMISSION_MODE 2>/dev/null | cut -d= -f2-)
agent_role=$(tmux show-environment -t "$sid" CODING_AGENT_ROLE 2>/dev/null | cut -d= -f2-)
apex_session=$(tmux show-environment -t "$sid" CODING_AGENT_APEX_SESSION 2>/dev/null | cut -d= -f2-)
coding_agent=$(tmux show-environment -t "$sid" CODING_AGENT 2>/dev/null | cut -d= -f2-)

# A session should only ever carry one of these. It can end up carrying both
# when a session name is reused for a second task (the picker sets its own env
# var but used not to clear the other one) — and then this script builds a
# nonsense task like "issue:12pr:34" and registers one pane as both, which is
# exactly the corruption reported in issue #18. The picker now clears the other
# var; refuse to trust a session that still has both rather than concatenating.
if [[ -n $issue && -n $pr ]]; then
	print -ru2 -- "tmux-dev-layout: session '$session' has both CODING_AGENT_ISSUE=$issue and"
	print -u2 "  CODING_AGENT_PR=$pr set; using the PR and ignoring the issue. One of them is"
	print -u2 "  stale — a reused session name (see issue #18)."
	issue=""
fi

# Prompt text is shared with `tmux-apex.sh recover`, which has to be able to
# rebuild this exact launch — see lib/agent-prompts.sh.
source "${SELF:h}/lib/agent-prompts.sh"
source "${SELF:h}/lib/agent-default.sh"
source "${SELF:h}/lib/tmux-literal.sh"

# In the worktree of a PR from a fork, all that the editor and the agent find was
# written by a stranger, and some of it can run when they start: claude takes hooks,
# codex MCP servers and opencode plugins from the folder, without asking if the main
# repository is trusted. So ask, and start nothing where nobody is there to answer.
source "${SELF:h}/lib/worktree.sh"
local fork_pr whose=0
fork_pr=$(delta_fork_pr "$PWD") || whose=$?
if (( whose != 1 )); then
	if (( whose == 0 )); then
		print "
PR #$fork_pr is from another repository than your origin, such as a fork:
somebody else wrote what is in this folder."
	else
		print "
Could not find out whose code is in this folder. It may be from somebody else's
pull request. If you have moved the repository, run \`git worktree repair\` there."
	fi
	print "
A coding agent, and some editors, can run hooks, plugins or MCP servers from it
as soon as they start, and the agent may not ask you first.

Look at the changes first, on the PR's page or with
  git diff --no-ext-diff --no-textconv <base branch>...
With the two options, git runs no command for diffs that your git config has:
one of those can run a file from here.
"
	# What was typed before the question is no answer to it.
	while read -t 0 -k 1 -s; do :; done
	if [[ -n $apex_session ]] || ! read -q "?Start the editor and the agent here? [y/N] "; then
		print -r -- "
Not started. To be asked again, run:
  ${(q)SELF}"
		exit 0
	fi
	print
fi

# Managed-worker instructions, when this session was spawned by an apex manager.
local managed_prompt
managed_prompt=$(delta_managed_prompt "$agent_role" "$apex_session")

# Split: agent on the right (50% width)
# Capture PWD now so the split pane uses the correct dir regardless of how
# tmux resolves pane_current_path (changed in 3.5+, unreliable without OSC 7).
# direnv exec loads .envrc before running the inner command, so CODING_AGENT
# from the worktree's .envrc is the source of truth.
local project_dir=$PWD
local -a in_env=(direnv exec "$project_dir")
# Not in such a folder, as in the kube pill.
(( whose == 1 )) || in_env=()

# The agent the pane will run. The pane resolves CODING_AGENT only after
# `direnv exec` has loaded the worktree's .envrc and `zsh -ic` its rc files; the
# session env alone misses both, so resolve it here the same way. The marker
# keeps rc-file chatter on stdout out of the answer. Needed for an apex member's
# record, and for a review prompt, which is spelled per agent
# (delta_review_prompt).
local resolved_agent=""
if [[ -n $apex_session || -n $pr ]]; then
	local -a probe_env=()
	[[ -n $coding_agent ]] && probe_env=(env "CODING_AGENT=$coding_agent")
	resolved_agent=$("${probe_env[@]}" "${in_env[@]}" zsh -ic \
		'print -r -- "__delta_agent__=${CODING_AGENT:-'${DELTA_DEFAULT_AGENT}'}"' \
		</dev/null 2>/dev/null | sed -n 's/^__delta_agent__=//p' | tail -1)
	resolved_agent=${resolved_agent:-${coding_agent:-$DELTA_DEFAULT_AGENT}}
fi

# The initial prompt. Empty means "resume the last session in this directory".
local prompt
prompt=$(delta_task_prompt "$issue" "$pr" "$mode" "$resolved_agent")

# ${CODING_AGENT:-...} is left UNEXPANDED here so the spawned zsh resolves it
# AFTER direnv exec loads the worktree's .envrc — otherwise we'd race the parent
# shell's direnv precmd hook. That means the agent's identity is only known
# inside the pane, so adapter selection has to happen there too.
local adapter="${SELF:h}/lib/agent-adapter.sh"
source "${SELF:h}/lib/agent-launch.sh"
local inner
# The trailing arguments are the resume id (never used here — this is a fresh
# session) and the managed marker. The marker is derived from
# CODING_AGENT_APEX_SESSION rather than passed in, so it is set for exactly the
# panes apex spawned and stays unset for a human's own `o`pen (#45): #35 set it
# only on the recover path, so every *spawned* worker and monitor was launched
# without it.
inner=$(delta_agent_launch_cmd '${CODING_AGENT:-'${DELTA_DEFAULT_AGENT}'}' "$agent_model" "$agent_perm" "$managed_prompt" "$prompt" "$project_dir" "$adapter" "" "${apex_session:+1}") || exit 1

# -P -F publishes the agent pane id so other sessions (and tmux-apex.sh) can
# address this agent with send-keys.
local agent_pane
(( ! ${#in_env} )) || in_env[3]=$(delta_tmux_arg "$project_dir")
agent_pane=$(tmux split-window -h -p $DELTA_AGENT_PANE_PCT_NEW \
	-c "$(delta_tmux_literal "$project_dir")" -P -F '#{pane_id}' \
	"${in_env[@]}" zsh -ic "$inner")
[[ -n $agent_pane ]] && tmux set-option -t "$sid" @agent_pane "$agent_pane"

# Register this pane with apex (member identity is session:pane_id) if this
# spawn came from tmux-apex.sh, not a plain human `o`pen. A member's own task
# is issue:N or pr:N depending on which env var apex populated. The record names
# the agent resolved above, the one the pane actually runs.
if [[ -n $agent_pane && -n $apex_session ]]; then
	task="${issue:+issue:$issue}${pr:+pr:$pr}"
	"${SELF:h}/tmux-apex.sh" _register-member "$agent_pane" "$apex_session" "$agent_role" \
		"$task" "$project_dir" "$agent_model" "$agent_perm" "$mode" \
		"$resolved_agent" \
		"" "$issue" "$pr" \
		>/dev/null 2>&1
fi

# Start the editor in this pane (the left/original pane where the script is running).
# This pane's own shell already ran direnv's precmd hook, so DEV_EDITOR from the
# worktree's .envrc is already resolved in the environment — no deferred expansion needed.
editor=${DEV_EDITOR:-nvim}
eval "$editor"
