#!/usr/bin/env zsh
# Adapter: codex (OpenAI Codex CLI). See ../agent-adapter.sh for the contract.
#
# Two things codex does not have:
#   * No --append-system-prompt. Writing the managed-worker instructions into
#     the worktree's AGENTS.md would pollute the diff the worker then commits,
#     so they are prepended to the initial prompt instead. Weaker than a real
#     system prompt — the model can be talked out of them — but non-invasive.
#   * No --continue. Resuming is the `resume --last` subcommand, which must come
#     before any flags.
#
# A member gets --no-daemon. Otherwise codex (0.180) runs its hooks in a server that
# all open codex sessions share, with another one's TMUX_PANE, and until its
# conversation is known nothing tells whose they are (issue #125). `codex queue`
# reaches it all the same. An older codex has neither the server nor the flag.
#
# Sandbox/approval flags (--full-auto, --sandbox, -a) go through
# DELTA_AGENT_FLAGS verbatim.

delta_agent_argv() {
	agent_argv=()

	# `resume` is a subcommand, so it has to precede every flag. A specific
	# thread id beats --last, with no fresh fallback — see the claude adapter
	# for why a failed resume must not turn into a second run of the task.
	if [[ -n $DELTA_AGENT_RESUME ]]; then
		agent_argv+=(resume "$DELTA_AGENT_RESUME")
		agent_resume_id_honored=1
	elif [[ -z $DELTA_AGENT_PROMPT ]]; then
		agent_argv+=(resume --last)
		agent_argv_fresh_set=1
	fi

	[[ -n $DELTA_AGENT_MODEL ]] && agent_argv+=(--model "$DELTA_AGENT_MODEL")
	[[ -n $DELTA_AGENT_FLAGS ]] && agent_argv+=(${=DELTA_AGENT_FLAGS})
	# codex refuses it next to --remote, which names a server itself.
	if [[ -n $DELTA_AGENT_MANAGED && " $DELTA_AGENT_FLAGS " != *' --'(no-daemon|remote)[\ =]* ]] \
		&& "${agent:-codex}" --help 2>/dev/null | grep -q -- --no-daemon; then
		agent_argv+=(--no-daemon)
	fi

	if (( ${+agent_argv_fresh_set} )); then
		agent_argv_fresh=("${(@)agent_argv[3,-1]}")
	fi

	if [[ -n $DELTA_AGENT_PROMPT && -z $DELTA_AGENT_RESUME ]]; then
		local prompt="$DELTA_AGENT_PROMPT"
		[[ -n $DELTA_AGENT_SYSTEM ]] && prompt="${DELTA_AGENT_SYSTEM}"$'\n\n'"${prompt}"
		agent_argv+=("$prompt")
	fi
}
