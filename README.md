# tmux-delta

A tmux plugin providing a unified session/worktree/issue/PR picker and a dynamic dual-status bar with git, GitHub PR, and Kubernetes context awareness.

## Features

- **Picker** (`C-g`): tabbed fzf UI — Sessions, Directories, Worktrees, Issues, PRs, Ready-for-review PRs
- **Session pills**: top status bar with per-session PR status icons and coding-agent activity indicator
- **Git bar**: bottom status bar with repo name, branch (with git host icon), window list, and kube context
- **Git worktree helpers**: `gwta`, `gwtrm`, `gwtl`, `gwtp` shell functions
- **Dev layout**: auto-opens nvim + coding agent split on new sessions
- **PR status daemon**: background refresh of CI/review state every 60 s
- **Help popup** (`M-/`, with the key preset on): what tmux-delta is, every key as currently bound, and how to run apex mode
- **Apex mode**: one agent session plans work, spawns worker agents in their own worktrees, and tracks who is blocked and what is ready to merge

## Requirements

**Required:**
- tmux ≥ 3.6
- fzf ≥ 0.45 (the picker uses `transform` actions)
- git
- jq (PR/issue formatting, most scripts, and all of apex mode)
- zsh (picker and gwt scripts use zsh-specific syntax)

**Soft (features degrade gracefully when absent):**
- [catppuccin/tmux](https://github.com/catppuccin/tmux) v2 — when present, tmux-delta auto-detects it (any load order, any flavor) and matches its active palette exactly; when absent, tmux-delta uses its own built-in palette (Catppuccin Mocha-equivalent by default, fully configurable — see Configuration below)
- `gh` — GitHub CLI (issues, PRs, browser open), 2.46 or newer (the oldest tested; Ubuntu packages it)
- `kubectl` — Kubernetes context pill
- `direnv` — per-directory KUBECONFIG support (kube pill falls back to global config)
- `nvim` — dev layout left pane
- a coding agent — `claude`, `pi`, `codex`, or `opencode` 2.x (see Coding agent below; others work via the fallback adapter)
- Nerd Fonts — icons in status bar

## Quick install (Ubuntu, macOS, Arch)

On a clean **Ubuntu 22.04+**, **Arch Linux**, or **Homebrew-supported macOS**
account, run the [installer](install.sh) as your normal user (not `sudo bash`):

```sh
curl -fsSL https://raw.githubusercontent.com/Wred/tmux-delta/main/install.sh \
  -o tmux-delta-install.sh &&
bash tmux-delta-install.sh
```

This downloads the complete script before executing it. To inspect it first,
run the download and `bash` commands separately. To pin the installer version,
replace `main` in the URL with a commit SHA.

From an existing checkout, just run `bash install.sh`.
The installer ends with a question about [your terminals](#terminal-font). For
an unattended install that has a terminal nobody types on (such as
`docker run -t`), run `bash install.sh < /dev/null` so that it does not wait.
If `curl` is missing, install it first:
- Ubuntu: `sudo apt-get update && sudo apt-get install -y curl`
- Arch: `sudo pacman -Syu --needed curl`
- macOS includes curl.

The installer selects the native package manager:
- **Ubuntu:** apt, with the version fallbacks described below.
- **macOS:** Homebrew, bootstrapped with its official installer if absent. This
  may prompt for your password and install Apple's Command Line Tools. Both
  Intel and Apple Silicon paths are detected and added to the shell setup.
- **Arch:** `pacman -Syu --needed`, including a **full system upgrade** to avoid
  unsupported partial upgrades. Pacman's confirmation prompt is kept.

It installs the required tools plus `gh`, `direnv`, Neovim and **JetBrains Mono
Nerd Font**; clones TPM, tmux-delta and Catppuccin v2; creates `~/.tmux.conf`
from the example; and adds the PATH, worktree helpers and `~/work` search
directory to `~/.zshrc`
(or `$ZDOTDIR/.zshrc`). It uses zsh inside tmux without changing your login shell.
No TPM key sequence is needed. Start a fresh terminal and run `tmux new -s delta`;
**Ctrl-g** opens the picker. The plugin itself sets `status-position top` on
every load, placing both status rows at the top regardless of the example config.

When Ubuntu's packages are too old, it builds tmux 3.6a and installs a pinned fzf
binary (amd64/arm64), verifying archive checksums first. These go in
`/usr/local`, ahead of the apt versions; apt will not update those copies.
The installer refuses an existing tmux config unless it created it, and re-runs
leave existing clones and installer-created config alone (it is not a plugin
updater; system dependencies may be upgraded). It does not reload or stop a
running tmux server.

**Font installation:** Arch uses `ttf-jetbrains-mono-nerd`; macOS uses Homebrew's
`font-jetbrains-mono-nerd-font` cask. Ubuntu reuses an installed JetBrainsMono Nerd
Font Mono, or downloads a checksum-verified Nerd Fonts v3.5.1 archive, installs
the Mono faces and license in `~/.local/share/fonts/JetBrainsMonoNerdFont`
(or `$XDG_DATA_HOME/fonts/JetBrainsMonoNerdFont`), and refreshes the font cache.
The Ubuntu font copy is not managed or updated by apt.

**Select the font:** the installer ends by asking which terminals you use and
offers to set the font in them. See [Terminal font](#terminal-font).

Run `gh auth login` for GitHub features and install your preferred coding agent
separately. Agent hooks are wired automatically when tmux-delta loads.

## Terminal font

The status bar needs a Nerd Font **in the terminal**, on the computer where the
terminal runs. [`scripts/configure-terminal-font.sh`](scripts/configure-terminal-font.sh)
asks which terminals you use and sets **JetBrainsMono Nerd Font Mono** in them.
The installer runs it at the end; you can also run it alone, at any time:

```sh
curl -fsSLO https://raw.githubusercontent.com/Wred/tmux-delta/main/scripts/configure-terminal-font.sh &&
bash configure-terminal-font.sh
```

It is one file that runs in bash 3.2 and needs nothing else from this
repository. The font has to be installed on that computer already; the script
checks. It changes only the font family, shows the old and new value and waits
for a yes. A changed file is backed up next to itself and the command that undoes
the change is printed. A symlinked config stays a symlink, and the file it points
to is changed. Running it again changes nothing.

Over SSH it changes nothing: copy it to your own computer and run it there. The
same goes for a run without a terminal to ask on.

| Terminal | What it changes | Prints the line or steps instead |
|---|---|---|
| GNOME Terminal | `font` and `use-system-font` of the default profile (`gsettings`); the size stays | when the font has variations or features after its size |
| Ptyxis | `font-name` and `use-system-font` (`gsettings`); the size stays | the same |
| Konsole | `Font` in your default profile; the size stays. Restart Konsole | when you have no profile of your own that sets a font |
| Ghostty | `font-family`; fallback fonts stay. Reload with ctrl+shift+, (cmd+shift+,) | with `config-file`, or when more than one file sets the font |
| kitty | `font_family` | with `globinclude`, `envinclude`, `geninclude` or continued lines |
| Alacritty | `family` in the `[font.normal]` table, which is added if there is no such setting | for inline and dotted settings, and for the old YAML config |
| WezTerm | nothing | always. Its built-in Nerd Font symbols show the icons without a change |
| VS Code's terminal | `terminal.integrated.fontFamily` in the default profile's user settings; comments stay | when the file cannot be parsed |
| Terminal.app | the font of the default profile (AppleScript); the size stays. macOS asks once whether the script may control Terminal | when Terminal cannot be scripted |
| iTerm2 | nothing | always: a script needs iTerm2's Python API, which you would have to enable first |
| others | nothing | select the font in the terminal's preferences |

Ghostty, kitty and Alacritty configs that start with a byte order mark are not
edited either. Flatpak installations keep their settings elsewhere and are not
covered. The macOS parts are tested with stand-ins only, not with the real
applications.

## Clean install

Starting from a machine with no tmux setup. Each step links to the section that
covers it in full.

1. **Install the tools.** tmux ≥ 3.6, fzf ≥ 0.45, git, jq and zsh are required; `gh`
   and a [Nerd Font](https://www.nerdfonts.com/) are strongly recommended. See
   [Requirements](#requirements). On macOS:
   `brew install tmux fzf git zsh gh jq`.
2. **Install TPM.** The example config in the next step expects it in
   `~/.tmux/plugins/tpm`:
   ```sh
   git clone https://github.com/tmux-plugins/tpm ~/.tmux/plugins/tpm
   ```
3. **Copy or adapt the example config.**
   [`examples/tmux.conf`](examples/tmux.conf) is a minimal, commented config
   that declares TPM and `Wred/tmux-delta` (catppuccin is an optional extra) and
   sets `detach-on-destroy off`, true colour, `extended-keys` and `mouse`. On a
   clean machine:
   ```sh
   curl -fsSL https://raw.githubusercontent.com/Wred/tmux-delta/main/examples/tmux.conf -o ~/.tmux.conf
   ```
   If you already have a `tmux.conf`, copy the parts you want instead.
   It pins TPM's plugin directory to `~/.tmux/plugins`, which is what the paths
   in the next step assume; if yours lives elsewhere (TPM defaults to
   `~/.config/tmux/plugins` when `~/.config/tmux/tmux.conf` exists), adjust them.
4. **Add the shell lines** to `~/.zshrc`: `scripts/` on your `PATH` and sourcing
   `gwt.zsh`. See [Installation §2](#2-shell-path-required-for-cli-use-and-send-keys-calls).
5. **Set `TMUX_SESSIONIZER_SEARCH_DIRS`** so the picker's Directories tab finds
   your projects. See [Search directories](#search-directories).
6. **Reload and install the plugins.** Start tmux (or run `tmux source ~/.tmux.conf`),
   then press `prefix` + `I` (capital i) to make TPM fetch tmux-delta. Open a new
   shell so step 4 takes effect. What to expect:
   - two status bars: session pills on top, repo, branch and windows below;
   - `C-g` opens the picker (see [Key bindings](#picker));
   - `status-interval` is 5 seconds unless you set it yourself (see
     [Configuration](#configuration));
   - on every load tmux-delta wires whichever coding agents it finds in the
     background and logs it to `~/.cache/tmux-delta/install-agent-hooks.log`; a
     missing `jq` or agent shows up there, not on screen. See
     [Installation §3](#3-coding-agent-hooks-optional--activity-pills-and-apex-mode-reporting).

## Installation

### 1. TPM (recommended)

```tmux
set -g @plugin 'Wred/tmux-delta'
```

**Optional:** if you use [catppuccin/tmux](https://github.com/catppuccin/tmux),
load it anywhere in your `tmux.conf` — order no longer matters, tmux-delta
detects it dynamically at render time:

```tmux
run '~/.config/tmux/plugins/tmux/catppuccin.tmux'
run '~/.tmux/plugins/tpm/tpm'
```

### 2. Shell PATH (required for CLI use and send-keys calls)

Add to your `.zshrc`:

```zsh
export PATH="$HOME/.tmux/plugins/tmux-delta/scripts:$PATH"
[[ -f "$HOME/.tmux/plugins/tmux-delta/scripts/gwt.zsh" ]] && \
  source "$HOME/.tmux/plugins/tmux-delta/scripts/gwt.zsh"
```

### 3. Coding-agent hooks (optional — activity pills and apex-mode reporting)

These hooks live outside this repo — as a Claude Code plugin, in each agent's
own extension directory, in `~/.codex/config.toml` — so cloning or
TPM-installing tmux-delta never installs them by itself. `tmux-delta.tmux`
closes that gap automatically: every time tmux (re)loads the plugin it
backgrounds `scripts/install-agent-hooks.sh`, which wires whichever of
Claude Code / pi / opencode / codex it finds installed, using absolute paths
resolved from wherever the repo actually is (TPM's `~/.tmux/plugins/tmux-delta`,
a manual clone elsewhere, doesn't matter). It's safe to re-run — a moved clone
or a stale wiring self-heals rather than duplicating — and it never touches
config it doesn't own (e.g. other hooks already in your Claude Code settings,
or an unrelated `notify` line in `config.toml`). Its output goes to
`~/.cache/tmux-delta/install-agent-hooks.log`, not the terminal, since
`run-shell` would show it over a pane.

For Claude Code specifically, this means `claude-plugin/`, a self-referencing
plugin marketplace shipped inside this repo (see issue #73) — not a
jq-merge into `~/.claude/settings.json`, which through 2b86ba6 is how this
used to work. Global settings a human might manage entirely by hand (e.g.
dotfiles) never needed to know tmux-delta's internal script paths, and now
they don't have to: installing wires the plugin instead, and the installer
migrates away any hook entries an older run of itself had jq-merged in.

Run it by hand if you want to see what it would do before the next reload
does it for you:

```zsh
~/.tmux/plugins/tmux-delta/scripts/install-agent-hooks.sh --dry-run
```

`scripts/agent-tmux-status.sh` drives the per-session activity indicators and,
in apex mode, forwards worker transitions to the manager. It takes one of three
verbs:

| Verb | Meaning | Unselected pill | Selected pill |
|------|---------|-----------------|---------------|
| `set` | agent is working | mauve 󱚣 `md-robot_excited` | 󱚤 `md-robot_excited_outline` |
| `notify` | agent is blocked on you | mauve 󱚟 `md-robot_confused` | 󱚠 `md-robot_confused_outline` |
| `clear` | agent is idle | pill's own text color 󱙺 `md-robot_outline` | pill's own text color 󰚩 `md-robot` |

Only one real accent color exists: mauve, for "working" or "blocked" (the two
are told apart by icon shape, not color). Idle isn't a color at all — it's
drawn in whatever fg the rest of that pill's text already is, so it reads as
part of the pill rather than a second signal next to it. That text color
differs by pill (plain fg normally, dark crust on the mauve-background
**selected** pill), which is why idle's glyph *shape* differs too: the outline
robot on a plain pill, the filled robot on the mauve one — whichever shape
isn't also used, on that pill, for "working"/"blocked", so the two states
never collide. For the same contrast reason, working/blocked switch to the
outline glyph on the selected pill, drawn in its dark foreground rather than
mauve (a *filled* mauve robot on a mauve pill would be invisible).

Beyond `@tmux_delta_agent_icons_max` agents (default 4) the remainder collapses
into a `+N` counter, coloured mauve if an active (working or blocked) agent is
hidden behind it, the pill's own text color otherwise, so a blocked agent in
the overflow still shows up. An *idle* pane whose foreground
command is no longer an agent (`@tmux_delta_apex_agent_cmds`) is dropped — pane
options outlive the agent process, and without that check an exited agent would
leave an idle robot on the pill forever.

A pane that has an apex role but has never fired a hook event is exempt from
that check: it was registered a moment ago and the agent is still launching, so
the pane is typically still showing the shell it was spawned from. Nothing has
been heard from it yet, so there is no stale presence to guard against, and the
icon appears at registration instead of a second later.

A pane reporting *working* or *blocked* is believed even when the foreground
command isn't an agent, since the agent's own tool call can put `git` or
anything else there and second-guessing it would blink the icon out mid-turn.
The one exception is an interactive login shell — `zsh`, `bash` or `fish`, and
only those three: nothing is running in the pane, so no tool call can be in
flight and the agent is gone. `sh` and `dash` are left out on purpose, since
they are routinely the foreground command *during* real work (a build script, a
`#!/bin/sh` git hook) and would flicker the icon out mid-turn.
That matters because an agent killed or crashed mid-turn never fires `clear`,
so its state flags — pane *and* session-level — stay set for the life of the
pane.

Switching into a session clears the "blocked" flag for the panes of that
session's **current window** only: attention is per-agent now, and an agent
blocked in a window you never looked at has not been seen.

The icons are **per agent**, not per session: one glyph per pane that hosts an
agent, each in its own state, so a worktree running a worker and a reviewer
shows two. Presence is what puts a glyph in the pill — an idle agent still
shows — and it is independent of the apex marker, so a manager session that
also runs an agent shows both. Beyond four agents the rest collapse into `+N`.

`scripts/agent-icons-refresh.sh` builds both strings into the per-session
`@agent_icons` / `@agent_icons_outline` options (tmux formats can iterate sessions but not the panes
inside one, so the walk has to happen in a script). It runs on every hook
event, on focus change, and on apex member registration.

Delivery into the *manager's own* pane is pull-based, not pushed: `set`/
`notify`/`clear` only ever write durable state (`~/.cache/tmux-delta/apex/`),
debounced through `APEX_QUIET_SECS` for `clear`. `scripts/apex-manager-notify.sh`,
wired to four of the manager's own hooks, is what actually surfaces pending
events — it prepends them to the manager's next turn, so nothing ever gets typed
into a live pane out from under you. It takes the delivery point as a required
argument, one per event, because each event needs a different output channel:

| Verb | Hook | Delivers |
|------|------|----------|
| `prompt` | `UserPromptSubmit` | before every human message |
| `session-start` | `SessionStart` | catch-up on startup/resume |
| `post-tools` | `PostToolBatch` | mid-turn, before the next model call |
| `stop` | `Stop` | at the end of an assistant turn |

The last two are what make an *unattended* manager work: `UserPromptSubmit` only
fires on a human message, so without them a manager spawning and polling on its
own goes many turns with no delivery point at all (see
[How reporting works](#how-reporting-works)).

That script also self-heals `@apex_role`/`@apex_session` after a session
restart (see `tmux-apex.sh relink`), so it needs to run for every session, not
just managers.

The same relink is what *retires* a manager role whose agent is gone. Apex mode
lives in one agent conversation, but `@apex_role` and the state dir are keyed on
a tmux session name and outlive it — so after `/clear` the session, the record
and the status-bar pill all survived an agent that had no apex context left.
Relink compares the agent session id the hook reports against the one `init`
recorded: `--continue`/`--resume` carries it forward and still re-links, a fresh
one expires the role exactly as `stop` would. A record written before this was
tracked adopts the agent it finds, so it starts telling the truth from the next
`/clear` onward.

The installer wires all of this. What follows is the manual/reference form, for
troubleshooting or hand-editing.

**Claude Code** — install `claude-plugin/` from this repo's own marketplace:

```zsh
claude plugin marketplace add ~/.tmux/plugins/tmux-delta/claude-plugin
claude plugin install tmux-delta-claude@tmux-delta
```

That's what the installer runs. All the hooks (`PreToolUse`,
`PermissionRequest`, `Notification`, `Stop`, `Interrupt`, `UserPromptSubmit`,
`SessionStart`, `PostToolBatch`) live in
[`claude-plugin/hooks/hooks.json`](claude-plugin/hooks/hooks.json), addressed
via `${CLAUDE_PLUGIN_ROOT}` rather than a path this installer has to keep
correct by hand — for a directory-sourced marketplace like this one,
`${CLAUDE_PLUGIN_ROOT}` resolves at hook-execution time to the live clone, not
a cached copy, so a moved or updated clone is picked up automatically. `Stop`
carries both scripts — `agent-tmux-status.sh clear` for this session's own
pill and idle record, `apex-manager-notify.sh stop` for pings from members it
manages. A session can be both a manager and somebody's worker. `SessionStart`,
`UserPromptSubmit` and `Stop` also start `apex-claude-wait.sh` in the background
(`asyncRewake`), which is what lets apex wake the session without typing into it
(see *In-process delivery* under apex mode). Claude Code reads its hooks at
startup, so restart a running session to pick up a change to them.

`apex-manager-notify.sh`'s argument is required and must match the event: it
picks the output channel, and the channels are not interchangeable (plain
stdout only reaches the agent on `UserPromptSubmit` and `SessionStart`). Wired
with the wrong argument, or none, the script delivers nothing — deliberately,
rather than writing to a channel nobody reads — and `tmux-apex.sh doctor`
reports that event as missing (checking the plugin's install state first,
then falling back to a manual `settings.json` wiring, so either form of
install reads as healthy).

If your Claude Code build predates `claude plugin` (`claude plugin --help`
fails), the installer skips this section entirely rather than falling back to
editing `settings.json` — upgrade to get the hooks. Uninstalling is the
reverse: `claude plugin uninstall tmux-delta-claude@tmux-delta`.

Every agent gets the same two things, through whatever mechanism it offers:
the activity pill (and, for an apex member, its status reports to the manager),
and — when it is the apex manager — relink on session start plus pending pings
delivered into its context. The installer wires all of it.

**pi** — `extensions/pi/tmux-status.ts`, symlinked to
`~/.pi/agent/extensions/tmux-status.ts`. Pill: `agent_start` → `set`,
`ui_prompt_start` → `notify` (it fires around every blocking
`ctx.ui.confirm`/`select`/`input`, such as a permissions extension's approval
prompt), `ui_prompt_end` → `set`, `agent_settled` → `clear`. Manager: relink
and pings on `session_start` and `before_agent_start`, pings after a turn that
ran tools (`turn_end`), and one more turn at `agent_before_settle` when a ping
landed as the run finished. A hand-copied tmux-delta extension already at that
path (any file that calls `agent-tmux-status.sh`) is moved aside to
`tmux-status.ts.bak` and replaced; any other file there is left alone and
reported in the log.

**opencode** — the folder `extensions/opencode`, symlinked to
`~/.config/opencode/plugins/tmux-delta` (or under `$XDG_CONFIG_HOME`).
**opencode 2.x is needed**; it was checked with 2.7.0. opencode 1.x has another plugin format
and is not supported: no pill, and no apex delivery. Pill: an open permission
request or question → `notify`, a running turn → `set`, else `clear`, subagents
included. Manager and member: relink when a conversation comes up and on every
message you send, and apex messages go in through opencode's API (see
*In-process delivery* under apex mode). A link does not mean that opencode loads
the plugin; `tmux-apex.sh doctor` names the panes in which it has, and those in
which it has not. opencode takes up a changed plugin while it runs, but one
that was open before the plugin was linked may have to be restarted.

All opencode panes share one background service, and any of them can show any
conversation. Each pane has one that is its own: the first it showed, or the last
you wrote to there. One that another pane has is not taken over by looking at it or
writing in it. A manager's or member's conversation stays with its pane as long as
that pane exists, also while opencode restarts there; to manage from another pane of
that tmux session, run `tmux-apex.sh init` there. A pane without a conversation of
its own leaves its messages unread until you start or open one there; `send` and
`doctor` say so.

**codex** — tmux-delta's entries are merged into `~/.codex/hooks.json` (entries
running tmux-delta's scripts are replaced, anyone else's are kept). Pill:
`PreToolUse` → `set`, `PermissionRequest` → `notify`, `Stop` → `clear`.
Manager: relink and pings on `SessionStart` and `UserPromptSubmit`, returned as
`hookSpecificOutput.additionalContext`. Between its turns a manager is woken with
`codex queue` (see *In-process delivery* under apex mode). codex asks you to trust
new or changed hooks before it runs them. The older `notify` line in `~/.codex/config.toml`
(turn completion → `clear`) is still added when there is none. *(`SessionStart`,
`UserPromptSubmit` and `Stop` were seen firing in codex 0.180.0; the other two are
wired from its hook schema.)*

When two or more codex sessions run without `--no-daemon`, they get no pill. codex 0.180
runs their hooks in one shared server and does not say which pane a hook is for, so
tmux-delta leaves the pills alone instead of changing the wrong one. Codex sessions
outside tmux count too. Start them with `codex --no-daemon` to get pills for each; a
single codex works either way.

### 4. Apex mode skills

Installed by the same installer, for every agent: it links each skill under
`skills/` into `~/.claude/skills` (Claude Code) and `~/.agents/skills` (pi, codex
and opencode), with the same only-touch-our-own-links rules as the extensions.
`tmux-apex.sh doctor` reports either one missing.

- `delta-apex` — the manager. Start apex mode with `/delta-apex` in Claude Code,
  `/skill:delta-apex` in pi, or by asking any of them to "turn on apex mode".
- `delta-review` — the reviewer. It does a multi-pass review of a PR
  (correctness, security, tests, scope), posts the findings as PR comments and
  records the pair verdict, unattended. A review you open yourself from the
  picker (or its Ready tab's "review all") gets the same skill, but with no
  apex system prompt it treats you as present: it shows the findings and asks
  which to post, and records no verdict. A `spawn --review-pr N` reviewer, and every
  re-review relay, invoke it in the agent's own syntax: `/delta-review N`
  (claude), `/skill:delta-review N` (pi), `$delta-review N` (codex's skill
  mention), and for opencode, which loads skills only through its `skill` tool,
  the plain instruction `Use the delta-review skill to review PR #N.` (see
  `delta_review_prompt` in `scripts/lib/agent-prompts.sh`). A managed claude
  pane is launched with `--allowedTools 'Bash(tmux-apex.sh verdict:*)'`, so a
  reviewer records its verdict without a permission prompt and without any edit
  to your `settings.json`.

### 5. Check your setup

```sh
tmux-delta-doctor.sh
```

Reports, one line per check (`ok`, `warn`, `MISSING`, `note`), the required
tools (tmux ≥ 3.6, zsh, fzf, git, jq), `gh`, whether it is logged in and 2.46 or newer, the
optional ones (kubectl, direnv, your editor), which of claude / pi / codex /
opencode are installed and whether the one the dev layout will launch is
(pi also needs Node ≥ 22, and opencode has to be 2.x), and the tmux settings tmux-delta relies on:
`detach-on-destroy off`, true colour, `extended-keys`, `mouse` and
`status-interval` ≤ 5. Each warning says what breaks and how to fix it. Inside
tmux it reads the effective values from the running server and client; outside
it skips them. It exits 1 only when a required tool is missing or too old, and
it never installs anything or changes your config or tmux options. The apex
hook wiring has its own report: `tmux-apex.sh doctor`.

## Configuration

Set these in `tmux.conf` before loading TPM:

```tmux
# Keybind for the picker popup (default: C-g)
set -g @tmux_delta_picker_key 'C-g'

# Right-side status modules (default: catppuccin date+host if loaded, else #H)
set -g @tmux_delta_modules_right '#{?#{@catppuccin_flavor},#{E:@catppuccin_status_date_time} #{E:@catppuccin_status_host},#[fg=default]#{d:} #H}'

# Color palette (only used when catppuccin/tmux is not loaded)
set -g @tmux_delta_color_green     '#a6e3a1'
set -g @tmux_delta_color_crust     '#11111b'
set -g @tmux_delta_color_fg        '#cdd6f4'
set -g @tmux_delta_color_surface_0 '#313244'
set -g @tmux_delta_color_mauve     '#cba6f7'
set -g @tmux_delta_color_peach     '#fab387'
set -g @tmux_delta_color_pink      '#f5c2e7'
set -g @tmux_delta_color_pr_green  '#a6e3a1'
set -g @tmux_delta_color_pr_red    '#f38ba8'
set -g @tmux_delta_color_pr_peach  '#fab387'
set -g @tmux_delta_color_pr_muted  '#6c7086'
set -g @tmux_delta_color_pr_sky    '#89dceb'
set -g @tmux_delta_color_agent_idle     '#cdd6f4'  # matches @tmux_delta_color_fg
set -g @tmux_delta_color_agent_active   '#cba6f7'
set -g @tmux_delta_color_agent_selected '#11111b'  # matches @tmux_delta_color_crust

# Most agent icons drawn in one pill before the rest collapse into "+N"
set -g @tmux_delta_agent_icons_max 4

# Segment separators (only used when catppuccin/tmux is not loaded)
set -g @tmux_delta_separator_left  ''
set -g @tmux_delta_separator_right ''
```

`status-interval` matters too: the status bar's polling (the only thing that
notices a `git switch` or a kube context change inside the same pane) runs once
per interval, and tmux's default is 15 s. tmux-delta sets it to 5 when it is
still that default, and never touches any other value. A deliberate 15 cannot
be told apart from the default, so pick another value if you want it slower.

### Search directories

The picker's Directories tab uses these environment variables (set in your shell):

```zsh
export TMUX_SESSIONIZER_SEARCH_DIRS="$HOME/work"          # find -maxdepth 2
export TMUX_SESSIONIZER_EXTRA_DIRS="$HOME/.config/tmux/plugins/tmux-delta"  # added verbatim
```

### Coding agent

The dev layout (`tmux-dev-layout.sh`) opens a coding agent on the right pane.
It is `pi` unless you say otherwise; pick any supported agent via `.envrc` in
your project (or your shell environment):

```sh
export CODING_AGENT=claude   # or pi, codex, opencode
```

The default lives in one place, `scripts/lib/agent-default.sh`. An apex spawn
with no `--agent` or profile uses the same resolution, `CODING_AGENT` first.

Agents spell the same concepts differently, so the dev layout emits no flags of
its own. It exports neutral inputs and calls an **adapter** —
`scripts/lib/agents/<command>.sh` — chosen by the agent command's basename.
Adapters ship for `claude`, `pi`, `codex`, and `opencode`; anything else falls
back to the claude adapter. Adding one is a single file defining
`delta_agent_argv()`.

| Neutral input | claude | pi | codex | opencode |
|---|---|---|---|---|
| model | `--model` | `--model` (accepts `provider/id`, `:thinking`) | `--model` | set on a new conversation (wants `provider/model` or `provider/model#variant`) |
| prompt | positional | positional | positional | `--prompt` |
| system prompt | `--append-system-prompt` | `--append-system-prompt` | *none* — prepended to the prompt | *none* — set as instructions of a new conversation |
| agent flags | `--permission-mode <token>`, or verbatim if it starts with `-` | verbatim (`--approve`, `--tools …`) | verbatim (`--sandbox …`, `--ask-for-approval …`) | verbatim (`--auto`) |
| resume | `--continue` | `--continue` | `resume --last` | `--continue` |
| resume one conversation (`recover`) | `--resume <id>` | `--session <id>` | `resume <id>` | `--session <id>` |

Resume is attempted first and falls back to a fresh session when there is
nothing to resume.

A codex member also gets `--no-daemon` when its codex has that option, unless the agent
flags contain it or `--remote` (see *Several codex sessions at once* under apex mode).

Neither codex nor opencode has an `--append-system-prompt`, so the
managed-worker instructions apex mode adds need a workaround. For opencode, which
has no `--model` either, the adapter first makes the conversation with `opencode
api`, with the model and with the instructions as real ones, and then opens it with
`--session`. If that fails, or opencode does not have the model, the pane says so and
is flagged instead of starting a worker without them. When opencode is resumed
without a task, the model is not applied. codex has no
equivalent and falls back to prepending the instructions to the prompt, which is
weaker — the model can be talked out of a user message. They are kept
out of the worktree deliberately: an `AGENTS.md` written there would land in the
diff the worker commits.

### Apex mode options

```tmux
# Glyph marking the manager session in its pill. Separate from the per-agent
# icons, which are drawn next to it.
set -g @tmux_delta_apex_icon '󱇖'

# Variant used on the selected pill. Material Design ships no outline form of
# md-strategy, so it defaults to the same glyph.
set -g @tmux_delta_apex_icon_outline '󱇖'

# Pane commands tmux-apex.sh is allowed to send-keys into. Allowlist, not
# denylist — a shell pane must never receive a message, it would execute it.
# Both Claude Code and pi present as `node`.
set -g @tmux_delta_apex_agent_cmds 'node bun claude codex gemini pi opencode'
```

`APEX_QUIET_SECS` (env, default `30`) is how long a worker must be idle before
its "turn finished" ping reaches the manager.

`APEX_PAIR_MAX_ROUNDS` (env, default `5`) is the default `--max-rounds` cap for
a linked pair's fix/re-review loop.

### Editor

The dev layout opens `nvim` on the left pane by default. Override the command via `.envrc` in your project:

```sh
export DEV_EDITOR="hunk diff --watch"
```

## Key bindings

### Picker

| Key | Action |
|-----|--------|
| `C-g` | Open picker |
| `ctrl-h` / `ctrl-l` | Previous / next tab |
| `ctrl-s` | Sessions tab |
| `ctrl-f` | Directories tab |
| `ctrl-w` | Worktrees tab |
| `ctrl-i` | Issues tab |
| `ctrl-p` | PRs tab |
| `ctrl-r` | Ready-for-review PRs tab |
| `ctrl-a` | Autonomous agent (Issues tab) / review all (Ready tab) |
| `ctrl-o` | Open in browser (on a headless/SSH host: shows a clickable link and copies it via OSC 52) |
| `ctrl-x` | Delete session / worktree / root repo (see `session_delete` below for the rules) |

### Pull requests from another repository

This is about each PR whose branch is not in the repository that your `origin` is. In
most cases that is a PR from a fork. If your `origin` is your own fork and `gh` lists
the PRs of its `upstream`, a PR from a branch of `upstream` is one too.

The picker opens such a PR at its head commit, in a branch `fork-pr-<number>` and a
folder `<repo>-fork-pr-<number>`, whether it is from a fork or not. If it can't, it
says why and opens nothing. `git pull` there gets the PR's new commits. A plain `git push`
fails, so it can't put the branch into your repo by accident. Opening the PR again
finds the same worktree. If the PR has moved on since, the picker says so and changes
nothing.

Somebody else wrote what is in that folder, so nothing of it runs because you open it:

- **Git hooks, `core.fsmonitor` and filters are off in that worktree**, yours too.
  With a relative `core.hooksPath`, as husky sets it, or a relative filter command,
  git would run the fork's files, even on `git status`. Git LFS stays on, but its
  files are pointers until you run `git lfs pull`.
- **direnv doesn't load its `.envrc` and `.env` files**, in subfolders too, also where
  your `direnv.toml` whitelists the folder. Each of them is blocked with `direnv deny`,
  and `direnv allow` turns one on, until you open the PR again. tmux-delta itself
  never runs direnv there. Your main worktree's `.envrc` is not copied. The PR is not
  opened if it has more than 100 such files, or if your direnv is older than 2.33 and
  the folder is whitelisted, as such a direnv can't block them.
- **The editor and the agent start only after you say yes** in the new session. With a
  main repository that you trust, Claude Code runs hooks and codex starts MCP servers
  from the fork without asking, and opencode loads its plugins and MCP servers in any
  folder.
- **apex starts no agent there**, as nobody is asked: `tmux-apex.sh spawn` and
  `recover` refuse such a PR and such a worktree, whatever branch is checked out in it.

The last two, and that tmux-delta doesn't run direnv, also count in a repository inside
the worktree, such as a submodule that you fetch. They count as well where tmux-delta
can't find out whose folder it is, for example in the worktrees of a repository that
you have moved. `git worktree repair` in the repository puts that right.

Look at the changes before you say yes, on the PR's page or with
`git diff --no-ext-diff --no-textconv <base branch>...`.

What is not covered:

- **Commands for diffs in your git config are not off**: `diff.external`, and
  `diff.<name>.command` and `textconv`. With a relative path, a plain `git diff` or
  `git log -p` can run the fork's file. The two options above prevent that.
- **Files for direnv that come later.** In a whitelisted folder, an `.envrc` that `git
  pull` brings loads until you open the PR again. After `git worktree move`, all of them
  do, as `direnv deny` goes by the path.
- **A repository inside the worktree.** Its hooks are its own, and your shell can load an
  `.envrc` from it in a whitelisted folder.
- **What you run there yourself**, and all that happens after your yes: an agent reads
  the fork's `AGENTS.md` or `CLAUDE.md` and can run its code.
- **Other programs that your shell starts for a folder**, such as mise.

A PR from a branch of your `origin` opens in that branch, as a branch of yours, with
none of the above. If you don't have the branch yet, it is fetched and made at the PR's
head commit, and if that fails, nothing is opened. A branch or a worktree that you have
already is left as it is. If it doesn't have the PR's head commit, the picker says so.

### Preset (opt-in)

tmux-delta is built for many sessions, one per worktree or agent, and that is
only comfortable with session and pane keys on hand. The preset binds them, but
it takes `C-h`, `C-k` and `C-l` away from shell line editing, so it is off until
you ask for it. Set this before loading TPM:

```tmux
set -g @tmux_delta_keys 'on'
```

Each binding is `bind -n`, and while the active pane runs `ssh` it sends its key
to the remote instead (the same test the picker key uses), so a remote tmux can
use the same keys. Reloading never stacks bindings, and setting the option back
to anything but `on` and reloading removes what the preset bound (only keys that
are still its own: a binding of yours on the same key is left in place). Where
the preset binds a key you already bound, the preset wins.

| Option (`@tmux_delta_key_…`) | Default | Action |
|-----|-----|-----|
| `session_prev` / `session_next` | `M-y` / `M-o` | Previous / next session |
| `session_home` | `M-g` | Create or attach a `home` session in `~` |
| `session_kill` | `M-d` | Kill the session (asks first, unless the pane's folder is a clean worktree or no repository; says when it could not check) |
| `session_delete` | `M-x` | Delete the session you are in, exactly as `ctrl-x` does in the picker. A linked worktree is removed with its branch and session; a root repo is deleted with its folder; any other session is killed. Each shows uncommitted changes (and, for a root repo, commits that are on no remote) and asks `y/N` first. When the changes could not be checked (a broken index, a `.git` that cannot be read, no git), it says so and why (also for a root repo's commits that are on no remote), and `reap` does not remove such a worktree, `--force` or not. A root repo that still has linked worktrees is refused, since their git data lives in its `.git`. Deleting a root repo never runs unattended (no tty or `TMUX_DELTA_ASSUME_YES`). |
| `window_new` | `C-y` | New window in the pane's directory |
| `window_prev` / `window_next` | `M-u` / `M-i` | Previous / next window, no wrap |
| `split_left` / `split_down` / `split_up` / `split_right` | `C-h` / `C-j` / `C-k` / `C-l` | Split in that direction, in the pane's directory |
| `pane_left` / `pane_down` / `pane_up` / `pane_right` | `M-h M-Left` / `M-j M-Down` / `M-k M-Up` / `M-l M-Right` | Select pane; left and right do not wrap |
| `swap_left` / `swap_down` / `swap_up` / `swap_right` | `M-H` / `M-J` / `M-K` / `M-L` | Swap with the neighbour pane |
| `move_left` / `move_down` / `move_up` / `move_right` | `M-C-h` / `M-C-j` / `M-C-k` / `M-C-l` | Move the neighbour pane here and flip the split |
| `even_width` | `M-m` | Even out pane widths |
| `help` | `M-/` | Open the help popup: what tmux-delta is, every key (as currently bound) and how to run apex mode. Also `tmux-help.sh` from a shell (`--plain` for no pager) |

Override a key with its option, give it several keys separated by spaces, or
skip it with an empty value:

```tmux
set -g @tmux_delta_keys 'on'
set -g @tmux_delta_key_split_right 'C-r'       # instead of C-l
set -g @tmux_delta_key_split_left  ''          # leave C-h to the shell
set -g @tmux_delta_key_pane_left   'M-h M-b'   # several keys
```

### PageUp

**Changed default.** Unless you turn it off, tmux-delta binds `PageUp` (independent
of the preset). Before, `PageUp` went to whatever ran in the pane. Now, in a pane
sitting at a prompt (the main screen) it enters copy mode (`copy-mode -u`).
Anything else still receives the key: full-screen apps (less, man, top, k9s, a
remote tmux over `ssh` — any pane on the alternate screen), vim/nvim, and the
commands in `@tmux_delta_apex_agent_cmds`, which covers agents like Claude Code
that draw inline. The list is read when the key is pressed, so editing it needs
no reload. (tmux itself only binds copy mode to `prefix PageUp`.)

A `bind -n PageUp` of your own in `tmux.conf` is left alone; the plugin binds
`PageUp` only when nothing else has. To send `PageUp` to the pane again, as before:

```tmux
set -g @tmux_delta_pageup 'off'
```

## Apex mode

Normally each picker-spawned session is independent, so supervising several
parallel agents means cycling through pills by hand. Apex mode designates one
session as the **manager**: it plans work into GitHub issues, spawns worker
sessions through the same picker machinery, tracks their state, and gets pinged
when one finishes a turn or gets blocked.

There is no MCP server and no daemon. tmux is the registry (per-session
`@apex_*` options), and a small JSON tree under
`${XDG_CACHE_HOME:-~/.cache}/tmux-delta/apex/<manager-session>/` is the durable
state that survives the manager's context being compacted.

Ask your agent to "turn on apex mode" (it loads the `delta-apex` skill), or
drive it yourself:

```zsh
tmux-apex.sh init                    # this session is now the manager
tmux-apex.sh authority               # what may apex do unasked here? (until answered: nothing)
tmux-apex.sh authority --self-review yes  # ...on its own review too (needs --grant)
tmux-apex.sh profiles                # list available {agent,model,agent-flags} presets
tmux-apex.sh spawn --issue 42 --profile standard
tmux-apex.sh spawn --issue 43 --profile hard
tmux-apex.sh spawn --issue 44 --agent opencode --model anthropic/claude-sonnet-5-6 --agent-flags '--auto'
tmux-apex.sh spawn --review-pr 17 --profile hard --role monitor
tmux-apex.sh send <session> "rebase on main, CI is red"
tmux-apex.sh link --worker wt:%3 --reviewer wt:%7   # automatic fix/re-review loop
tmux-apex.sh status                  # or --json
tmux-apex.sh reap --yes              # remove finished/dead members
tmux-apex.sh reap --yes --force      # ...including ones with unpushed work
tmux-apex.sh recover                 # dry run: what a tmux crash took out
tmux-apex.sh recover --yes           # recreate those panes, resuming their conversations
tmux-apex.sh stop
```

A team can be mixed: `--agent` picks the coding agent per spawn, so a cheap
`pi` worker and an `opus` reviewer can run side by side. `--agent-flags` is
passed to that agent's adapter verbatim (`--permission-mode` is accepted as an
alias, since only claude calls it that). A bare claude token like
`bypassPermissions` combined with a non-claude `--agent` is refused rather than
being handed over as a stray positional.

`spawn` delegates to the picker's existing issue/PR handlers, so worktree
naming, the already-has-an-open-PR check, session labelling and the dev layout
are exactly the same as a manual `C-g` spawn. It defaults to not switching
clients, so the manager keeps focus; pass `--switch` to jump to the new session.

**The manager may not merge unless you have said it may — per repo.** It spawns,
instructs and kills; without your answer it reports "ready to merge" and stops.
That boundary lives in the skill.

#### The repo's settings

The first time apex mode is turned on in a repo, you are shown what applies there
and asked whether that is right:

| Setting | Preselected |
|---|---|
| Auto-merge PRs an independent reviewer signed off on | on |
| Merge on apex's own review, with no second agent | off |
| Auto-reap finished work after a merge | on |

The overview also says which agent workers get and what it does without asking;
those come from `CODING_AGENT`, [spawn profiles](#spawn-profiles) and spawn
flags, and are not stored. Change the defaults if, for example, **the repo is in
production**.

Type `1`, `2` or `3` to change a setting and `accept` to accept what is shown
(each followed by Enter), in the popup or in a shell. Preselected is not granted:
until you type `accept`, nothing is
merged and apex asks before reaping. `q`, closing the popup or detaching saves
nothing, and you are asked again the next time apex mode is turned on.

- From an agent (`/delta-apex`), the overview opens in a tmux popup on your
  client. `init` does not wait for it. With no client attached, nothing is asked.
  As you may be typing, keys are dropped until they pause for a second, and a
  paste of several lines is ignored. The gap that is left: once the popup takes
  your keys, `accept` alone on a line accepts, even if you meant it for your
  agent. That includes the end of a message you paused in for over a second.
- Below 60x18 nothing is asked; answer in a shell.
- From a shell, `init` asks right there.
- `tmux-apex.sh authority --ask`, in a shell, asks again about an answered repo.

An answer stored before auto-reap was a setting is kept and not asked again.
Auto-reap counts as on there and shows as not confirmed. An answer given since
with `--grant`, `--revoke` or `init --merge` says nothing about auto-reap, so
apex asks before reaping until you set it.

`confirmed` means that you accepted in the question, or used `authority` at a
terminal. A change made without a terminal,
such as an agent turning a setting off or `init --merge`, is not confirmed, and
you are asked the next time apex mode is turned on. An older record shows as not
confirmed and is not asked about.

Merging is deliberately fail-closed, because it is
the one decision no mechanical check can stand in for: the criteria in the skill
can tell you CI is green and the diff is in scope, but not that a teammate
expected to review it first. So it is **not granted** in any repo until you say
otherwise:

```zsh
tmux-apex.sh authority                 # what is in force here, and how it was decided
tmux-apex.sh authority --grant         # yes, apex may merge reviewer-approved PRs here
tmux-apex.sh authority --revoke        # no (also the default, and what silence means)
tmux-apex.sh authority --self-review yes   # ...and on its own review, with no second agent
tmux-apex.sh authority --auto-reap no      # reap only when you ask
tmux-apex.sh init --merge yes|no [--self-review yes|no]   # answer it at init time
```

There are two axes, because they are two questions. `--grant` says merging here
is apex's to do. `--self-review` says it is apex's to do *without a second agent
having looked* — apex can review a PR either by spawning an independent reviewer
or by reading it itself, and its own reading is the weakest leg in the criteria
list. Many repos will want the first and not the second, which is the default
pairing: granted, apex merges what a reviewer signed off on and reports anything
it only reviewed itself as ready-and-ineligible. Self-review authorises nothing
on its own and is refused unless merging is granted; revoking merge clears it,
so a stale yes cannot come back to life the next time someone re-grants merging.

An unasked repo simply has no authority. `status` and `doctor` show what is in
force and whether you confirmed it, so an agent cannot quietly forget it lacks
the grant.

Granting requires a terminal at both ends; revoking works from anywhere. The
asymmetry is the point: the grant is yours to give, and an agent invoking the
script from a tool call is not you, while nothing should make taking authority
away harder than giving it. Set `APEX_AUTHORITY_UNATTENDED_GRANT=1` when a
provisioning script is carrying your decision. It is a speed bump against an
agent granting itself authority in passing, not a security boundary — an agent
that sets that variable, or sends keys to the popup with `tmux send-keys`, has
bypassed it, and claiming otherwise would be the more dangerous claim.

The answer is stored once per repo in
`${XDG_CACHE_HOME:-~/.cache}/tmux-delta/apex/authority.json`, keyed on the
normalised origin URL rather than the directory name so that a fork and its
upstream are different trust contexts, and so that every worker worktree
resolves to the same answer as the main tree. Anything unreadable, missing or
unrecognised there reads as *not granted*. If that file is ever found corrupt it
is moved aside to `authority.json.corrupt-<epoch>` and named on stderr rather
than silently rewritten, so answers you gave are recoverable — every repo falls
back to *not granted* in the meantime.

### Linked pairs: automatic fix/re-review loop

A worker and a reviewer on the same PR are, by default, two unrelated member
records. Driving them means the manager reads the reviewer's comments, decides
what to relay, tells the worker, waits, re-invokes the reviewer, and repeats —
shuttling messages between two agents that could resolve it themselves.

`link` records the relationship on both sides and hands the round-trip to the
agents:

```zsh
tmux-apex.sh status                                  # get the two member keys
tmux-apex.sh link --worker wt:%3 --reviewer wt:%7    # --pr N is inferred
tmux-apex.sh link --worker wt:%3 --reviewer wt:%7 --max-rounds 3
tmux-apex.sh unlink wt:%3
tmux-apex.sh pair-resume wt:%3                       # restart a stuck loop
tmux-apex.sh pair-resume wt:%3 --max-rounds 8        # ...one stuck at the cap
```

From then on each idle transition is relayed instead of surfacing:

| Idle member | Verdict | What happens |
|-------------|---------|--------------|
| reviewer | `N > 0` findings | worker is told to read and fix them; round `++` |
| worker | — | reviewer is re-invoked on the updated PR |
| reviewer | `0` findings | `gh pr ready`, then the manager is pinged **once** |

The termination signal is a structured record, not a text-scrape of the review
prose. The reviewer is required to run, before it stops:

```zsh
tmux-apex.sh verdict --findings 2 --note 'unquoted vars in the new helper'
tmux-apex.sh verdict --none          # nothing left worth fixing
```

`link` briefs the reviewer on that protocol, since it is already running its own
review prompt by then. A reviewer that goes idle *without* recording a verdict
halts the loop and escalates: "no verdict" and "no findings" are different
states, and guessing between them silently flips a PR to ready-for-review.

The loop escalates rather than spinning whenever it cannot make progress on its
own — the round cap is hit (worker and reviewer are not converging), no verdict
was recorded, the partner's pane is gone, or the relay could not be delivered.
Only then does the manager get a ping, and the message says which of those it
is.

"Could not be delivered" is narrower than it sounds, and deliberately so. A
relay is typed into the partner's input box and confirmed by watching the box
drain, and a busy pane can hold the text on screen long after the Enter landed
— so "our text is still in the box" is only half an answer:

| Box holds our relay | Pane | Reading |
|---------------------|------|---------|
| yes | gone quiet | nobody took it → escalate, and roll the round back |
| yes | still repainting | probably working on it → **defer** and look again |
| no  | — | delivered |

Deferring costs nothing: no round is spent, no escalation is written, and the
loop stays armed. The deferral is recorded on both halves, so either member's
next idle transition adjudicates it, and a timer covers the case that produces
no transitions at all (a relay that really was never submitted never wakes
anyone). It is still bounded — a deferral that never resolves escalates in the
end, because nothing else in the system watches for a partner that was never
woken. `APEX_PAIR_DEFER_SECS` (30) sets the re-check interval and
`APEX_PAIR_DEFER_MAX_CHECKS` (20) the ceiling, and
`APEX_PAIR_DEFER_IDLE_TICKS` (10) how many 0.2s frames of stillness count as
quiet. All three are clamped to a positive integer with a warning, since a zero
or non-numeric value would switch off the very bound it was set to tune. The
whole adjudication runs under one lock, keyed on the deferral's sender so it
excludes that pair's two triggers and no others. A deferral is therefore decided
once even when the timer and an idle transition arrive together: the trigger
that loses hands its transition back — re-armed, not spent — rather than
relaying underneath the one that is deciding, and the record stays in state
until a terminal decision is written, so a hook process killed mid-decision
leaves the deferral for the next trigger. The sample is also clamped to stay
inside `APEX_LOCK_WAIT`, since a sample longer than the wait would make that
contention the rule rather than the exception. Hand-backs are bounded too
(`APEX_SETTLE_LOCK_RETRIES`, 5, clamped like the rest): past that the transition
is spent, a `pair-defer-lock-wedged` event names the fault, and the loop is
escalated as stuck — worded around the lock rather than the pane, since nothing
ever got to read the target, so the round is left as it stands. A lock nobody
releases is not a busy pair and must not read as a loop that quietly went
away. `pair-resume` on a loop that stuck *at the cap* requires a higher
`--max-rounds`: resuming at `round == max` would burn a full review turn and
re-escalate on the reviewer's first finding. Resuming also clears the reviewer's
last verdict, so a stale one cannot pass for the resumed round's. The terminal
ping is framed around what is left to decide rather than as a generic "a member
went idle" — which, on a repo where merge authority is granted (the
fail-closed `authority` switch above), means telling the manager the merge is
its own to finish against the stated criteria, and on any other repo means
report-and-stop with the merge call left to the human.

### How reporting works

Reporting has two halves, and both need hooks installed: the **worker** records
its transitions, and the **manager** pulls them into its own context.

Worker side — the worker's Claude Code hooks call `agent-tmux-status.sh`, which
updates the pill *and*, for apex-mode members, records the transition to disk:

| Hook | State | Recorded |
|------|-------|----------|
| `PreToolUse` → `set` | `working` | nothing to report yet |
| `PermissionRequest` → `permission` | unchanged | what is being asked, for the report |
| `Notification` → `notify` | `attention` | immediate — the worker wants input |
| `PostToolBatch` → `batch` | `working`, if a prompt was open | the prompt is settled |
| `Interrupt` → `interrupt` | `idle`, if a prompt was open | declining a prompt ends the turn |
| `Stop` → `clear` | `idle` | after `APEX_QUIET_SECS` of quiet |

`Stop` fires at the end of every assistant turn, so the idle record is debounced
via a sequence counter and `tmux run-shell -d`: several quick turns produce one
event, not one per turn.

`attention` is a boolean on the worker side, and three situations set it: a
worker stopped at a permission/safety dialog it cannot dismiss, a worker whose
turn was killed mid-response by an API error, and a worker that simply ended a
turn. Only the first two need a decision, and from outside the pane all three
look identical — which is how one worker sat blocked for seven hours while
`status` reported it correctly the whole time (issue #63). So `status`,
`status --json` and the ping line all classify the pane and report a reason
alongside the state: `attention(permission-prompt)`, `attention(interrupted)`,
`attention(idle)`, or `attention(unknown)`. For a permission prompt the dialog's
own text is reported too, since deciding needs the command, not just the fact
that something is being asked. `unknown` is a real answer and never collapses
into `idle`.

A Claude Code worker's prompts and idling come from its hooks, not its pane
(issue #111), so they do not depend on how a release draws its dialogs. Questions
and plan approval count as prompts. The pane is still read for what no hook
reports: a turn that died, other notifications, and Claude Code before 2.0.36.
Nothing reports that a prompt was *answered*, only what follows:

- Approved, and the tool still running: the worker's transcript shows it (seen
  from Claude Code 2.1.352, and not documented). In a subagent, or without that
  entry, the prompt is reported until the tool finishes.
- Declined or dismissed: `Interrupt`, from 2.1.335. Before that, the transcript.
- The prompt of a subagent or workflow stays reported while the main conversation
  works or stops.
- A notification without a request (a sandboxed command's network request, or a
  session still running the hooks from before an update) counts only until the
  input box is back on screen.
- A prompt does not outlive the agent that raised it: not its exit, and not the
  member being recovered or continued in another pane.

A blocked worker also has no transitions left to make, so it generates no
further pings — the state most in need of reporting is the one that stops
reporting itself. `pending` therefore raises an `attention` member a second time,
unasked, once it has sat there for `APEX_ATTENTION_STALE` seconds (default 900)
without moving; once per episode, like the stalled-`starting` nudge.

Manager side — nothing is ever typed into the manager's pane (it used to be, via
`send-keys`, which could splice into whatever the human was typing; see issue
#5). Delivery is pull-based instead: `apex-manager-notify.sh` runs from the
manager's *own* hooks, calls `tmux-apex.sh pending --mark-delivered`, and hands
the result to the agent as context. Each event is delivered exactly once,
because `--mark-delivered` advances the member's `pinged_seq`.

| Hook | Argument | Closes this gap |
|------|----------|-----------------|
| `UserPromptSubmit` | `prompt` | before every human message |
| `SessionStart` | `session-start` | catch-up after a restart or `--continue` |
| `PostToolBatch` | `post-tools` | mid-turn, before the next model call |
| `Stop` | `stop` | a ping landing as the manager wraps up its turn |

The last two matter more than they look. `UserPromptSubmit` only fires on a
*human* message, so a manager working autonomously — spawn, poll, report — takes
many model turns without one, and a worker that finished during that stretch
stayed invisible until the human typed again (issue #7). `PostToolBatch` and
`Stop` return their text as `hookSpecificOutput.additionalContext`, since plain
stdout only reaches the model on `UserPromptSubmit` and `SessionStart`.

The script exits immediately in any session that isn't an apex manager, so it is
safe to install globally — which it must be, since the manager can be any
session.

All four hooks are still *manager-driven*: they fire on the manager's own turns,
never on a worker's transition. So between two manager turns the manager is
blind — a worker can go `attention` and sit there indefinitely while `pending`
would have reported it correctly the whole time (issue #14). `tmux-apex.sh
watch` closes that gap. It is a plain background process, not an agent turn:
one tick reads the member state files and lists the tmux panes (no `git`, no
`gh`; a pane found dead or at a shell is looked at further), so it runs at ~1s,
and it costs the manager nothing until there is something to deliver. When there is, a Claude
Code or pi manager collects it by itself, and a codex manager is sent it with
`codex queue` (both below). For any other it types one short nudge into the
manager's pane, which fires `UserPromptSubmit`, which attaches the real `pending`
output as context.

The tick's one job is to answer the same question `pending` answers, cheaply.
That predicate is not just "went idle": a pair escalation is reported on its own
merit regardless of the `status` it forces (see the pairing section), so a
terminal `READY FOR HUMAN REVIEW` can land while the member still reads as
`working`. The gate mirrors that — including the one-shot `seq`/`pinged_seq`
ledger — from a single `jq` definition spliced into both its slurped path and
its per-file fallback, so the two cannot drift apart and quietly disagree with
`pending` about the handoff that most wants a human.

`init` starts it, `stop` retires it, and `relink` restarts it — on *every*
manager hook, not just after a session restart, so a watcher that died for any
other reason (a crash, an OOM kill, a stray `kill`) comes back on the manager's
next turn. `watch --status` / `--stop` drive it by hand, and `watch --once` runs
a single tick and says what it decided.

What the poller prints goes to `watch.log` beside the manager's apex state, and
`watch --status` and `doctor` quote its end when none is running. Nothing may
print into a pane: `tmux run-shell` shows a command's output, and its failure, by
opening view mode over one, where it takes the keys meant for the agent. So every
`run-shell` call goes through `scripts/lib/run-shell.sh`, which sends both to a
log. The status-bar refreshers' is `~/.cache/tmux-delta/run-shell.log`. Each
manager has its own `run-shell.log` beside `watch.log`, for apex's timers: look
there when a finished turn or a paired review's relay seems to be missing.
A log over 1 MB is moved to `<name>.old` at the next write to it, replacing the
one before.

`watch` returns as soon as the poller is up; the blocking loop is `watch
--daemon`, which is what `run-shell` invokes. That split matters because `watch`
is something the manager agent runs in a tool call, and a blocking loop there
hangs the manager's own turn until the harness times out.

Writing into the manager's pane is exactly what the pull design refuses to do,
so the watcher is guarded rather than trusted:

| Guard | Why |
|-------|-----|
| pane must be running an agent | typing into a shell would *execute* the nudge |
| unsent input defers the nudge | never clobber a human mid-draft (issue #5) |
| a box quiet for `APEX_WATCH_BOX_GRACE` is cleared anyway | Claude Code's ghost autosuggestion (issue #10) never moves, and deferring to it forever would restore the very blindness this fixes |
| one nudge per distinct pending set, re-sent at most every `APEX_WATCH_RENUDGE` | a nudge queued behind a long manager turn must not turn into one duplicate per second |
| an unparseable state file is reset and the tick skipped | every key then reads `""`, and `""` is not a safe default anywhere: it makes the debounce stop debouncing and the grace window expire instantly, i.e. a nudge per second that clears the box each time |
| one unparseable *member* file only loses its own member | the cheap gate slurps every member file in one `jq`, and a slurp aborts on the first bad document — returning "nothing pending" for the whole set, from a poller that keeps reporting itself healthy |

"Quiet" is not only a timer. `client_activity` is a per-client attribute — the
last time that client sent input — and it stays frozen while a pane emits output
with nobody typing, so recent input from a client *looking at the manager's
pane* pushes the clock forward and a human pausing mid-draft keeps their draft.
Scoped to that pane on purpose: read across the whole session it would count
typing in a sibling shell, a window switch or a scroll as evidence of a draft,
and defer for as long as anyone worked next door. It is also capped at twice the
grace window measured from when the box was first seen, so the window closes on
schedule whatever the signal says — ghost text delays delivery, it never blocks
it, unconditionally rather than only once the human stops. The signal is treated
as a reason to defer and never as permission to clear; the timer is what
guarantees delivery.

Tunable with `APEX_WATCH_INTERVAL` (1s), `APEX_WATCH_BOX_GRACE` (60s) and
`APEX_WATCH_RENUDGE` (60s); all three are validated as numbers before the loop
starts, because a non-numeric interval makes `sleep` fail instantly and the loop
cannot tell that from a slept second. They travel on the `run-shell` command
line, since it executes in the *tmux server's* environment rather than the
caller's, and the daemon records the values it actually started with so
`watch --status` and `doctor` report those rather than the reader's own defaults.

#### In-process delivery

All of that guarding is for a pane that has to be typed into. codex does not (see
below), nor do Claude Code, pi and opencode: their integration sets the pane option `@apex_native_delivery`
to the agent's pid, `watch` and `send` never type into a pane that advertises it,
and messages enter the conversation without going through the input box. For a
manager, the tmux option `@apex_wake_mode` (manager session, falling back to
global; **default `polite`**) decides when pending pings may start a turn:

| `@apex_wake_mode` | Starts a turn |
|-------|-----|
| `quiet` | never — they arrive with the next human message, or during a turn that is running anyway |
| `polite` (default) | only while there is no draft in the input box |
| `eager` | as soon as there is something to say |

**Claude Code** has no API for this, so `apex-claude-wait.sh` uses a hook marked
`asyncRewake`: it waits in the background and exits 2 when apex has something for
the pane, and Claude Code puts its stderr into the conversation, waking an idle
session. A draft in the box is neither submitted nor cleared, and an open dialog
is not answered. The same hook delivers a Claude *member's* inbox. Things to know:

- It needs Claude Code 2.1.287 or later, and a session started after the hook was
  installed. Anything else is typed into as before; `tmux-apex.sh doctor` says
  which one a manager gets.
- Claude Code labels the message "Stop hook feedback". It is not an error.
- `polite` reads the draft off the rendered pane, so it can misjudge. That only
  moves the wake, never the draft. A draft left unchanged for `APEX_POLITE_STALE`
  seconds (600, read from Claude's environment) stops holding wakes back.
- A wake can still start a turn while you are typing, in `eager` or right as you
  begin. Your text stays in the box and is queued like any message sent mid-turn.
- Claude Code stops honouring a background hook that exits quickly 8 times in a
  row, so each waiter lives at least 3 seconds.

**pi** (issue #78) advertises at session start. The extension watches the member
records itself and injects pending pings with `pi.sendMessage`. It knows whether
the agent is idle and what is in the editor, so there `polite` means exactly
that, and what is waiting shows as a footer count.

**codex managers** (issue #102) are not typed into either, but nothing runs inside
codex for it: the watcher hands over the pending events with `codex queue`. An
idle codex starts a turn for them, and the draft in its input box stays as it is.
Checked against codex 0.180.0. Things to know:

- The message goes to the conversation that ran `tmux-apex.sh init`. codex also takes
  one for a conversation that is no longer open, and holds it until that is resumed.
  The watcher sees by codex's lock files that it was closed, or its codex killed, and
  then sends and types nothing. So after `/new`, or a restart without resuming, run `init` again. `doctor`
  says when events wait for that.
- codex closes a conversation only a minute after the last pane has left it. So when
  another one was opened meanwhile, in any codex, events wait until that minute is
  over, once per conversation. One that a member is known to be in does not count.
- The events are in the message itself and count as delivered once codex has taken
  it, so this does not depend on codex's hooks being trusted. When codex does not
  answer within 8 seconds it may or may not have it: the events stay pending and are
  sent again after `APEX_WATCH_RENUDGE`, so that one can arrive twice.
- After an interrupt (Esc) codex runs nothing from its queue until another turn starts,
  though it still takes messages. `codex queue --resume` does not change that. The
  watcher sees it in codex's rollout file and does not use the queue then. What was
  already in the queue waits for that turn.
- With no conversation on record, after an interrupt, or when `codex queue` fails, the
  watcher types, but only while codex's own input box is on screen, empty, and no turn
  is running or waits for an approval. With a draft, a dialog or a screen it does not know, it types nothing and
  the events stay pending. The same goes for the box codex shows while it starts,
  resumes or forks, before it has a conversation: its questions at the start replace
  that box and take single keys. What apex types into codex is pasted, which those
  questions and approvals do not take for an answer. The Enter after it is a key, so
  tmux sends it only while the cursor is visible and where apex last saw it, which
  it is not at those questions and approvals. A pane in a tmux mode is not typed into
  either (below).
- When neither way works, for another reason than a draft or a running turn, `doctor`
  says so and why, the event log gets one `watch-degraded`, and after three minutes
  the tmux clients of the manager show a message, once.
- `polite` also waits for a running turn to end. codex would hold the message until
  then anyway, and this way several events make one turn. Both are read off the
  pane. A draft holds for at most `APEX_POLITE_STALE`, as for Claude Code, here from
  the environment of the watcher; a turn for as long as its clock in "Working (9s •
  esc to interrupt)" runs.
- `polite` also holds events while codex asks for an approval or an answer. In its
  queue they would stay if that were dismissed with Esc. `eager` sends them anyway.
- Start it with `codex --no-daemon`, see below.

**Several codex sessions at once** (issue #125). codex 0.180 runs the hooks and tool
commands of every open codex in one shared server, with the `TMUX_PANE` of the codex
that started it. Nothing in them says which pane they are for, only which
conversation. So apex goes by that:

- A conversation on record for a manager or a member belongs to the pane on record.
- Any other one belongs to the only codex that can be using that server, unless the
  conversation on record for that pane is still open. All codex processes of yours
  count, also those outside tmux, except the ones started with `--no-daemon`.
- Otherwise it is not clear which pane is meant, and nothing is changed: no role ends,
  no status or pill is written, no event counts as delivered. `init` and the other
  commands stop with an error that says so. Only `doctor` and `help` still run.

A conversation is open while a codex holds its lock file, which apex reads from
`/proc/locks`, or with `lsof` where there is none. It never takes the lock itself. With
neither, apex takes the recorded conversation of the only codex to be closed, so that a
single codex can always run `init`.

A codex started with `--no-daemon` runs its own hooks, with the right pane, and `codex
queue` still reaches it. Members are started that way when their codex has the option.
For a manager do it yourself; an open conversation is moved with `codex --no-daemon
resume <id>`, in which codex may ask for a minute's patience before `r` continues it.
`doctor` and `init` name each manager and member that uses the shared server.

What is left without it: a new member's status stands still until its conversation is
on record, and after `/new` in a manager's pane the role ends up to a minute late. When
that pane goes over to a conversation that another codex already had open, events can
still go to the one it left until that is closed.

A codex that an agent runs itself, such as `codex exec` in a tool call, fires the same
hooks in that agent's pane. They are ignored. A wrapper that is called `codex` too, such
as Volta's, is not taken for one, because it shares the terminal of the real codex.

**In codex's sandbox** (such as `-s workspace-write`) the codex that runs a
command cannot be seen, so there `tmux-apex.sh` refuses too, except for `doctor` and
`help`. That also goes for a codex with `--no-daemon`. Let codex run `tmux-apex.sh`
outside the sandbox. Its hooks do not run in the sandbox and are not affected.

`send`, pair relays and `recover` nudges to an advertising *member* go into
its inbox (`$XDG_CACHE_HOME/tmux-delta/apex/<manager>/inbox/<member>.jsonl`,
format in the `tmux-apex.sh` header), which its integration drains and injects.
`tmux-apex.sh check [--peek] <member>` prints the unread messages. It exits 0
once they are printed and marked as handled, and 1 while they are still unread:
whatever was printed before an exit 1 is discarded by its reader. While it
cannot save how far it has read (disk full, `inbox/` or a lock file in it not
writable), or cannot read or print the messages (`jq` failing, output to a full
disk or a closed pipe), the manager is told, `status` lists the member (except
for an inbox that cannot be read, whose messages it cannot count), and the
messages arrive once `check` works again. A `check` that a signal ends may or may
not have marked them, so the readers take what it printed: a message can then
arrive twice, which is better than not at all. The inbox moves
with the member when its key changes (see [Crash recovery](#crash-recovery)).

**opencode** (2.x) does both parts in its plugin. A member's messages are sent as
prompts to the conversation of its pane, queued behind a running turn. A
manager's pings are added to a running turn at its next step, and start one when it
is idle, by `@apex_wake_mode`. Each has an id that opencode takes only once, so one that
is sent again because no answer came does not arrive twice. Without the plugin
nothing is delivered and nothing is typed, as typed text could answer a permission
dialog: `send` fails and says that the plugin is not loaded, a pair relay counts as
failed, and a manager's events stay pending, which `doctor` reports. While the pane
has no conversation of its own, or opencode's service does not answer, messages stay
unread in the inbox, and events pending.

This deliberately is not `/loop 1s`: a `/loop` tick spends a full manager turn
whether or not anything happened, which is why that fallback has to be slow.
Here the polling is free and only the events cost.

`scripts/install-agent-hooks.sh` writes all four (see Installation step 3), and
`tmux-apex.sh doctor` reports which of them are actually wired, argument
included; `init` runs the same check and warns if any are missing. Both halves
are worth having: the installer is what gets a fresh machine working, and
`doctor` is what catches an installer that has drifted from what the script
requires — the state this repo was in when the wiring existed but carried no
argument. A manager with no working wiring looks perfectly healthy from the
inside — `pending` keeps answering correctly for anyone who asks by hand — so
the check is the only thing that makes the failure visible.
Records on disk are the source of truth either way: `tmux-apex.sh status --json`
and `events.jsonl`.

How much of that an agent reports depends on what it exposes (see Installation
step 3): claude, pi, and opencode cover all three transitions, codex only the
idle one.
A worker that reports nothing still shows up in `status` — the manager just has
to poll it rather than being woken.

Manager designation is a tmux *session* option, so it does not survive a tmux
server restart. The on-disk state does; re-run `init` to re-adopt it.

### Sending into a member's pane

A codex member is sent messages with `codex queue`, to the conversation on record for
it. When there is none yet, that is the only open one in its worktree that is nobody
else's: a worker and its reviewer share that directory. If `codex queue` does not
answer in time, codex may have the message, so it is not typed as well: `send` fails
and says so, and a pair loop stays armed and tells the manager.

A member without in-process delivery (codex when its conversation is closed or not
known, or a Claude or pi that does not advertise it) gets `send` typed into its
pane, so it has to cope with whatever is already in that pane's input box, and with
the state of the pane itself:

- **A pane in copy mode or another tmux mode is not typed into**, whatever runs in
  it, and the mode is not left: somebody may be reading there. Keys would go to the
  mode, where a letter can act on the pane list or open a prompt that `send` then
  waits at. `send` fails and says why, so send again later. The watcher's nudge of a
  manager comes with a later tick. A pair relay is not tried again by itself: the
  loop is escalated as stuck, saying why, and `pair-resume` restarts it. `recover`
  tries its nudge again for a while for codex and opencode, and otherwise says that
  the member was not nudged.
- **A codex pane is typed into only while its input box is there and empty.** codex
  draws its approval dialogs and menus with another caret and in many shapes, and
  Enter in one could approve a command. So unless apex recognises codex's own box,
  with the cursor in it and nothing typed, `send` and pair relays type nothing and
  say why. A draft is not cleared there, except what apex itself left unsent
  (`[apex from:…`). A pane of an unknown agent that shows codex's box or
  something like its dialogs is treated the same. This goes for a codex member whose
  `codex queue` fails, including a codex that has no such command.
- **`status` reads codex's dialogs off the pane** (approvals for commands, file edits,
  permissions and MCP tools, questions from codex or an MCP server, and whether to
  trust the folder, as codex 0.180.0 draws them) and shows
  `needs-attention(permission-prompt)` with what is asked. A ping needs the member
  to report the change, which codex does through its `PermissionRequest` hook.
- **It tries to clear the box first.** An idle Claude Code box is not reliably
  empty — it paints predictive autosuggestion text into it — and appending to
  that would hand the worker one spliced line. Whatever was cleared is
  reported on stderr and stored as `cleared_input` on the `send` event, so
  nothing disappears silently. Clearing is best effort and verified rather
  than assumed: if the box will not drain, `send` says so on stderr and
  splices rather than claiming a clear it did not achieve.
  `APEX_SEND_CLEAR=0` restores the old append-anyway behaviour.
- **It verifies delivery.** tmux wraps a literal send in bracketed paste and
  some agent TUIs drop an Enter that lands mid-paste, so `send` reads the pane
  back, retries up to three times, and fails loudly (`send-unsubmitted` event,
  which records the text) rather than reporting a delivery that never
  happened. Retries clear and retype rather than firing a bare Enter — a bare
  Enter would submit whatever the box happens to hold, which after a
  successful send is often a fresh autosuggestion, i.e. the very thing this
  is here to prevent.
- **It pins the locale for the check.** The box edges it matches on are
  multibyte, so under a single-byte locale (`LC_ALL=C`, which hooks and cron
  hand it often enough) every box would read as empty and the clearing step
  would quietly stop happening. It runs the match under a UTF-8 locale of its
  own choosing, scoped to the call.

A linked pair's relays go through the same path and get the same treatment, on
the `pair-relay` and `pair-relay-failed` events. That matters more there than
for `send`: a relay fires from a background `run-shell` with no operator
attached, so the stderr report is unread and the event is the only surviving
record — including when the delivery that displaced the text then failed, since
the draft is gone either way.

Because the event is the sole record there, it distinguishes the two outcomes
that stderr distinguishes and a bare `cleared_input` would not. `cleared_input`
is the pre-send box read: whatever the box held before the delivery. On its own
it means the box then drained and that text was discarded. `spliced_onto`
alongside it means the clear did not take — the delivery was appended instead,
and the receiving agent got `<draft><message>` as one garbled instruction; the
value is that combined line, so the two keys hold different text. The splice is
the worse outcome and the one you want to find in the log, so it gets its own
key rather than reading identically to a clean discard. Filter on
`spliced_onto` first: `cleared_input` alone is only a clean discard when
`spliced_onto` is absent. `send` reports both the same way.

A splice does not by itself count as a failed delivery — the message did go in,
garbled onto the draft — so it is recorded and nothing escalates on it. The
submit check does see past it, though: because the box reads
`<draft><message>`, it is told what the draft was and strips it before matching
its own text, so a spliced delivery whose Enter was *swallowed* reports as
unsubmitted like any other rather than as a success (issue #22). Before that,
the mismatch read as "our text is gone, so it was submitted", and a garbled,
unsent relay advanced the round.

`status` lists any unsent text it finds in member input boxes, with the caveat
attached: it is usually the agent's own autosuggestion rather than a failed
delivery or stray injection, which is otherwise impossible to tell apart from
outside the pane (issue #10).

### Spawn profiles

`--profile NAME` is shorthand for a named `{agent, model, agent_flags}`
bundle, so the manager doesn't have to reassemble raw flags for every spawn.
Definitions are layered from two JSON files, merged shallowly by profile name
(a user profile fully replaces the repo one of the same name — no
field-by-field splicing between files):

| File | Role |
|------|------|
| `scripts/lib/apex-profiles.json` | repo defaults, checked in |
| `${XDG_CONFIG_HOME:-~/.config}/tmux-delta/apex-profiles.json` | optional user overrides/additions |

Each entry:

```json
"hard": {
  "agent": "pi",
  "model": "anthropic/claude-opus-5-6",
  "description": "Tricky refactors, ambiguous specs, anything touching shared/critical code."
}
```

Default tiers ship as `trivial` (haiku) → `easy`/`standard` (sonnet) →
`hard` (opus) → `extreme` (fable), Anthropic's model tiers cheapest/fastest
to most capable/expensive, all on the pi agent with exact `provider/id` model
ids. pi has no permission modes, so they carry no `agent_flags`; an autonomous
spawn on them warns that the flags are unclassified (see below) and proceeds.
`easy` and `standard` are currently identical apart from their descriptions:
on claude they differed only in permission mode. To run a tier on another
harness, override it in your user file, or pass `--agent`, `--model` and
`--agent-flags` together, since all three are spelled per agent. Run `tmux-apex.sh
profiles` to see the current merged set, since these are meant to be edited
freely and the shipped names/models are starting points, not fixed policy —
in particular, model aliases and pricing drift over time and across
providers, so re-verify them periodically rather than trusting this table
indefinitely.

### Autonomous mode and the permission mode must agree

`spawn` carries two knobs that only make sense together: `--mode`
(`autonomous`, the default, or `interactive`) and the permission mode /
agent flags. `--mode autonomous` appends a system prompt telling the agent to
work to completion without a human — commit, push, open a draft PR — while
`acceptEdits` (and claude's bare default) pauses for approval on every shell
command. That pair cannot work: the worker stalls on its first `git` call with
nobody watching.

Since it is created in `spawn`, it is refused in `spawn`. An autonomous spawn
whose permission mode is known to prompt fails immediately, naming both values
and where the permission mode came from:

```
$ tmux-apex.sh spawn --issue 42 --agent claude --agent-flags acceptEdits
tmux-apex: spawn: --mode autonomous conflicts with permission mode 'acceptEdits'
  (from --agent-flags acceptEdits).
  ...
    --agent-flags bypassPermissions   run it unattended (overrides the profile)
    --mode interactive                keep the approval prompts and watch it yourself
```

The check runs on the *resolved* values, so it covers a hand-rolled
`--agent-flags`, a `--profile`, and any mix of the two — a new profile or a new
flag string cannot reintroduce the combination. `--mode interactive` is never
constrained: prompts are the point there.

Flags are classified per agent, never universally — a marker one agent reads as
"skip every gate" is an unknown argument to another, and the agent that rejects
it falls back to prompting. Only the flags whose approval behaviour this repo
documents are classified at all:

| Agent | Runs unattended | Prompts |
|---|---|---|
| claude | `bypassPermissions`, `--dangerously-skip-permissions` | `default`, `acceptEdits`, `plan`, and no flags at all |
| codex | `--ask-for-approval never`, `--dangerously-bypass-approvals-and-sandbox` | any other `--ask-for-approval` |
| opencode | `--auto` | — |

Anything else — including every `pi` flag and any future token — is classified
neither way. Those spawns proceed with a warning on stderr rather than being
refused or silently accepted, since refusing would be a guess.

**A permission mode that can run unattended reduces blocking; it does not
eliminate it.** Claude Code's own safety classifier gates dangerous operations
regardless of permission mode, so even a `bypassPermissions` worker can sit on
a modal prompt indefinitely (observed once here for nearly seven hours, on an
`rm` against an unquoted glob — correctly blocked). Making a blocked worker
*visible* instead of silent is a separate problem, tracked in issue #63.

`--profile` only fills the `--agent`/`--model`/`--agent-flags` fields the
`spawn` call didn't already set explicitly — pass any of those three
alongside `--profile` to override just that field for one spawn, e.g.
`spawn --issue 42 --profile hard --model anthropic/claude-opus-5-6:xhigh`. Omitting
`--profile` entirely is unchanged from before this feature existed — raw
`--agent`/`--model`/`--agent-flags` still work with no profile involved.

### Per-spawn agent configuration

`spawn` sets these in the new session's environment; `tmux-dev-layout.sh` reads
them when launching the agent:

| Variable | Effect |
|----------|--------|
| `CODING_AGENT_MODEL` | `--model` (opencode: the model of the new conversation) |
| `CODING_AGENT_PERMISSION_MODE` | `--permission-mode` |
| `CODING_AGENT_ROLE` / `CODING_AGENT_APEX_SESSION` | appends a system prompt telling the agent it is managed: report blockers instead of waiting on a human, expect follow-ups, never merge or close |

### Session options

| Option | Set on | Value |
|--------|--------|-------|
| `@apex_role` | manager + members | `manager` \| `worker` \| `monitor` |
| `@apex_session` | members | manager's session name |
| `@apex_member` | members (pane-scoped) | the member's key, `<session>:<pane>`, by which a renamed one is recognised |
| `@apex_task` | members | `issue:42` or `pr:17` |
| `@apex_wake_mode` | manager session or global | the manager's wake mode: `quiet` \| `polite` (default) \| `eager` |
| `@apex_native_delivery` | agent panes (pane-scoped) | pid of an extension that takes apex delivery in-process (pi, opencode) |
| `@opencode_session` | opencode panes (pane-scoped) | the conversation that this pane has (see opencode in Installation step 3) |
| `@agent_pane` | any dev-layout session | pane id of the coding-agent split |
| `@agent_present` | agent panes (pane-scoped) | `1` once a hook has fired there |
| `@agent_working` / `@agent_needs_attention` | agent panes + session aggregate | `1` |
| `@agent_prompt` | apex Claude Code panes | `1` while a permission prompt may be on record |
| `@agent_icons` | any session | rendered per-agent icon string |
| `@agent_icons_outline` | any session | same, styled to read on the selected (mauve) pill |

### Crash recovery

Members are pane-scoped, so a tmux server crash (or `kill-server`) takes every
worker with it while the durable member records under
`$XDG_CACHE_HOME/tmux-delta/apex/<manager>/members/` survive. `recover` walks
those records, and for each one whose pane is gone it recreates the session and
pane and restarts the agent **on its original conversation** rather than from a
blank context.

It does the same for a member whose pane is still there but whose agent has
exited (one started by hand from a shell, or a dead pane kept by
`remain-on-exit`). It adds a new pane and leaves the old one, with its
scrollback, as a plain pane. Pings and `status` report both cases as
`agent-exited` or `dead`.

A dying agent sends no event, so the watcher looks: each tick it checks every
member it has something to learn about, with the same test as `status` and
`recover`, and pings the manager once per death. It stays quiet about a member
still launching, one being reaped, and one already reported as finished (idle
and delivered outside a running pair loop, or part of a completed pair).

An agent started again by hand in the same pane clears an `attention` left on
record by the earlier one. An event the manager has not seen is still delivered.

A member is known by its key, `<session>:<pane>`, and keeps everything when that
changes: its record, its inbox with its read position, and its place in a paired
review, a relay that is still undecided included. That goes for `recover`, for
`relink`, and for a session that was renamed or a pane that was moved to another
one. tmux tells nobody about a rename, so the next hook, `send` or relay that
concerns the member notices it. Both names work in every command, and
`events.jsonl` gets a `member-moved` entry.

A restarted tmux server numbers its panes from `%0` again, so a recovered member
can get the key that another dead one still has. That one is then kept as
`<session>:<pane>-dead`, where `recover` still finds it.

`recover` can resume a conversation because each member record carries an `agent_session_id`: the
id of the conversation it is in, for every supported agent. The member's own
hooks report it, read from the agent's session variable
(`CLAUDE_CODE_SESSION_ID`, `PI_SESSION_ID`, `CODEX_THREAD_ID`, or
`OPENCODE_SESSION_ID`; see
`scripts/lib/agent-session.sh`). Those variables leak into child processes, so
the nearest agent among the caller's ancestors decides which one is read. A
member that starts a new conversation is re-recorded on its next event.

When an agent publishes nothing, the id is discovered from its session store
instead. For Claude Code that is the transcript under
`~/.claude/projects/<mangled-worktree>/<id>.jsonl`, and for pi the session file
under `~/.pi/agent/sessions/--<mangled-worktree>--/`, both matched by `cwd` plus
the opening task prompt (a worker and its reviewer share a worktree, so the prompt
is the only thing that tells them apart — hence the single copy of that text in
`scripts/lib/agent-prompts.sh`). codex falls back to the newest
conversation in the worktree, and opencode has no fallback. A skill command is stored expanded rather than
verbatim, so a reviewer's opening prompt is folded back before matching: claude's
`/delta-review 17` from its `<command-name>`/`<command-args>` form, pi's
`/skill:delta-review 17` from the `<skill name="delta-review" …>` block it
inlines. A reviewer started with the old `/my-pr-review 17` still matches. The
marker has to be followed by end-of-line or a space: `/delta-review 4` is a
prefix of `/delta-review 43`, and resuming the wrong PR's review looks like it
worked. The
id only exists after the member's first turn, so it is filled in on the member's
first `event` call, not at spawn.

The agent's session store is the authority. `recover` resumes the recorded id
when the store still holds that conversation, and re-derives it otherwise,
saying so when a recorded one no longer resolves. A record that went stale (or
was written empty because nothing resolved) therefore self-heals rather than
pinning recovery to a dead conversation. Registration writes the field
unconditionally — a member is born there, so there is nothing to inherit from a
recycled pane id. When registration does find a stale record on a pane id tmux
reused, it replaces it and writes a `stale-record-replaced` entry to
`events.jsonl`: the real call sites redirect stderr to `/dev/null`, so a warning
alone would never be seen.

**Run `recover` before `reap`, never the other way round.** `reap` removes
the worktree and deletes the branch, so a crashed member's uncommitted or
unpushed work is gone for good — and `recover` cannot help afterwards, because it
skips members whose worktree is missing. `reap` therefore holds back any member
with uncommitted changes or commits no remote has, printing `HOLD:` and the
reason instead of taking it; `--force` overrides that. The check asks the remote
directly (`git ls-remote origin refs/heads/<branch>`, falling back to the local
remote-tracking view when the remote cannot be reached) rather than reading
`commits_ahead`, because a worker branch often has no local remote-tracking ref
under a narrow `remote.origin.fetch` — exactly the member whose work is at stake.

Once a PR is merged, its commits up to the PR's head count as merged. Two cases
are held although nothing would be lost, and only `--force` takes them: the base
was merged into the branch after the PR was merged, and the PR was rebased or
force-pushed from somewhere else.

**Ignored files** go with the worktree too, so one that is only there holds the
member, and the `HOLD:` line names it. These do not hold, and the dry run names
them:

- directories that an ignore rule names (`node_modules/`), or that ignore
  themselves with their own `.gitignore` (`.venv/`), with all that is in them. A
  directory that no rule names still holds, even if every file in it is ignored.
  A bare wildcard names nothing, so what `/tmp/*` and `/log/*` match in a Rails
  project holds, and so does what `/data/[^.]*` matches. A bracket for the two
  cases of a letter, as in `[Bb]in/`, is part of a name.
- what a tool writes again by itself: `.coverage`, `.coverage.*`,
  `coverage.xml`, `*.pyc`, `*.tsbuildinfo`, `next-env.d.ts`, `.eslintcache`,
  `.DS_Store`, `.pnp.cjs`, `.pnp.loader.mjs`, `.yarn/install-state.gz`,
  `.yarn/cache/` and `.yarn/unplugged/`. A file of yours under one of these names
  is deleted as well.

An ignored file that the main tree has with the same content, such as a copied
`.envrc`, does not hold and is not named.

These hold as well: a changed file that `git status` is told to hide
(`skip-worktree`, `assume-unchanged`) and that the main tree does not have, a
directory that cannot be read, and a submodule that is checked out: git does not
remove such a worktree unless forced, and `reap` does not look for work in the
submodule. `--force` takes it along. Files that a sparse checkout leaves out do not
hold, nor does a hidden change of a file's mode alone.

`KEPT:` is for what `--force` cannot do either. Nothing is closed or removed then:

- **A folder in the worktree that you cannot empty**, such as a read-only one or what
  a container made as root, in an ignored directory too. git would delete a part, fail
  there, and no longer have the folder as a worktree. The line names the folder: change
  its permissions or owner, and run `reap` again.
- **A folder that git no longer has as a worktree.** It can be what such a removal has
  left. It can also still be the whole worktree, with work that was never committed, for
  example after a `git worktree prune` while its disk was not mounted. `reap` cannot tell.
  Look through it, and delete it only once nothing in it is needed. The next `reap` then
  removes the record. The branch is still there.
- **A folder that git still has as a worktree, but whose `.git` is gone or leads
  elsewhere**, as when its disk is not mounted. Put that right first.

None of these, nor a submodule, matters while another member is still at work in the
worktree: then it stays, and only the finished member's pane and record go.

`reap --yes` names what it deletes too. It judges each member again right before
removing it, and keeps one that changed after the list was printed. Without
`--force` it waits up to 5 seconds after closing the member's pane for what ran
in it to end, looks once more, and removes the worktree without forcing git: what
changed by then stays, with the branch and the record, and the line says why. A
member with a process still running is kept too, and the next `reap` holds it, and
any other member of that worktree, until the process has ended. On Linux, a process in
a sandbox or container whose terminal only has the same number as the pane's does not
count, unless it works in the worktree or `reap` may not see where it works. One that
has left both the pane's terminal and its process tree, as a daemon does, is not seen. Once a
member is kept, so is every other member of its worktree that has not been
reaped yet. The branch is deleted only if it is still at the commit that was
judged.

`reap` and `recover` also never act on a guess about who is alive. A worktree stays
as long as any live member's record names it, whatever its session is called now,
and `reap` says who is using it.

A member whose worktree the manager is in (where `reap` runs, or a pane of the
manager's session) is not reaped at all, `--force` or not. Its record stays, so
run `reap` again once the manager has left.

`reap` closes a finished member's own pane, and then a session only when all of
this holds; otherwise it leaves it open and says why, in the dry run too:

- **tmux-delta made it for the removed worktree.** It marks the sessions it makes
  (`@delta_session_dir`), so a rename changes nothing, and one of your own stays,
  wherever it was started or moved to. A session from before the mark counts only
  if an apex spawn made it in that worktree for the task being reaped. Any other
  older one stays, including one `recover` made, and that of a pair from before
  the mark whose worker and reviewer were reaped in separate runs.
- **It is not the manager's.**
- **Nothing else runs in it.** A pane with a program or script of yours keeps the
  session open, suspended ones included, and so does a pane that cannot be
  checked. A shell at its prompt does not, nor does the editor tmux-delta started
  beside the agent. Programs run from inside that editor, and background jobs of
  a shell, are not seen.

The worktree and the record are gone by then, so a later `reap` does not come
back to a session left open: close it yourself, with the command `reap` prints.

Deleting a worktree in the picker yourself closes its session as before.

A member marked `UNCLEAR` is left alone by both, and `status` shows it too: its pane
may be its own, renamed, or that of another member with the same pane id and the
same task. That can only happen to a pane registered before panes carried their key
and renamed before its agent's next hook. The message has the command that tells the
pane whose it is, and that settles it for both.

For the same reason, `commits_ahead` in `status`, `status --json` and the manager
ping lines is **nullable**. Where the count cannot be determined it is `null`,
rendered as `unpushed?` in the table and `commits_ahead=unknown(unpushed?)` in a
ping line. It is never 0 as a stand-in for "could not tell": 0 means fully
pushed, and nothing else. Members with no branch at all — no worktree, or a
worktree that is gone — omit the field entirely rather than claiming anything
about pushing.

`status` pays one `ls-remote` per member to turn as many unknowns as it can into
real numbers; the per-hook path does not, so a ping line is likelier to say
`unknown` than the table is. When `status` does ask, the remote's answer wins
outright over a local `origin/<branch>` ref, which is only ever as fresh as the
last fetch — preferring the cheap local number because it answered first is the
same quiet-wrong-number failure by a different route. In particular, a stale
`origin/<branch>` for the branch being measured is never allowed to cancel out
that branch's own commits once the remote has said it has no such branch.

`--force` genuinely takes a dirty worktree: `gwtrm`'s `-f` used to skip only the
first confirmation and prompt again for uncommitted changes, which with no tty
failed into an "Aborted." path that returned success for a worktree it had not
removed. `-f` now covers both prompts (the picker shows the dirty-file warning
itself, so an interactive delete loses nothing), the picker reports a worktree
that survived, and `reap` removes the worktree *before* deleting the member
record — so if cleanup fails anyway it says `worktree survived cleanup` and
keeps the record, which is the only thing `recover` can act on.

`recover` is a dry run by default, like `reap`; `--yes` acts. Pass member keys
to limit it. It skips members whose worktree is gone, and members whose task is
already live in a pane. When no conversation can be resumed it says so and
starts a fresh one on the same task. Non-claude agents always restart fresh —
their thread ids are recorded but not yet wired to a resume flag.


## Tests

Each suite is a zsh script; run one, or all of them a few at a time:

```bash
zsh tests/apex-lock.test.sh
ls tests/*.test.sh | xargs -P4 -I{} zsh -c 'zsh {} >/dev/null 2>&1 || print FAIL {}'
```

They give the same result from a plain shell, a tmux pane or a coding agent's
session. Every suite first sources `tests/lib/hermetic.zsh`, which replaces
`HOME` and `TMPDIR`, clears the tmux, agent and apex variables, closes stdin,
and hides the processes above the suite from the agent detection. A new suite
must do the same; `tests/hermetic.test.sh` fails otherwise.

Make a suite's files under `TMPDIR`, with a template, as
`mktemp -d "$TMPDIR/name.XXXXXX"`: without one, macOS ignores `TMPDIR`. The
folder is removed when the suite ends, after any tmux server with a socket in it
is stopped.

Some of the suites:

```bash
tests/apex-delivery.test.sh
tests/apex-send.test.sh
tests/apex-pair.test.sh
tests/apex-watch.test.sh
tests/apex-recover.test.sh
tests/apex-move.test.sh
tests/apex-lock.test.sh
tests/agent-icons.test.sh
tests/status-format.test.sh
tests/keys.test.sh
tests/clean-install.test.sh
```

None of them needs a live agent. All but `clean-install.test.sh` and
`apex-move.test.sh` also work without a tmux server — they stub `tmux`, and
`apex-lock.test.sh` never calls it. `keys.test.sh` also starts a private tmux server, on a socket of its own, to
evaluate one format string when `tmux` is installed.

Covers apex ping delivery: which output channel `apex-manager-notify.sh` picks
per event, that an invocation which cannot deliver also does not *consume*
(pings stay pending), and `doctor`'s wiring detection against fixture settings
files — correctly wired, unwired, wired without the argument, wired with another
event's argument, and malformed JSON. `tmux` and `tmux-apex.sh` are stubbed, so
it needs neither a live agent nor a tmux server.

`apex-pair.test.sh` covers the linked-pair state machine: the relay in both
directions, the round cap, a missing verdict, an unreachable or dead partner, a
failed `gh pr ready`, and the two properties the feature exists for — no manager
ping on an intermediate round, exactly one on termination. It also pins down the
option parsers: zsh's `shift 2` with a missing value leaves `$#` unchanged, so
every two-argument flag is asserted to fail fast rather than spin. tmux is a
file-backed option-store stub and `gh` records its argv, so member state is the
real thing but nothing touches a live PR.

It also pins the two halves together: `install-agent-hooks.sh` runs into a
throwaway `$HOME` and `doctor` has to accept what it wrote, both from scratch and
on top of a stale argument-less wiring. Those two drifting apart is what
silently un-wires delivery on every machine at once.

`apex-watch.test.sh` covers the fast poller: that the tick's gate stays cheap
and matches `pending`'s predicate, that one event produces exactly one nudge,
and — the part that makes writing into the manager's pane defensible — that a
draft still being typed is never clobbered while a box frozen past the grace
window still gets delivery. One tick is a pure function of the state files, the
captured pane and its own saved state, so a fake `tmux` covers all of it; no
daemon and no live agent are involved.

It also pins the degraded paths, which is where a poller fails *silently*: a
garbage state file must cost at most one duplicate nudge rather than one per
tick and must never clear a draft, one unparseable member file must not hide
every other member's pending event, a comma in a session name must not misalign
names against documents, and a stale pidfile whose pid now belongs to something
else must read as not-running rather than as a healthy watcher.

`agent-icons.test.sh` covers the session pills' per-agent icons: one glyph per
agent pane in its own state, outline variants for the selected pill, presence
that survives an idle turn but not an exited agent, the `+N` overflow and its
urgency colour, and that `--ack` reaches the current window's panes only.

`keys.test.sh` covers the key bindings `tmux-delta.tmux` installs. A stub `tmux`
keeps the root table as files, so each case is "what is bound after this load":
the preset off binds only the picker and `PageUp`; on, every key in the table; an
overridden or empty per-key option is respected; every preset binding passes its
key through under `ssh`; and reloading, re-pointing a key or turning the preset
off leaves nothing behind, without touching a binding of the user's own. `PageUp`'s
condition is evaluated by a real `tmux` when one is installed.

`status-format.test.sh` is a static check on `tmux-delta.tmux`: every `${VAR}`
used in a format string is actually assigned (an unset one expands to nothing in
tmux and silently unstyles a pill), and both icon slots are present in both
pill branches.

`tests/apex-recover.test.sh` covers crash recovery: picking a worker's own
conversation out of a worktree it shares with its reviewer, `--resume` argv
construction and its fresh-start fallback, `recover`'s dry run / `--yes` /
idempotency, a recycled pane id neither faking a live member nor corrupting an
existing member's record, one
task per member (never `issue:42pr:43`), and an apex spawn into a session that
already has a member landing in its own new pane without rewriting that
session's `CODING_AGENT_*` env, and colliding task numbers (PR 4 vs 43, issue 4
vs 42) not matching each other's transcripts. `tmux`, `gh` and `git` are stubbed.

`tests/apex-move.test.sh` covers a member whose key changes, against a real tmux
server on a private socket: sessions renamed and panes moved during a running
pair loop, `recover` of either half or both, also after the server died, a relay
that is undecided at the time, and sends, hooks, reads and renames all at once,
where each message has to arrive exactly once. Moves are also killed, and records
moved under a reader, at fixed points. It runs `reap` on real worktrees, for what
it must not delete.

`apex-lock.test.sh` covers the per-member mutex (see below). It runs real
concurrent processes, because the claim being tested is a
concurrency claim: sixteen writers of disjoint fields must all survive, the pair
race must keep both halves, four contending processes must never overlap in the
critical section (each holder checks for itself and fails loudly), a SIGKILLed
holder's lock must come free, twelve concurrent seq bumps must hand out twelve
distinct numbers, and a compare-and-set on a value that moved must refuse rather
than write. It also pins the degraded paths — the lockdir fallback, and a lock
that cannot be taken at all still writing but logging `lock_timeout`.

`clean-install.test.sh` starts a real tmux server on a private socket and
throwaway `HOME`; a wrapper refuses any socket outside its temp directory, so
it cannot reach yours. It checks that `status-interval` becomes 5 when it was tmux's
default 15 and is left alone when you chose another value, and that
`examples/tmux.conf` sources without errors while TPM and catppuccin are missing
and runs TPM once it exists.

### Writing member records

Every member record write is a read-modify-write: read the JSON, merge a patch,
`mv` the result into place. The `mv` is atomic, so a record is never torn, but
two processes that read the same starting state each write a result missing the
other's fields and the last `mv` silently wins. That was harmless while every
writer only touched its own record. Linked pairs broke the assumption:
`_pair_advance` writes `{pair_round, pair_turn}` onto the *partner's* record and
then relays into its pane, which wakes the partner agent whose own hooks merge
`{status, seq}` into that same record. A lost `pair_turn` flip stalls the round
with nothing logged and no escalation.

So `apex_member_merge` holds a per-record mutex on `members/.<session>.lock`,
taken with `zsystem flock` from zsh/system — a real advisory lock, held on an
open descriptor. The kernel drops it when the holder exits, and that is the whole
reason to prefer it over a lockfile protocol of our own: hook processes are
killed freely (tmux teardown, `^C`, a crash mid-write), so any lock we release
ourselves needs a staleness rule, and a staleness rule has no safe
implementation. Stealing a stale lock means removing it and creating your own,
and two waiters that saw the same stale lock will each do that and each believe
they won — a pid file does not settle it either, because `$$` is shared by every
zsh subshell forked from one shell. The kernel already knows what we would be
guessing at.

Two knobs: `$APEX_LOCK_WAIT` (5s) before giving up, and `$APEX_LOCK_POLL`
(0.02s) between retries. The second is not cosmetic — `zsystem flock` retries
once a second by default, and a critical section here is two `jq` forks, so a
waiter on that cadence is running a lottery it usually loses. Giving up writes
anyway and logs `lock_timeout` to `events.jsonl`: dropping a state update is
worse than a racy one, and the point of the lock is that a lost write is never
silent. If the member has moved to another key meanwhile, that write puts a record
back under the old one: no lookup takes it for the member's, it is removed, and the
writer writes again, a status only if there is no newer one. The exception is moving a member to another key, which is not
done without its locks, and logs `lock_timeout` with `"move":true`: two moves side by
side can remove the member's messages, and nothing is lost by not moving. The
member's next hook tries again. So it does when an agent came back in a new pane and
`relink` could not move its member there, and so does the check for messages that
Claude Code, pi and opencode make every 30 seconds. Until then the member counts as
alive, so `recover` and `reap` leave it alone, but `send` says it is not running. An
idle codex makes no such check and waits for its next prompt. A paired review whose
other half ends its turn in that time looks again every 30 seconds, and is reported
as stuck after two and a half minutes.

A zsh built without zsh/system falls back to `mkdir` of a sibling `.lock.d`.
`mkdir` is a sound create-exclusive, except in uutils coreutils 0.10.0, where two
callers can both succeed. What it cannot do safely is recover a lock
whose holder died, so the fallback never steals one. A wedged lock costs each
later writer one `$APEX_LOCK_WAIT` stall and then an unlocked, logged write —
degraded and noisy, never wedged, and never two holders except behind a critical
section that has already stalled past `$APEX_LOCK_STALE`. The directory is cleared
only once a writer has already given up, so nobody ever claims a lock they
stole — but a holder that is live and stalled for 30s does get its directory
removed under it, and the next writer then runs alongside it. That is the one
multi-holder path left, and it needs a two-`jq`-fork critical section to hang for
half a minute.

A record that is destroyed or given another key takes its lock file along, removed
by whoever holds the lock (`apex_lock_retire`). Someone may still be waiting on the
removed file, and the key can come back, as when a session is renamed and renamed
back. So `apex_lock_acquire` checks that what it locked is still the file at that
path, and starts over if not.

`apex_member_rekey` is the only thing that gives a member another key. It holds the
locks of both records and both inboxes, links the inbox under the new key and leaves
a note under the old one, in `moved/`, that says what the new one is. Then it renames
the record, and that one `mv` is the move: killed before it, the member still has
everything under the old key, and killed after it, everything under the new one.
Whatever is left on the other side is nobody's and is replaced or cleared later.
Every read or write by the old key follows the note, and one that was waiting for a
lock looks up the key again once it has it. So a hook, a `send` or a relay that
arrives during a move lands in the record or inbox that is in use.

Reads take no lock, so read a record with `apex_member_get` or `apex_member_jq`, not
with `jq` on a path looked up earlier. The record can move in between, and the error
looks like an empty field. For the same reason, ask `apex_member_exists` whether a
member is still there, rather than testing for the file.

Two writers need more than a merge. `apex_member_merge_bump` increments `seq` in
the same critical section as the status write, because `_settle` arms a callback
keyed on the number it was handed — two hooks claiming one `seq` means a callback
can fire for a turn that is already over. And `pending --mark-delivered`
compare-and-sets on `seq` (`apex_member_merge_cas`), since it is the one writer
whose correctness depends on a value it just read: if the member transitioned in
between, marking that `seq` delivered would swallow a transition the manager
never saw. A refused CAS re-reports the member on the next pull, which is the
safe direction and self-heals in one round-trip.

## Shell functions (gwt.zsh)

| Command | Description |
|---------|-------------|
| `gwta <branch>` | Create worktree for branch (creates if new, checks out if exists) |
| `gwtrm [-f] <path-or-branch>` | Remove worktree and delete branch. By branch name it removes only the folder `gwta` would have made; for a worktree anywhere else, pass its path. `main`, `master` and the default branch are never deleted |
| `gwtl` | List all worktrees |
| `gwtp` | Prune stale worktree refs |

## License

[MIT](LICENSE)
