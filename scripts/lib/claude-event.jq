# A Claude Code hook payload as two lines: its session id, and what
# `tmux-apex.sh event` should record about it (DELTA_AGENT_EVENT, see
# claude-waiting.sh). Run by agent-tmux-status.sh.

# One line, short enough for a ping. Cut before gsub, for a large tool input.
def line: tostring | .[0:2000] | gsub("[[:cntrl:][:space:]]+"; " ")
	| sub("^ "; "") | sub(" $"; "")
	| if length > 220 then .[0:217] + "..." else . end;

# Tells two calls of one tool apart without storing what is in them.
def key: (.tool_input | tojson) as $s
	| "\($s | length):\(reduce ($s[0:500] | explode[]) as $c (0; (. * 31 + $c) % 1000000007))";

def asked: . as $p | (.tool_input // {}) as $i
	| (if ($p.agent_type // "") != "" and ($p.agent_id // "") != ""
		then "[\($p.agent_type) agent] " else "" end)
	+ if .tool_name == "AskUserQuestion" then
		[$i.questions[]? | "\(.question) (\([.options[]?.label] | join(" / ")))"] | join(" | ")
	elif .tool_name == "ExitPlanMode" then "Plan approval: \($i.plan // "")"
	else "\(.tool_name): "
		+ (first($i | (.command?, .file_path?, .notebook_path?, .url?, .query?) | strings) // ($i | tojson))
		+ (if ($i.description? // "") != "" then " (\($i.description))" else "" end)
	end | line;

def event:
	if .hook_event_name == "PreToolUse" then {event: "call", id: .tool_use_id, tool: .tool_name, key: key}
	elif .hook_event_name == "PermissionRequest" then {event: "prompt", tool: .tool_name, key: key, title: asked}
	elif .hook_event_name == "Notification" and (.notification_type // "") != "" then
		{event: "notice", kind: .notification_type, title: (.message // "" | line)}
	elif .hook_event_name == "PostToolBatch" then {event: "batch"}
	elif .hook_event_name == "Interrupt" then {event: "interrupt"}
	# The agents that still run. "*" for a task whose agents are not listed: a
	# workflow has an id of its own, and so may kinds this does not know. Null, not
	# [], from a version that does not say.
	elif .hook_event_name == "Stop" then
		{event: "stop", running: (if .background_tasks then [.background_tasks[]
			| if .type | IN("subagent", "shell", "monitor", "cloud session", "MCP task")
				then .id else "*" end] else null end)}
	elif .hook_event_name == "SessionStart" then {event: "session"}
	else empty end
	+ {from: "claude"};

(.session_id // ""),
(. as $p | event + {agent: ($p.agent_id // ""), transcript: ($p.transcript_path // ""), t: (now | floor)} | tojson)
