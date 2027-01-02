/**
 * tmux-delta integration for opencode 2.x — the opencode equivalent of
 * claude-plugin/. See docs/opencode-2.md for what was tried.
 *
 * A TUI plugin, on purpose. opencode 2.x runs sessions, and server plugins, in one
 * background service that all its TUIs share, with the TMUX_PANE of whichever pane
 * started it. A TUI plugin runs in the TUI's own process instead, so the pane is
 * its own, and the router says which session that TUI shows. Events arrive for the
 * sessions of all TUIs, so everything here goes by `chat`: the conversation of this
 * pane, which is the first session it showed or else the last one that was written to
 * while it showed it. Subagent sessions count as part of it. A TUI can show another
 * pane's conversation too, and nothing says in which one a message was typed, so
 * each pane has its own in the pane option @opencode_session, and no other takes it.
 *
 * Installed by scripts/install-agent-hooks.sh, which links this folder as
 * ~/.config/opencode/plugins/tmux-delta (opencode takes TUI plugins only as a
 * folder with a "./tui" export). Its jobs:
 *
 * 1. Status. Drives the session pill and, for an apex member, tells the manager
 *    when this agent is busy, blocked, or idle (agent-tmux-status.sh):
 *      set    → working.   No ping.
 *      notify → blocked on a human, by a permission or a question. Pings the
 *               manager IMMEDIATELY, no debounce.
 *      clear  → idle.      Pings the manager after a quiet window.
 *    It is read from the TUI's own state, so a missed event cannot leave it stuck.
 *
 * 2. Apex role. When a conversation comes up, and on every message the human
 *    sends, apex-manager-notify.sh relinks this tmux session's apex role to it.
 *
 * 3. In-process apex delivery, so nothing is typed into this pane. The pane option
 *    @apex_native_delivery, set to this pid while the plugin runs, tells
 *    tmux-apex.sh so; it is also how `doctor` sees that the plugin has loaded.
 *      manager → pending pings go in as a synthetic message. A running turn gets
 *                them at its next step. An idle one is started for them according
 *                to the tmux option @apex_wake_mode (default polite):
 *                  quiet  never; they come with the next human message
 *                  polite only with an empty input box
 *                  eager  always
 *      member  → a 1s tick drains its inbox with `tmux-apex.sh check --json` (which
 *                owns the format and marks messages handled) and sends each message
 *                as a prompt, queued behind a busy turn.
 *    Neither touches the input box, so a draft stays. Every message has an id that
 *    a retry repeats, and opencode takes an id only once.
 *
 * 4. TMUX_PANE for the agent's commands. A session has the environment of the TUI
 *    that opened it last, which may only have looked at it, and a subagent's has that
 *    of the service. Every turn of this conversation is given the one of this pane.
 */

import { execFile, execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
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
// Re-read state this often even when nothing on disk changed: a `check` that failed
// leaves messages unread without changing the file again, and a stale `attention`
// member is reported on time alone.
const RESCAN_MS = 30_000;

// stdout of a helper, or "" — never throws, never takes long.
function run(file, args, sessionId) {
	const env = sessionId ? { ...process.env, DELTA_AGENT_SESSION_ID: sessionId } : process.env;
	return new Promise((resolve) => {
		const child = execFile(file, args, { env, timeout: 10_000, maxBuffer: Infinity }, (err, stdout) =>
			// What `check` printed before exiting 1 is still unread, and comes again.
			// Ended by a signal (the timeout) it may be marked, so that is taken.
			resolve(args[0] === "check" && err?.code === 1 ? "" : (stdout ?? "").toString().trim()),
		);
		// Nothing to send: close stdin so no hook script waits on it.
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

// Who this pane is in apex: one tmux call. #{@opt} resolves pane, then session, then
// global. Another agent in the manager's session is not the manager.
async function whoami(pane) {
	const out = await run("tmux", [
		"display-message", "-p", "-t", pane,
		"#{session_name}\t#{pane_id}\t#{@apex_role}\t#{@apex_session}\t#{@apex_wake_mode}\t#{@agent_pane}",
	]);
	const [session = "", paneId = "", role = "", manager = "", wake = "", agentPane = ""] = out.split("\t");
	if (role === "manager") return !agentPane || agentPane === paneId ? { role, manager: session, member: "", wake } : undefined;
	if (role && manager) return { role, manager, member: `${session}:${paneId}`, wake };
}

function setup(ctx) {
	const pane = process.env.TMUX_PANE;
	if (!pane || !process.env.TMUX) return;
	const { session } = ctx.data;

	// Outlives a hot reload: opencode loads the plugin anew when its file changes,
	// such as by an update of tmux-delta, and messages may be on their way.
	//   chat    this pane's conversation
	//   pill    what was last reported
	//   outbox  messages that apex has marked as delivered and opencode has not taken
	const state = (globalThis[Symbol.for("tmux-delta.opencode")] ??= { chat: undefined, pill: undefined, outbox: [] });
	const { outbox } = state;

	let ident;
	let identAt = 0;
	let seen = "";
	let scannedAt = 0;
	let waiting = 0;
	let prompted; // the conversation the human has just written to
	const sent = new Set(); // ids of the prompts that came from here
	let ticking = false;
	let again = false;
	let painting = false;
	let stopped = false;

	// Without a value it is unset.
	const option = (name, value) => ["set-option", value === undefined ? "-pu" : "-p", "-t", pane, name, ...(value ? [value] : [])];

	// The conversation on screen, from a subagent's view too. None on the home screen.
	const shown = () => {
		const route = ctx.ui.router.current();
		return route.type === "session" ? session.root(route.sessionID) : undefined;
	};
	// Does another pane have that conversation?
	async function taken(id) {
		const out = await run("tmux", ["list-panes", "-a", "-F", "#{pane_id}\t#{@opencode_session}\t#{@apex_native_delivery}"]);
		return out.split("\n").some((row) => {
			const [other, chat, pid] = row.split("\t");
			if (chat !== id || other === pane) return false;
			try {
				return pid > 0 && process.kill(Number(pid), 0);
			} catch {
				return false;
			}
		});
	}
	const family = () => [...new Set([state.chat, ...session.family(state.chat)])];
	const busy = () => family().some((id) => session.status(id) === "running");

	// Is anything typed into the input box, or into a dialog's? There is no documented
	// way to ask. When it cannot be found that counts as no: a turn started over a
	// draft leaves it alone, and never starting one would leave the manager blind.
	function draft() {
		try {
			const nodes = [ctx.renderer.root];
			while (nodes.length) {
				const node = nodes.pop();
				if (typeof node?.plainText === "string" && "cursorOffset" in node && node.visible !== false && node.plainText.trim())
					return true;
				nodes.push(...(node?.getChildren?.() ?? []));
			}
		} catch {}
		return false;
	}
	// May pings start a turn, or keep one going, right now?
	const mayWake = () => ident?.wake !== "quiet" && (busy() || ident?.wake === "eager" || !draft());

	// ── pill ──
	function wanted() {
		if (!state.chat) return;
		const asks = (id) => session.permission.list(id)?.length || session.form.list(id)?.length;
		const now = family().some(asks) ? "notify" : busy() ? "set" : "clear";
		// Idle from the start is nothing to report.
		if (state.pill === undefined && now === "clear") return;
		return now;
	}
	// One at a time, so that two reports cannot overtake each other.
	async function pill() {
		if (painting || stopped) return;
		painting = true;
		try {
			for (let next = wanted(); next && next !== state.pill && !stopped; next = wanted()) {
				state.pill = next;
				await run(STATUS, [next], state.chat);
			}
		} catch {
		} finally {
			painting = false;
		}
	}

	// ── delivery ──
	// Re-read state only when its file changed, or every RESCAN_MS.
	const changed = (path, now) => {
		const m = mtime(path);
		if (m === seen && now - scannedAt < RESCAN_MS) return false;
		seen = m;
		scannedAt = now;
		return true;
	};
	const ping = (text, resume) => text && outbox.push({ text, resume, ping: true });

	// Hands over what is in the outbox, in order. What opencode does not take stays for
	// the next tick, and goes to the same session under the same id, as it may have it.
	async function flush() {
		let last = 0;
		let m;
		try {
			while (outbox.length && state.chat && !stopped) {
				m = outbox[0];
				m.sessionID ??= state.chat;
				if (m.ping) {
					m.id ??= `msg_${randomUUID().replaceAll("-", "")}`;
					m.resume ??= mayWake();
					await ctx.client.session.synthetic({
						sessionID: m.sessionID, id: m.id, text: m.text, resume: m.resume,
						// Without one the transcript does not show that there was a message.
						description: m.text.split("\n").filter((l) => l.startsWith("[apex] ")).slice(0, 4).join("\n") || "[apex]",
					});
				} else {
					// By line and content, so that a message which `check` hands over a second
					// time does not arrive twice. The session is in it because opencode refuses
					// an id that another session has had.
					m.id = `msg_${createHash("sha256").update(`${m.sessionID}\n${m.raw}`).digest("hex").slice(0, 32)}`;
					sent.add(m.id);
					await ctx.client.session.prompt({ sessionID: m.sessionID, id: m.id, text: m.text, delivery: "queue" });
					last = m.line ?? last;
				}
				// Not shift(): after a hot reload another flush may have been at it too.
				if (outbox.includes(m)) outbox.splice(outbox.indexOf(m), 1);
			}
		} catch (err) {
			// That conversation was deleted: it goes to the one that is here next, under
			// another id, as this one may have been taken before that.
			if (err?.name === "SessionNotFoundError") {
				if (m.sessionID === state.chat) state.chat = undefined;
				m.sessionID = m.id = undefined;
			}
		}
		// One report per batch: the manager learns it reached the conversation.
		if (last) await run(APEX, ["event", "injected", String(last)], state.chat);
	}

	async function managerTick(now) {
		if (changed(join(APEX_ROOT, ident.manager, "members"), now)) {
			const out = await run(APEX, ["pending"], state.chat);
			waiting = out.split("\n").filter((l) => l.startsWith("[apex] ")).length;
		}
		if (!waiting || !(busy() || mayWake())) return;
		waiting = 0;
		ping(await run(NOTIFY, ["poll"], state.chat));
	}

	async function memberTick(now) {
		if (!changed(join(APEX_ROOT, ident.manager, "inbox", `${ident.member}.jsonl`), now)) return;
		for (const raw of (await run(APEX, ["check", "--json", ident.member], state.chat)).split("\n")) {
			try {
				const { text, line } = JSON.parse(raw);
				if (typeof text === "string" && text) outbox.push({ text, line, raw });
			} catch {}
		}
	}

	// `point` is where apex-manager-notify.sh is called from; both relink.
	async function adopt(id, point) {
		if (id !== state.chat) {
			if (await taken(id)) return;
			state.chat = id;
			await run("tmux", option("@opencode_session", id));
		}
		// What comes with the human's message is part of the answer to it, in every mode
		// and also when that turn has already ended.
		ping(await run(NOTIFY, [point], id), point === "prompt" || undefined);
		// Relinking may have given or taken a role.
		identAt = 0;
	}

	async function tick() {
		if (ticking) {
			again = true;
			return;
		}
		ticking = true;
		try {
			do {
				again = false;
				if (stopped) return;
				const now = Date.now();
				if (prompted) {
					const id = prompted;
					prompted = undefined;
					await adopt(id, "prompt");
				} else if (!state.chat && shown()) await adopt(shown(), "session-start");
				void pill();
				// Roles are assigned after opencode starts (init, member registration).
				if (now - identAt >= 5_000) {
					const next = await whoami(pane);
					if (next?.manager !== ident?.manager || next?.member !== ident?.member) seen = "";
					ident = next;
					identAt = now;
				}
				// Without a conversation there is nowhere to put them, and while opencode
				// refuses some, the rest is safer where it is: leave them unread.
				if (ident && state.chat && !outbox.length) await (ident.member ? memberTick(now) : managerTick(now));
				await flush();
			} while (again);
		} catch {
			// The next tick tries again.
		} finally {
			ticking = false;
		}
	}

	// A server elsewhere does not get the TUI's environment from the TUI either.
	const remote = process.argv.some((a) => a === "--server" || a.startsWith("--server="));

	const unlisten = ctx.data.listen(({ details: { type, data } }) => {
		try {
			if (type === "session.execution.started" && !remote && session.root(data.sessionID) === state.chat) {
				const { OPENCODE_PASSWORD, OPENCODE_SERVER_PASSWORD, ...variables } = process.env;
				ctx.client.session.environment({ sessionID: data.sessionID, variables }).catch(() => {});
			}
			// A message from the human. Not one that a subagent was given, that went to a
			// session which is not on screen, or that came from here.
			if (type === "session.inbox.enqueued" && data.item.type === "user"
				&& data.sessionID === shown() && !sent.has(data.inboxID)) {
				prompted = data.sessionID;
				void tick();
			}
			if (type === "session.deleted" && data.sessionID === state.chat) state.chat = undefined;
			if (/^(session\.execution|permission|form)\./.test(type)) setTimeout(() => void pill(), 0);
		} catch {}
	});

	void run("tmux", option("@apex_native_delivery", String(process.pid)));
	if (state.chat) void run("tmux", option("@opencode_session", state.chat));
	const timer = setInterval(() => void tick(), 1_000);
	timer.unref?.();
	void tick();

	const stop = () => {
		if (stopped) return;
		stopped = true;
		clearInterval(timer);
		process.off("exit", stop);
		unlisten();
		try {
			execFileSync("tmux", [...option("@apex_native_delivery"), ";", ...option("@opencode_session")],
				{ stdio: "ignore", timeout: 2_000 });
		} catch {}
	};
	process.once("exit", stop);
	return stop;
}

export default { id: "tmux-delta", setup };
