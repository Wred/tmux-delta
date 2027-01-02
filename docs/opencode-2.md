# opencode 2.x: what a plugin can see and do

Notes behind `extensions/opencode/tmux-status.js` and `scripts/lib/agents/opencode.sh`
(issue #104). Tried in the real TUI of opencode 2.7.0 with a stub model server, and read
in its source at tag `v2.7.0`. The notes for 1.x (issue #80) are in the git history.

## Where a plugin runs

- All TUIs share one background service, which runs the sessions. A **server plugin** runs
  in there, once per project folder, with the `TMUX_PANE` of the pane that happened to
  start the service. Nothing it gets says which TUI a session belongs to.
- A **TUI plugin** runs in the process of each TUI, with that pane's own environment.
  `ctx.ui.router.current()` is the session on screen. That is the only dependable link
  between a pane and a session, so the plugin is one of these.
- TUI plugins are taken from `<config>/opencode/plugins/<folder>/`, by `exports["./tui"]` in
  the folder's `package.json`. A link to a folder works; a single file does not. A changed
  file is loaded again in the running TUI: cleanup, then `setup`.

## What to look out for

- `ctx.data.listen` gets the events of **every** session, also those of other TUIs. Nothing
  in them says in which TUI a prompt was typed, and a TUI can show any session. So a pane
  claims its session in the pane option `@opencode_session`, and what apex has on record
  for a pane comes before any claim (see the head of the plugin).
- Input can be seen with `ctx.renderer.prependInputHandler`, which is not a documented API.
  It gets every key, Return included, before the input box does, and only in the TUI where
  it was pressed. `keyInput.on("keypress")` does not get the Return. A paste reaches neither
  as text, but the Return after it finds it in the box. By the time of
  `session.inbox.enqueued` the box is empty again. This tells which TUI a message came from;
  without the hook the plugin takes no other session than the first one shown.
- While the service is away, `client.session.get` fails at once with a `ClientError`, and
  for a session that was deleted with `SessionNotFoundError`. It takes about 3 ms otherwise.
  The plugin asks before it lets apex mark anything as read.
- A TUI sends its environment to the service for each session it shows, so the one that
  looked last decides what `TMUX_PANE` the session's commands get. Subagent sessions get
  none, and so the one of the service. A TUI does that also during a turn, and the next
  command gets the new one. Hence `session.environment` at the start of a turn, and again
  every second while it runs.
- `session.deleted` can end a turn without any event for that. With no other conversation
  open, nothing would report that it is over.
- Right after Return in a new conversation the input box is empty, and what is typed then
  stays in it. `session.inbox.enqueued` comes later: 0.23 to 0.47 s after Return at a load
  of 15 on 4 cores, and 0.73 to 1.37 s with the load rising to 24.
- A TUI's process is not always named `opencode` to tmux. The npm package (`@opencode/cli`)
  puts the native binary in place, never a `node` script, but installs it as `opencode2`
  too, and under `npx` the pane runs `npm`.
- `client.session.prompt` and `.synthetic` take a message `id` and accept the same one for
  the same session only once, also after it was delivered. For another session it is a
  `ConflictError`.
- `delivery: "queue"` waits for the end of the running turn, `"steer"` (the default) goes in
  at its next step. `resume: false` adds a message without starting a turn. A synthetic
  message without `description` does not show in the transcript.
- The draft in the input box survives all of these. To see whether there is one, the
  plugin looks for an input with text in `ctx.renderer.root`, which is not a documented API.

## Starting one

- The TUI has no `--model`. `OPENCODE_CONFIG_CONTENT` only works for the process that runs
  the session, which is the service.
- `--standalone` gives a TUI a server of its own. Do not use it for members: when the shared
  service starts meanwhile, it takes the running turn for an abandoned one and runs it a
  second time.
- `--prompt` is submitted once. If the model is not loaded at that moment, as when the
  service has just started, or does not exist, the text stays in the input box and nothing
  else happens. `opencode models` returns when they are loaded.
- `opencode api` starts the service when needed, answers in about 0.2 s, and exits 1 on an
  HTTP error.
