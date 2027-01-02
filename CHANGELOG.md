# Changelog

Versions are git tags (`vX.Y.Z`). TPM follows the default branch unless you pin
a tag, e.g. `set -g @plugin 'Wred/tmux-delta#v0.1.0'`.

## Unreleased

- **A question before a delete says when it could not check for uncommitted
  changes, and why.** With a broken index, a `.git` that cannot be read or no git,
  `M-x`, `ctrl-x`, `M-d` and `gwtrm` asked as for a clean worktree, or, `M-d`, as
  for a changed one. `M-d` says only that it could not check, not why. It killed a
  session without asking when its `.git` directory could not be read or was
  damaged. `reap`, also with `--force`, leaves a worktree that cannot be checked.
  Reload tmux to get the new `M-d` question.
- With `status.showUntrackedFiles=no`, a worktree with only new files no longer
  counts as clean before it is removed. `M-d`, which deletes no file, still goes
  by that setting.
- Deleting a root repo says when it could not check for commits that are on no
  remote, as with a broken branch. It asked as if there were none.
- **The background logs have a size limit while tmux runs**, not only when the
  plugin loads: `run-shell.log`, `watch.log` and each manager's `run-shell.log`
  move to `.old` at 1 MB. The PR status daemon no longer keeps writing to a moved
  log.
- A watcher that ends because its manager left apex mode removes its `watch.pid`.
- **With the `gh` that Ubuntu packages (2.46), the PR pill has its CI icon again.**
  It says what GitHub's own state says: a cancelled or failed run counts even when
  a later run of the same name passed.
- **The picker asks about an issue's existing PR.** It looked for it in a way that
  no tested `gh` answers (2.46, 2.108), so it made a second branch without asking.
  The agent prompts and the review skill no longer use `gh` commands that 2.46
  fails on. `doctor` warns about an older `gh`.
- **The picker leaves out folders with a control character in their name**, such
  as a tab, a newline or an escape sequence. Such a name was cut or changed in its
  row, so delete and open could act on the folder beside it that the rest names.
  Neither these folders nor their sessions are listed now, in Sessions,
  Directories and Worktrees.
- **Delete no longer removes another folder for one with a newline.** `M-x` in a
  folder whose name ends in a newline, and `ctrl-x` on a session whose folder is a
  symlink to one, removed the worktree or whole repository with the shorter name.
  Both now refuse a newline and say why. A session of such a folder also no longer
  counts as the other folder's. In a locale that is not UTF-8, `M-x` and `M-d` no
  longer read a tab or a newline in the pane's folder as `_`.
- **No agent is started in a folder with a newline in its name.** The layout
  script started it in the folder with the shorter name; it now says why and
  stops.
- **`ctrl-e` in the picker works again on Linux.** It lost its `PATH` before it
  could open the file manager.
- **apex no longer types into a pane that is in copy mode, or in the tree of
  `choose-tree`.** A `send` there could wait for ever, or report success while
  nothing arrived, and its letters acted on the mode. It is now refused with the
  reason, and the mode is left as it is. The watcher nudges a manager later. A
  paired review that meets one stops as stuck until `pair-resume`.
- **`reap` no longer removes a worktree where a process of the closed pane still
  runs.** It waited for one, but a second `reap` right after did not know of it. That
  one now holds the member until the process has ended, also when the first was
  stopped half way.
- **`reap` no longer starts a removal that git cannot finish.** With a read-only folder
  in the worktree, or one that a container made as root, git deleted a part, forgot the
  worktree and left the folder, and every later `reap` only said `could not read git
  state`. Such a folder is now named before anything is closed. For a folder that git no
  longer has as a worktree, `reap` says so, and to look through it before deleting it.
- **`reap` holds a worktree with a submodule checked out**, which it offered and then
  could not remove. `reap --force` now removes it.
- On Linux, `reap` no longer takes a process in a sandbox for one of the member's pane
  because their terminals have the same number. A file marked `skip-worktree` or
  `assume-unchanged`, with CRLF line endings in the repository too, no longer counts as
  changed.
- A message of some 16,000 characters or more to an agent other than codex was not
  typed at all. It now arrives.
- With opencode, a command no longer gets another pane's `TMUX_PANE` when a second
  TUI opens the conversation during a turn; the pill no longer stays on "working"
  after the conversation is deleted, or lost to another pane; and typing on right
  after Return in a new conversation no longer leaves the pane on the old one. A pane
  where text was just deleted no longer takes a conversation because of a message sent
  from another pane. `doctor` finds an opencode started as `opencode2` or through
  `npx`, also with no `opencode` on the PATH, and no longer reports a second one in the
  manager's session as having no conversation.
- **Removing or opening a worktree no longer touches another folder's session.**
  Sessions went by the folder's name alone, so two folders with one name (or
  `app:0` and `app`, `a.b` and `a_b`) shared a session. The session's path is now
  compared too. When another folder's session has the name, opening says so and
  does nothing; close or rename that session first. A session of a folder inside
  a worktree counts as another folder's.
- **`gwtrm` removes only what was named.** `gwtrm docs` beside an ordinary folder
  `docs` could remove `x/docs`, and a tag with the name of the branch could make it
  delete the branch `heads/<name>`. Where a name is both a worktree here and
  another branch, it now stops and asks for one.
- **`gwtrm` no longer deletes the default branch**, also not through `reap`:
  `main`, `master`, and the one `origin/HEAD` names. A worktree on it is removed
  and the branch stays; the message says how to delete it by hand.
- Two starts of one folder at the same time now share the session: both opens
  succeed, and of two apex spawns each gets its agent.
- A refused open or switch in the picker waits for a key and closes the popup. A
  refused apex spawn never waits for one.
- `gwta` refuses a branch name that begins with `-`, a repo's folder name is shown
  as it is when deleting it is refused, and a session whose name ends in `;` gets
  its label and its dev layout.
- ctrl-x in `tmux-worktree.sh` no longer reads `\t` in a path as a tab.
- **A pane no longer drops into view mode by itself.** What tmux-delta ran in the
  background could print over a pane, which then took your keys, and apex's
  messages, until you left the mode. Starting the watcher twice at once did that.
  The output now goes to logs: `run-shell.log` in `~/.cache/tmux-delta/`, and
  `watch.log` beside each manager's apex state. `watch --status` and `doctor`
  quote the latter when no watcher is running. If you copied the TPM line from
  `examples/tmux.conf`, copy it again.
- **Security: a folder or branch name is no longer run as a command.** It could
  happen when tmux-delta made a session for it, when you switched to that
  session, and again through apex's timers after an agent's turn. A branch from
  somebody else could carry such a name. Names and paths holding `#` now arrive
  unchanged, too. Update, then reload tmux.
- Alt+d (`session_kill`) now kills without asking only when it can tell that
  nothing uncommitted is lost. It killed a session with changes when `git status`
  failed, and an unusual folder name could run as a command there.
- **A repo with a space in its path now works, in the picker, `gwt`, the pills and
  apex.** The path was cut at the space, so another folder of that shorter name
  was taken for it: removing a worktree row offered to delete that repo, `gwtrm`
  could delete its branch, and apex managed it instead.
- **A name that is part of another no longer picks the other worktree.** Typing
  `fix` or `fix-1` with `fix-12` there could open `fix-12`. When `git worktree add`
  fails, `gwta` now stops, and `gwtrm a/b` leaves the worktree of `a-b` alone.
- **`gwtrm <branch>` removes only the folder `gwta` would have made.** When the
  branch is checked out somewhere else, or that folder is detached from a branch
  git cannot name, it removes nothing and says to pass the path.
- The picker no longer acts on another folder when a path ends in a space, and
  finds a worktree whose branch is being rebased or bisected.
- A repo path that contains `#[` gets the apex settings popup like any other.
- **Security: a title, a label or a branch name from somebody else is only text now.**
  The title of an issue or a PR could add rows to the picker's lists that open
  something else. Through the pills, a title, an author or a branch could send
  control sequences to your terminal. `gh` took a PR's branch that begins with a dash
  for an option. And the commands that apex gives the manager did not quote the
  member's name.
- **A PR from a fork now opens with the PR's code.** The picker went by the branch
  name alone, so you got a new branch from the default one, or a branch of your own
  with the same name. Now the worktree is at the PR's head commit, in a branch
  `fork-pr-<number>`, or the picker says why not and opens nothing. Worktrees that were
  made for such a PR before are left as they are; remove them yourself. The same goes
  for a PR from a branch of `upstream`, if your `origin` is your own fork.
- **A PR of your own repo opens at its head commit too, if you don't have its branch.**
  A branch that was pushed after your last fetch gave you a new one from the default
  branch, and one with newer commits an old state. Now it is fetched first, and if that
  fails, nothing is opened. A branch or worktree that you have already is left as it is,
  and the picker says so if it doesn't have the PR's head commit.
- **Security: nothing of a fork runs because you open its PR.** Git hooks, filters and
  `.envrc` are off in that worktree, and the editor and the agent start only after you
  say yes there. apex starts no agent in it at all. Claude Code, codex and opencode can
  run what a folder brings without asking. Where tmux-delta can't find out whose folder
  it is, as in the worktrees of a repository that you have moved, it asks too. See "Pull
  requests from another repository" in the README, also for what is not covered.
- **The picker goes by a PR's number, not its branch.** One whose branch is named like
  a number, or like another PR's branch, was taken for the other one. The mark for an
  open session had the same problem.
- `tmux-apex.sh spawn --review-pr` refuses a PR from a fork for now, and says so.
- "Review all" in the Ready tab goes on when one of the PRs cannot be opened.
- In apex, the pills and messages to an agent, a `;` at the end of a name or a text
  no longer ends the tmux command early. For a branch named like that,
  `tmux-apex.sh spawn` reported an agent and started none.
- A user and password in a remote's URL no longer become part of a file name in
  `~/.cache/tmux-git-service/`. If you use such URLs, look there for files from before
  and delete them.
- If tmux's `default-shell` is fish: its config is no longer read on the way to an
  agent's pane, which starts with `direnv` and `zsh`. Set what the agent needs in
  `~/.zshenv` or `.envrc`.
- One title with a backslash in it no longer empties the picker's Issues or PRs tab.
- The pills show titles, names and the kube context as they are written: `#[...]` in
  one changed the colours of the status line, and a `;` at the end was lost.
- An apex answer stored earlier from a repo with a space in its path may still
  sit under the key of the repo at the cut-off path, and count there. To remove
  it, run `tmux-apex.sh authority --revoke` in that other repo.
- **opencode 2.x is supported, and 1.x no longer is.** With 2.x the plugin did not load,
  so there was no pill, and apex messages did not reach the open conversation. Now they
  do, also with several opencode panes open, and an opencode manager gets its pings
  without typing, by `@apex_wake_mode`. The installer replaces the old link; restart an
  opencode that does not show a pill after that.
- `spawn --agent opencode` works with opencode 2.x, which has no `--model`. A model
  that opencode does not have is refused in the pane, instead of leaving a worker that
  never starts.
- `send` to an opencode whose plugin is not loaded fails and says so, and nothing is
  typed there. `tmux-apex.sh doctor` names the panes where it is loaded and where it is
  not, and both doctors say when opencode is too old. `send` and `tmux-apex.sh doctor`
  also say when a pane has no conversation of its own, and so leaves its messages unread.
- **Turning apex mode on in a repo for the first time now shows its settings and
  asks you to accept them**, in a tmux popup when an agent turns it on.
  Auto-merge and auto-reap are preselected, and count only once you type `accept`;
  merging on apex's own review stays off. Stored answers are kept.
- New setting `authority --auto-reap yes|no`. In a repo nobody has answered for,
  apex now asks before reaping after a merge.
- **The installer offers to set the Nerd Font in your terminals.** It asks which you
  use, shows each change before it makes it, backs up the file and prints how to
  undo it. Where a terminal has no safe way to set it, it prints the line to add.
  `scripts/configure-terminal-font.sh` does the same on its own.
- With `/tmp` full, a relinked pane no longer gets an empty role, a shared codex
  is no longer taken for the caller's own, `spawn --profile` no longer refuses a
  known profile or drops its model and flags, and `recover` still finds a pi
  conversation.
- A broken inbox line is now reported to the member, by pi and opencode too. One
  that a full disk left without its newline no longer takes the next message
  with it.
- **apex no longer types into the box codex shows while it starts, resumes or forks
  a session.** A question can replace that box, and typed text could decline the
  one whether to trust the folder. apex now waits for a box with a conversation
  behind it, and pastes its text into codex, which its questions do not take for
  an answer. A codex pane in copy mode or another tmux mode is not typed into: tmux
  would paste without what marks a paste, and keep the Enter. A long message
  typed into codex now arrives; it could be reported as sent and be lost.
- **`recover` no longer waits at codex's questions**: whether to trust the folder
  or to open an untrusted one, which directory to resume in, and hooks to review.
  It goes on to the next member and says what is waiting, and `status` shows that
  member as needing attention, as at "Submit with unanswered questions?". `recover`
  does not answer them.
- A codex question is also recognised when the interrupt key is remapped.
- A codex member whose draft or reply quotes the footer of a question's notes
  field is no longer shown as waiting for an answer.
- **A message to a member whose session is renamed, or that is recovered, no longer
  gets lost when that hangs for a few seconds.** A second attempt now leaves the member
  as it is, instead of going on beside the first one. And a status update that was held
  up in that moment no longer brings back the member's old record, which could lose the
  messages too.
- `recover` brings a member whose agent has exited back in the session its pane is in.
  After a rename it could make a second session, under the old name.
- When an agent comes back in a new pane and its member cannot be moved there yet
  (disk full, another move hanging), `recover` no longer offers a second agent and
  `reap` no longer takes the member for dead. Its next hook or message check tries again,
  and a paired review waits for that before it is reported as stuck.
- **`reap` without `--force` keeps more that would be lost.** It waits for what
  ran in a member's pane to end, and what that wrote by then stays, with the
  branch and the record. A write after this last look can still be lost, unless
  git itself refuses it. A branch that has moved since is not deleted. Changes to
  files marked `skip-worktree` or `assume-unchanged`,
  directories that cannot be read, and what a rule such as `/data/[^.]*` matches
  hold the member.
- A branch no longer gets the cached PR of another that differs only in
  characters such as `/` and `_`.
- A member's message is no longer lost when `check` cannot print it (full disk,
  `jq` failing, reader gone): it stays unread, the manager is told, and it arrives
  later. Plain `check` no longer drops the messages after an inbox line that is
  not valid JSON. pi and opencode members now get a backlog over 1 MiB
  whole.
- **`reap` no longer deletes ignored files without saying so.** An ignored file
  that the main tree does not have, with the same content, now holds the member,
  unless it is in an ignored directory that a rule names or that ignores itself,
  or a tool writes it again by itself (such as `.coverage` or `*.pyc`). `reap`
  names the ignored files it removes.
- `reap --yes` checks each member again right before removing it, so work done
  after the list was printed is kept.
- `reap` says when it could not read a merged PR's head, and no longer calls the
  commits unpushed.
- In a worktree with a long path, a new branch no longer gets the cached PR of
  the old one.
- **A message codex did not answer for in time is no longer typed as well**, which
  could deliver it twice. `send` says that codex may have it. A pair loop stays
  armed and tells the manager.
- **Approvals for MCP tools, and codex's and MCP servers' questions, are
  recognised.** `status` shows them instead of `unknown`, and `polite` holds pings
  while one is open.
- `recover` no longer gives up on nudging a codex member whose input box is not
  drawn yet, and a nudge that fails no longer claims the member is at an empty prompt.
- The `PAIRED REVIEW WAITING` note, that a worker went idle without pushing, reaches
  the manager also when its idle ping was already delivered.
- apex no longer types into an MCP approval of a codex that runs as `node` and is
  not a member.
- When unsent text in a codex box cannot be cleared, neither the message nor the
  event log claims that it was appended to.
- `doctor` says when events wait for apex to see which conversation the manager's
  pane shows, and, run from a codex it cannot place, why.
- A codex whose prompt mentions `--no-daemon` is no longer taken to have the option
  (Linux).
- pi and opencode members no longer get a message that `check` could not mark as
  handled, which then arrived a second time. A member whose inbox lock file cannot be
  written is now reported as having its messages held back, and a member reaped while
  `pending` runs is no longer counted as one.
- `recover` no longer lists a live member whose record it could not move to its
  new name. While such a move keeps failing (disk full, state directory not
  writable), a message to a member with in-process delivery can take up to 30
  seconds to arrive.
- **Another codex session no longer ends a codex manager's role or changes another
  pane's status.** codex 0.180 runs the hooks and commands of all open codex sessions
  in one shared server, as if they came from the pane that started it. Apex now goes by
  the conversation, and when it cannot tell the pane it changes nothing, and `init` says
  so. Members are started with `codex --no-daemon`, which avoids this; start a codex
  manager that way too. `doctor` names the ones that are exposed.
- Events are no longer handed to a codex conversation that the manager's pane has left
  with `/new`. They stay pending until `init` is run in the new one.
- `send` to a codex member goes to that member's conversation. It went to the newest in
  the worktree, which could be its reviewer's.
- `codex exec` run by a manager or member no longer acts as if it were that agent.
- `tmux-apex.sh` refuses to run in codex's sandbox, where it cannot tell which codex
  runs it. Let codex run it outside the sandbox. `doctor` and `help` still work there.
- Two or more codex sessions that run without `--no-daemon` no longer get a pill, as it
  could appear on the wrong pane. Start them with `codex --no-daemon` to get one each.
- `reap` no longer holds back a member for unpushed commits because another PR
  landed after its own was squash-merged. Commits up to the merged PR's head
  count as merged; commits made after it, and uncommitted changes, still hold the
  member.
- **`reap` closes fewer sessions.** Never the manager's, none of your own, and
  none where a program or script of yours is running or suspended; it names those
  and says why. A member whose worktree the manager is in is not reaped at all.
  tmux-delta now marks the sessions it makes. Sessions from before that are
  closed only if an apex spawn made them in the worktree for the task being
  reaped; close any other by hand.
- Messages and pings are no longer delivered again and again while apex cannot
  save that it delivered them (disk full, state directory not writable). They are
  held back until it can, and `status` lists held member messages.
- **Nothing is typed into a codex pane unless its empty input box is on screen.**
  codex's approval dialog was not recognised, so a typed message could approve a
  command. `send` and pair relays now say why they typed nothing, a draft in a
  codex member's box is left alone unless apex left it there, `status` shows a codex approval as
  `permission-prompt`, and `polite` holds a codex manager's ping back while it asks.
- `send` to a codex member whose codex has no `queue` command falls back to typing
  instead of failing.
- **Apex no longer types into Claude Code.** Pings to a Claude manager, and `send`
  and pair relays to a Claude member, used to go through the input box, where they
  could be spliced into or clear a draft. They are now delivered in-process by a
  background hook, as they already were for pi and opencode. `@apex_wake_mode`
  (`quiet`, `polite`, `eager`) applies to Claude managers too. Restart running
  Claude sessions to pick it up; needs Claude Code 2.1.287 or later, and older
  versions are typed into as before.
- **Apex no longer types into a codex manager.** Pings are handed over with `codex
  queue`, which starts a turn and leaves a draft in the input box alone.
  `@apex_wake_mode` applies; `polite` also waits for a running turn to end. It is
  typed into only when no conversation is known, its last turn was interrupted (codex
  then leaves its queue alone) or the call fails, and then only into an empty input
  box: codex's box used to read as empty whatever was in it.
  When neither works, `doctor`, the event log and a tmux message say so.
- **A blocked Claude Code worker is recognised by its hooks, not its screen**, so
  a release that draws dialogs differently no longer hides one. The ping quotes
  the command or question, and says which subagent asks. The report clears when
  the prompt is approved, declined, dismissed or blocked by its countdown, and
  nothing is typed into a worker with a prompt open. Restart running Claude
  sessions to pick it up; older versions fall back to reading the pane.
- `tmux-apex.sh doctor` says whether the manager is woken in-process, through `codex
  queue`, or by typing.
- An event can no longer reach a manager twice when two of its hooks ask at once.
- A session pill's agent icons are redrawn when apex registers or relinks a
  member. Before, that only happened when `tmux-apex.sh` was run from `scripts/`.
- A member relinked to a new pane is no longer raised again as
  `attention(unknown)`. One whose pane has closed, or is back at a shell, is
  reported as `agent-exited` by pings and `status`, and `recover` now restarts
  those left at a shell too.
- The manager is now pinged, once, when a member's agent dies. An agent started
  again in the same pane no longer leaves the member reported as waiting, a
  relinked half of a paired review no longer leaves the loop stuck, and `reap`
  no longer raises a ping for the member it is removing.
- Renaming a member's session, moving its pane to another session, or `recover`
  no longer loses its unread messages or ends its paired review as stuck. The
  member keeps one record, and commands accept its old name too. `recover` and
  `relink` after a tmux restart no longer overwrite the record of another dead
  member whose pane id came back.
- `reap` no longer removes a worktree that a live member still works in after its
  session was renamed, kills the pane of another member that got a dead one's pane
  id, or kills a session whose name only begins with the reaped one's. It now does
  close the session of a reaped member that was renamed. Where it is unclear whether
  a member is alive, `reap` and `recover` say so and leave it alone, and `status`
  shows how to settle it.
- A full disk no longer empties the records of apex members. A write that fails
  leaves the file as it was.
- The manager is told when a relay was never sent and its sender has since been
  removed. Before, it waited for the other half to do something.

## 0.1.0 — 2026-12-22

The first tagged release. Until now tmux-delta was only ever the tip of `main`.
Needs tmux ≥ 3.6, fzf, git, jq and zsh; see the README for the full list.

### Picker and status bar

- **Picker** (`C-g`): a tabbed fzf popup over Sessions, Directories, Worktrees,
  Issues, PRs and Ready-for-review PRs. `ctrl-o` opens in the browser (over ssh
  it shows a clickable link and copies it), `ctrl-e` opens the file explorer,
  `ctrl-a` starts an autonomous agent on an issue, `ctrl-x` deletes.
- **Session pills**: a clickable pill per session with its PR number, title,
  CI/review/merged state and author, plus an activity icon for the coding agent
  running in it. A background daemon refreshes PR state every 60 s.
- **Git bar**: repo, branch with the host icon, window list and kube context.
  catppuccin/tmux is optional; without it a built-in palette is used.
- **Worktree helpers**: `gwta`, `gwtrm`, `gwtl`, `gwtp`. A new worktree gets the
  repo's `.envrc` copied in and `direnv allow`ed. The dev layout opens an editor
  and a coding agent beside it.

### Apex mode

One agent session plans work into GitHub issues, spawns workers in their own
worktrees and sessions, and tracks who is blocked and what is ready to merge.
`tmux-apex.sh` drives it: `init`, `spawn`, `send`, `status`, `link`, `authority`,
`reap`, `recover`, `stop`.

- Named spawn profiles, mixed teams (`--agent` per spawn), and an automatic
  worker/reviewer fix and re-review loop.
- Merge authority is a per-repo grant that is off by default and needs a
  terminal to give.
- `recover` rebuilds the panes a tmux crash took out and resumes each agent's
  own conversation.
- Pull-based pings with a background poller, so the manager hears about a
  worker going idle or stuck within about a second.
- The `delta-apex` (manager) and `delta-review` (reviewer) skills ship in the repo.

### Coding agents

claude, pi, codex and opencode have adapters (pi is the default); other agents
work through a fallback. Hooks and extensions are wired automatically whenever
tmux loads the plugin, and the Claude Code integration ships as a plugin.

### Keys and help

- An opt-in key preset (`set -g @tmux_delta_keys on`) for sessions, windows,
  panes and splits, each overridable with `@tmux_delta_key_<name>`. Over ssh
  the keys pass through to the remote tmux.
- `M-d` kills the session, asking first if the worktree has uncommitted changes.
- `M-x` deletes the session as `ctrl-x` does: a linked worktree goes with its
  branch, and a root repo goes with its folder once it has no worktrees.
  Deleting a root repo never runs unattended, and warns about uncommitted
  changes and commits that are on no remote.
- `M-/` opens a help popup: what tmux-delta is, every key as currently bound,
  and how to run apex mode.
- `PageUp` enters copy mode on a shell prompt and passes through to full-screen
  apps and agents.

### Setup

- `tmux-delta-doctor.sh` checks the tools and the tmux settings tmux-delta
  relies on; `tmux-apex.sh doctor` checks the agent hook wiring.
- A clean-install guide with an example `tmux.conf`.
- The test suites run on GitHub Actions.
- MIT licence.
