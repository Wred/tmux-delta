# What a Claude Code member is waiting for, from its hooks rather than its
# screen (issue #111). Sourced by tmux-apex.sh after apex-state.sh.
#
# Kept in the member's record under `claude`:
#
#   prompts     permission requests not known to be answered, oldest first:
#               {id, agent, tool, title, since}. Questions and plan approval
#               are requests too. agent is "" for the main conversation.
#   notice      {kind, title, since}: the last Notification of a kind used
#               here, until the member moves on
#   calls       recent tool calls. A PermissionRequest has no tool_use_id, so
#               it is looked up here
#   transcript  the main conversation's transcript
#
# No event says "the user answered", and what does fire differs (2.1.358):
#
#   approved                     PostToolBatch, once the tool has finished
#   declined, Esc                Interrupt; in a subagent, its PostToolBatch
#   blocked after the countdown  PostToolBatch
#   its subagent is killed       nothing; Stop no longer lists the subagent, or
#                                the workflow it was part of
#   Claude Code dies             nothing; the pane then has no agent, and
#                                registering or relinking the member starts
#                                afresh, and so does SessionStart
#
# Subagents run alongside the main conversation, so an event only settles the
# prompts of the agent it came from. While an approved tool runs, only the
# transcript tells: see _claude_prompt_state.

# Applies ._event, as claude-event.jq makes them, to a record.
_APEX_CLAUDE_EVENT_JQ='
	._event as $e | del(._event)
	| (.claude.prompts // []) as $p | (.claude.calls // []) as $c
	| .claude = ((.claude // {})
		+ (if $e.transcript != "" then {transcript: $e.transcript} else {} end)
		+ if $e.event == "call" then
			{calls: ([$c[] | select(.id != $e.id)] + [$e | {id, agent, tool, key}])[-40:]}
		elif $e.event == "prompt" then
			# The newest that no other prompt has taken: the same command may
			# have been run before.
			[$c[] | select(.agent == $e.agent and .tool == $e.tool)
				| select(.id as $id | all($p[]; .id != $id))] as $m
			| (([$m[] | select(.key == $e.key)] | last) // ($m | last) // {}) as $call
			| {prompts: ($p + [{id: ($call.id // ""), agent: $e.agent, tool: $e.tool,
				title: $e.title, since: $e.t}])[-20:]}
		elif $e.event == "notice" then
			(if $e.kind == "permission_prompt" or $e.kind == "idle_prompt"
				then {notice: {kind: $e.kind, title: $e.title, since: $e.t}} else {} end)
			# Not sent while anything still runs, subagents included.
			+ (if $e.kind == "idle_prompt" then {prompts: []} else {} end)
		elif $e.event == "batch" then
			{prompts: [$p[] | select(.agent != $e.agent)], calls: [$c[] | select(.agent != $e.agent)]}
		elif $e.event == "interrupt" then {prompts: [$p[] | select(.agent != "")]}
		elif $e.event == "stop" then
			{prompts: [$p[] | select(.agent != "")
				| select($e.running == null or (.agent as $a | any($e.running[]; . == $a or . == "*")))]}
		elif $e.event == "session" then {prompts: [], calls: []}
		else {} end)
	| if ($e.event | IN("batch", "interrupt", "stop", "session")) and (.claude.prompts | length) == 0
		then .claude.notice = null else . end'

# _claude_prompt_state <transcript> <agent> <tool-use-id> — "started <when>" once
# the tool runs, "done <when>" once it has a result (a refusal is one), in epoch
# seconds, and nothing while neither is known. `call-started` is not documented.
# It was first seen in 2.1.352, and not for read-only tools or in subagents. A
# prompt then stays open until the next hook: reported too long, not missed.
_claude_prompt_state() {
	local file="$1" agent="$2" id="$3"
	[[ -n $file && -n $id ]] || return 0
	if [[ -n $agent ]]; then
		local -a own=("${file%.jsonl}"/subagents/{,workflows/*/}"agent-${agent}.jsonl"(N))
		file=${own[1]:-}
	fi
	[[ -r $file ]] || return 0
	# Line by line, since the last one may be half written.
	grep -F -- "$id" "$file" 2>/dev/null | jq -rR --arg id "$id" 'fromjson?
		| (try (.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601) catch 0) as $at
		| if .type == "call-started" and .toolUseId == $id then "started \($at)"
		  elif any(.message.content[]?; .tool_use_id? == $id) then "done \($at)" else empty end' \
		2>/dev/null | head -n 1
}

# _claude_waiting <manager> <member> — "<state>\t<detail>", or nothing when the
# hooks do not say:
#   permission-prompt  a request is open; the detail quotes it
#   permission-notice  Claude Code reported a prompt but not which: a sandboxed
#                      command's network request, or hooks from before this.
#                      Those hooks do not say when it is declined either, so an
#                      input box on screen outweighs this one
#   answered          it reported one, since approved, and the tool still runs
#   idle               it reported that it is waiting for a message
_claude_waiting() {
	local rec transcript line first="" kind title how=""
	local -a f state
	integer open=0 since=0
	rec=$(jq -c 'select((.agent // "") == "" or .agent == "claude") | .claude // empty' \
		"$(apex_member_file "$1" "$2")" 2>/dev/null)
	[[ -n $rec ]] || return 0
	f=("${(@f)$(printf '%s' "$rec" | jq -r '.transcript // "", .notice.kind // "", .notice.since // 0, .notice.title // ""')}")
	transcript=$f[1] kind=$f[2] since=$f[3] title=$f[4]
	for line in "${(@f)$(printf '%s' "$rec" | jq -r '.prompts[]? | [.id, .agent, .title] | join("\u001f")')}"; do
		[[ -n $line ]] || continue
		f=("${(@ps:\x1f:)line}")
		state=(${=$(_claude_prompt_state "$transcript" "$f[2]" "$f[1]")})
		if (( ! ${#state} )); then
			(( ++open ))
			[[ -n $first ]] || first=$f[3]
		elif (( state[2] >= since )) && [[ $how != started ]]; then
			# Settled since the notification, so this is the one it was about.
			how=$state[1]
		fi
	done
	if (( open )); then
		(( open > 1 )) && first+=" (+$(( open - 1 )) more waiting)"
		print -r -- "permission-prompt	$first"
		return 0
	fi
	case $kind:$how in
		permission_prompt:started) print -r -- "answered	" ;;
		permission_prompt:)        print -r -- "permission-notice	$title" ;;
		idle_prompt:*)             print -r -- "idle	" ;;
	esac
	return 0
}
