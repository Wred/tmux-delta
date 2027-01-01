/**
 * tmux-delta integration for opencode — the opencode equivalent of
 * claude-plugin/.
 *
 * Installed by scripts/install-agent-hooks.sh (a symlink at
 * ~/.config/opencode/plugin/tmux-status.js). Two jobs:
 *
 * 1. Status. Drives the session pill and, for an apex member, tells the
 *    manager when this agent is busy, blocked, or idle (agent-tmux-status.sh):
 *      set    → working.   No ping.
 *      notify → blocked on a human. Pings the manager IMMEDIATELY, no debounce.
 *      clear  → idle.      Pings the manager after a quiet window.
 *    permission.asked / permission.replied are opencode bus events; if this
 *    build does not deliver them to plugins the mapping quietly degrades to
 *    working/idle, which is still enough for the apex manager to track it.
 *
 * 2. Apex manager delivery (apex-manager-notify.sh), mirroring the Claude Code
 *    hooks. On a new session and on every user message it relinks this tmux
 *    session's apex role to this conversation; pings pending for a manager go
 *    into the system prompt of the next model request — which opencode builds
 *    for every step of a turn, so a ping that lands mid-turn is in front of
 *    the very next call. The script prints nothing, and costs one tmux call,
 *    for a session that is not a manager.
 *
 * 3. In-process apex delivery, so nothing is typed into this pane (and
 *    `opencode run -s`, which the open TUI never redraws, is not needed). While
 *    the pane is an apex member, the plugin sets the pane option
 *    @apex_native_delivery to its pid, which tells tmux-apex.sh `send` to store
 *    messages in the member's inbox instead. A 1s tick drains the inbox with
 *    `tmux-apex.sh check --json` (which owns the format and marks messages
 *    handled) and injects each message with client.session.promptAsync, which
 *    the TUI renders and which queues behind a busy turn. The target is the
 *    last session with a user message, else the latest one created; subagent
 *    sessions (parentID) are never targeted. The option is withdrawn on exit.
 *
 * opencode publishes no session id to child processes, so every call hands it
 * over (DELTA_AGENT_SESSION_ID), and the shell tool's commands get it as
 * OPENCODE_SESSION_ID through the shell.env hook — the name
 * scripts/lib/agent-session.sh reads, so `tmux-apex.sh init` run by an
 * opencode manager records which conversation it belongs to.
 */

import { execFile, execFileSync } from "node:child_process";
import { existsSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

function resolveScript(name) {
	const candidates = [];
	try {
		// Alongside this file in the tmux-delta checkout. The installer links
		// it into the agent's extension directory, and runtimes differ on
		// whether import.meta.url names the link or its target, so resolve it.
		const here = dirname(realpathSync(fileURLToPath(import.meta.url)));
		candidates.push(join(here, "..", "..", "scripts", name));
	} catch {}
	candidates.push(join(homedir(), ".local", "scripts", name));
	for (const c of candidates) if (existsSync(c)) return c;
	// README step 2 puts scripts/ on PATH.
	return name;
}

const STATUS = resolveScript("agent-tmux-status.sh");
const NOTIFY = resolveScript("apex-manager-notify.sh");
const APEX = resolveScript("tmux-apex.sh");
const APEX_ROOT = join(process.env.XDG_CACHE_HOME || join(homedir(), ".cache"), "tmux-delta", "apex");

const envFor = (sessionId) =>
	sessionId ? { ...process.env, DELTA_AGENT_SESSION_ID: sessionId } : process.env;

function tmuxStatus(action, sessionId) {
	if (!process.env.TMUX) return;
	execFile(STATUS, [action], { env: envFor(sessionId) }, () => {}).stdin?.end();
}

// Pending pings for a manager, or "" — never throws, never takes long.
function pending(point, sessionId) {
	if (!process.env.TMUX) return Promise.resolve("");
	return new Promise((resolve) => {
		const child = execFile(NOTIFY, [point], { env: envFor(sessionId), timeout: 10_000 }, (_err, stdout) =>
			resolve((stdout ?? "").toString().trim()),
		);
		// Nothing to send: close stdin so no hook script waits on it.
		child.stdin?.end();
	});
}

// stdout of a helper, or "" — never throws, never takes long.
function run(file, args, sessionId) {
	if (!process.env.TMUX) return Promise.resolve("");
	return new Promise((resolve) => {
		const child = execFile(file, args, { env: envFor(sessionId), timeout: 10_000, maxBuffer: Infinity }, (err, stdout) =>
			// What `check` printed before exiting 1 is still unread, and comes again.
			// Ended by a signal (the timeout) it may be marked, so that is taken.
			resolve(args[0] === "check" && err?.code === 1 ? "" : (stdout ?? "").toString().trim()),
		);
		child.stdin?.end();
	});
}

const mtime = (p) => {
	try {
		const st = statSync(p);
		return `${st.mtimeMs}:${st.size}`;
	} catch {
		return "";
	}
};

// This pane's apex member id ("session:%pane") and manager, or undefined for
// anything but a member (a manager must keep getting nudged by `watch`).
async function memberIdent() {
	const pane = process.env.TMUX_PANE;
	if (!pane) return;
	const out = await run("tmux", [
		"display-message", "-p", "-t", pane,
		"#{session_name}\t#{pane_id}\t#{@apex_role}\t#{@apex_session}",
	]);
	const [session = "", paneId = "", role = "", manager = ""] = out.split("\t");
	if (role && role !== "manager" && manager) return { manager, member: `${session}:${paneId}` };
}

export const TmuxDeltaStatus = async ({ client } = {}) => {
	// Consumed pings wait here, per conversation, for its next model request.
	const carried = new Map();
	const carry = (id, text) => {
		if (!id || !text) return;
		carried.set(id, [carried.get(id), text].filter(Boolean).join("\n"));
	};

	// ── in-process delivery ──
	const pane = process.env.TMUX_PANE;
	const subagents = new Set();
	let chatSession; // last session with a user message
	let createdSession; // fallback: latest session created
	let ident;
	let identAt = 0;
	let advertised = false;
	let seen = "";
	let scannedAt = 0;
	let ticking = false;
	let retry = []; // messages `check` handed over but promptAsync refused

	const advertise = (on) => {
		if (!pane || !process.env.TMUX || advertised === on) return;
		advertised = on;
		return run("tmux", on
			? ["set-option", "-p", "-t", pane, "@apex_native_delivery", String(process.pid)]
			: ["set-option", "-p", "-u", "-t", pane, "@apex_native_delivery"]);
	};

	async function tick() {
		if (ticking) return;
		ticking = true;
		try {
			const now = Date.now();
			// Roles are assigned after opencode starts (init, member registration).
			if (now - identAt >= 5_000) {
				const next = await memberIdent();
				if (next?.member !== ident?.member) seen = "";
				ident = next;
				identAt = now;
				await advertise(!!ident);
			}
			const target = chatSession ?? createdSession;
			// Without a session there is nowhere to inject: leave messages unread.
			if (!ident || !target || !client?.session?.promptAsync) return;
			const file = join(APEX_ROOT, ident.manager, "inbox", `${ident.member}.jsonl`);
			if (retry.length === 0) {
				const m = mtime(file);
				// Also re-read every 30s: a `check` that failed (lock, timeout) leaves
				// messages unread without changing the file again.
				if (m === seen && now - scannedAt < 30_000) return;
				seen = m;
				scannedAt = now;
				for (const line of (await run(APEX, ["check", "--json", ident.member], target)).split("\n")) {
					try {
						const text = JSON.parse(line).text;
						if (typeof text === "string" && text) retry.push(text);
					} catch {}
				}
			}
			// promptAsync queues behind a busy turn rather than interrupting it.
			while (retry.length) {
				// The SDK resolves { error } on an HTTP error instead of throwing.
				const res = await client.session.promptAsync({ path: { id: target }, body: { parts: [{ type: "text", text: retry[0] }] } });
				if (res?.error) throw res.error;
				retry.shift();
			}
		} catch {
			// A refused message stays in `retry` for the next tick.
		} finally {
			ticking = false;
		}
	}

	let timer;
	const stop = () => {
		if (timer) clearInterval(timer);
		timer = undefined;
		if (advertised && pane) {
			advertised = false;
			try {
				execFileSync("tmux", ["set-option", "-p", "-u", "-t", pane, "@apex_native_delivery"], { stdio: "ignore" });
			} catch {}
		}
	};
	if (pane && process.env.TMUX) {
		timer = setInterval(() => void tick(), 1_000);
		timer.unref?.();
		process.once("exit", stop);
		void tick();
	}

	return {
		"shell.env": async (input, output) => {
			if (input?.sessionID) output.env.OPENCODE_SESSION_ID = input.sessionID;
		},
		"chat.message": async (input) => {
			if (input?.sessionID && !subagents.has(input.sessionID)) chatSession = input.sessionID;
			carry(input?.sessionID, await pending("prompt", input?.sessionID));
		},
		"experimental.chat.system.transform": async (input, output) => {
			const id = input?.sessionID;
			if (!id) return; // title generation and other side calls
			carry(id, await pending("poll", id));
			const text = carried.get(id);
			if (!text) return;
			carried.delete(id);
			output.system.push(text);
		},
		"tool.execute.before": async (input) => {
			tmuxStatus("set", input?.sessionID);
		},
		event: async ({ event }) => {
			const props = event?.properties ?? {};
			const sessionId = props.sessionID ?? props.info?.id;
			switch (event?.type) {
				case "server.instance.disposed":
					stop();
					break;
				case "session.created":
					if (props.info?.parentID) subagents.add(sessionId);
					else createdSession = sessionId;
					// A subagent's is no new start: "session-start" would drop a
					// prompt the main conversation has open.
					carry(sessionId, await pending(props.info?.parentID ? "poll" : "session-start", sessionId));
					break;
				case "permission.asked":
					tmuxStatus("notify", sessionId);
					break;
				case "permission.replied":
					tmuxStatus("set", sessionId);
					break;
				case "session.idle":
				case "session.error":
					tmuxStatus("clear", sessionId);
					break;
			}
		},
	};
};
