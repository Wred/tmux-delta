#!/usr/bin/env zsh
# Adapter: opencode 2.x. See ../agent-adapter.sh for the contract.
#
# The TUI has no option for a model or for extra instructions, and its environment
# does not configure the service that runs the session. So the conversation is made
# first, over opencode's API, with the model and the managed-worker instructions, and
# then opened with --session. `opencode api` starts the service when it is not running.
# A server of its own (--standalone) would take the configuration, but when the shared
# service starts next to it, that one runs the same turn a second time.
#
# The initial prompt is the --prompt flag, not a positional. The TUI submits it once,
# and when the model is not there yet, or not at all, it stays in the input box and
# nothing says so. `opencode models` waits until they are loaded, so it runs first.
#
# Permissions: --auto auto-approves, passed through DELTA_AGENT_FLAGS.

# _opencode_instruct <session> — gives it DELTA_AGENT_SYSTEM as real instructions.
_opencode_instruct() {
	"${agent:-opencode}" api put "/api/experimental/session/$1/instructions/entries/tmux-delta" \
		-d "$(jq -nc --arg v "$DELTA_AGENT_SYSTEM" '{value: $v}')" </dev/null >/dev/null 2>&1
}

# _opencode_create — prints the id of a new conversation with DELTA_AGENT_MODEL, or
# on failure what opencode said.
_opencode_create() {
	local body out id
	body=$(jq -nc --arg dir "${DELTA_AGENT_DIR:-$PWD}" --arg m "$DELTA_AGENT_MODEL" '
		{location: {directory: $dir}}
		+ if $m == "" then {} else {model: ($m | capture("^(?<providerID>[^/]+)/(?<id>[^#]+)(#(?<variant>.+))?$")
			| with_entries(select(.value != null)))} end')
	out=$("${agent:-opencode}" api post /api/session -d "$body" </dev/null 2>&1) \
		&& id=$(jq -er '.data.id' <<< "$out" 2>/dev/null) && print -r -- "$id" && return 0
	print -r -- "${${out##[[:space:]]#}[1,300]}"
	return 1
}

delta_agent_argv() {
	setopt localoptions extendedglob
	local id models prompt="$DELTA_AGENT_PROMPT"
	local -a match mbegin mend
	agent_argv=()
	[[ -n $DELTA_AGENT_FLAGS ]] && agent_argv+=(${=DELTA_AGENT_FLAGS})

	# One specific session beats both the prompt and --continue, with no fresh
	# fallback — see the claude adapter for why a failed resume must not turn
	# into a second run of the task. It still has its model and instructions; the
	# latter are only brought up to date.
	if [[ -n $DELTA_AGENT_RESUME ]]; then
		[[ -z $DELTA_AGENT_SYSTEM ]] || _opencode_instruct "$DELTA_AGENT_RESUME" || true
		agent_argv+=(--session "$DELTA_AGENT_RESUME")
		agent_resume_id_honored=1
		return 0
	fi

	if [[ -z $DELTA_AGENT_PROMPT ]]; then
		[[ -z $DELTA_AGENT_MODEL ]] \
			|| print -u2 -- "opencode takes no model for a conversation it continues; '$DELTA_AGENT_MODEL' is ignored."
		agent_argv_fresh=("${agent_argv[@]}")
		agent_argv_fresh_set=1
		agent_argv+=(--continue)
		return 0
	fi

	if [[ $("${agent:-opencode}" --version 2>/dev/null </dev/null) =~ '([0-9]+)\.[0-9.]+' ]] && (( match[1] < 2 )); then
		agent_refusal=("opencode $MATCH is too old: tmux-delta needs opencode 2.x. Run 'opencode upgrade'.")
		return 1
	fi
	if models=$(cd -q -- "${DELTA_AGENT_DIR:-$PWD}" && "${agent:-opencode}" models </dev/null 2>/dev/null) \
		&& [[ -n $DELTA_AGENT_MODEL && -z ${(M)${(f)models}:#${(b)${DELTA_AGENT_MODEL%%\#*}}} ]]; then
		agent_refusal=("opencode has no model '$DELTA_AGENT_MODEL' here. 'opencode models' lists them; it takes"
			"provider/model or provider/model#variant.")
		return 1
	fi

	if [[ -n $DELTA_AGENT_MODEL$DELTA_AGENT_SYSTEM ]]; then
		if [[ " $DELTA_AGENT_FLAGS " == *' --'(server|standalone)[\ =]* ]]; then
			agent_refusal=("opencode cannot be given a model or instructions with --server or --standalone.")
			return 1
		fi
		if ! id=$(_opencode_create); then
			agent_refusal=("opencode could not create a conversation${id:+: $id}")
			return 1
		fi
		# Weaker in the prompt, but better than a worker that does not know it is one.
		[[ -z $DELTA_AGENT_SYSTEM ]] || _opencode_instruct "$id" || prompt="${DELTA_AGENT_SYSTEM}"$'\n\n'"${prompt}"
		agent_argv+=(--session "$id")
	fi
	agent_argv+=(--prompt "$prompt")
}
