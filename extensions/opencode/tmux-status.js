/**
 * tmux-delta integration for opencode 2.x — the opencode equivalent of
 * claude-plugin/. See docs/opencode-2.md for what was tried.
 *
 * A TUI plugin, on purpose. All TUIs share one background service, which runs the
 * sessions, and server plugins, with the TMUX_PANE of whichever pane started it. A
 * TUI plugin runs in the TUI's own process, so the pane is its own. Installed by
 * scripts/install-agent-hooks.sh, which links this folder as
 * ~/.config/opencode/plugins/tmux-delta. Its jobs:
 *
 * 1. Status. Drives the session pill and, for an apex member, tells the manager when
 *    this agent is busy, blocked, or idle (agent-tmux-status.sh): `notify` (at once)
 *    for a permission or a question, `set` for a running turn, else `clear` (after a
 *    quiet window). Read from the TUI's state, so a missed event leaves nothing stuck.
 *    A turn that the pane has gone on from, by /new or to another conversation,
 *    counts until it ends.
 *
 * 2. Apex role. When a conversation comes up, and on every message the human sends,
 *    apex-manager-notify.sh relinks this tmux session's apex role to it.
 *
 * 3. Apex delivery, so nothing is typed into this pane and a draft stays. The pane
 *    option @apex_native_delivery, this pid while the plugin runs, tells tmux-apex.sh
 *    so; it is also how `doctor` sees that the plugin has loaded.
 *      manager → pending pings go in as a synthetic message. A running turn gets them
 *                at its next step; @apex_wake_mode says when an idle one is started:
 *                  quiet  never; they come with the next human message
 *                  polite (default) only with an empty input box
 *                  eager  always
 *      member  → its inbox is drained with `tmux-apex.sh check --json` (which owns the
 *                format and marks messages handled) and sent as prompts, queued behind
 *                a running turn.
 *    Every message has an id that a retry repeats, and opencode takes an id only once.
 *
 * 4. TMUX_PANE for the agent's commands. A session has the environment of the TUI
 *    that showed it last, and a subagent's has that of the service. A turn of this
 *    conversation is given the one of this pane, at its start and then every second,
 *    as another TUI may open the conversation meanwhile.
 *
 * Which conversation is this pane's? Every TUI gets the events of every session and
 * can show any of them. A message in the wrong conversation is worse than a late one,
 * so a pane that is not sure has none, and leaves its messages unread (`send` and
 * `doctor` say so):
 *   - One that apex has on record for a pane is that pane's while the pane exists,
 *     also when opencode is not running there.
 *   - Any other is the pane's that claims it in @opencode_session: claimed first and
 *     checked after, and if two have it, it is the lowest pane's. Nothing is reported
 *     for it until then. Checked again every 5 s and before messages are fetched, so a
 *     double claim does not last.
 *   - A pane without one tries the one it shows, once unless it is on record for it.
 *     Otherwise it takes only one that the human sends a message to from here.
 */

import { execFile, execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, readFileSync, realpathSync, statSync } from "node:fs";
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

// A pane as tmux has it. #{@opt} resolves pane, then session, then global.
const FORMAT = ["pane_id", "session_name", "@apex_role", "@apex_session", "@apex_member", "@apex_wake_mode", "@agent_pane",
	"@opencode_session", "@apex_native_delivery"].map((f) => `#{${f}}`).join("\t");
function parse(row) {
	const [pane, session, role, manager, key, wake, agentPane, chat, pid] = row.split("\t");
	let live = false;
	try {
		live = pid > 0 && process.kill(Number(pid), 0);
	} catch {}
	const p = { pane, wake, chat, live };
	if (role === "manager") {
		// Another agent in the manager's session is not the manager.
		if (agentPane && agentPane !== pane) return p;
		return { ...p, manager: session, record: agentPane && join(APEX_ROOT, session, "apex.json"), field: "agent_session" };
	}
	if (!role || !manager) return p;
	const member = `${session}:${pane}`;
	return { ...p, manager, member, record: join(APEX_ROOT, manager, "members", `${key || member}.json`), field: "agent_session_id" };
}
// The conversation that apex has on record for that pane.
function recorded(p) {
	try {
		return JSON.parse(readFileSync(p.record, "utf8"))[p.field];
	} catch {}
}

function setup(ctx) {
	const pane = process.env.TMUX_PANE;
	if (!pane || !process.env.TMUX) return;
	const { session } = ctx.data;

	// Outlives a hot reload: opencode loads the plugin anew when its file changes,
	// such as by an update of tmux-delta, and messages may be on their way.
	//   chat    this pane's conversation
	//   tried   those it has tried to take because it showed them
	//   pill    what was last reported
	//   told    the conversation that apex was last told of, for a member
	//   lost    it gave up its conversation, or that was deleted: what was reported for it is over
	//   left    conversations it went on from while a turn of theirs was running
	//   outbox  messages that apex has marked as delivered and opencode has not taken
	const state = (globalThis[Symbol.for("tmux-delta.opencode")] ??= { chat: undefined, tried: new Set(), pill: undefined, outbox: [] });
	const left = (state.left ??= new Set()); // not there after a reload from an older version
	const { outbox, tried } = state;

	let self = {}; // this pane, and all of them, as of the last look
	let panes = [];
	let lookedAt = 0;
	let seen = "";
	let scannedAt = 0;
	let due = 0; // what there is to fetch
	let typed; // { id, at }: the last input that found text in the input box, and the conversation shown
	let gone; // the same, once a key has found the box empty after it: that text has left it
	let claiming = false; // state.chat is not settled yet
	let hasBox = false;
	let prompted; // the conversation the human has just written to
	let greet; // the point at which apex-manager-notify.sh is to be called
	const sent = new Set(); // ids of the prompts that came from here
	let ticking = true; // until tmux has what is set at the end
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
	// Not after stop(), which has taken it back: a claim may be under way then.
	const publish = async () => stopped || run("tmux", option("@opencode_session", state.chat));
	function mine(id) {
		const lowest = (test) => panes.filter(test).sort((a, b) => a.pane.slice(1) - b.pane.slice(1))[0]?.pane;
		const owner = lowest((p) => recorded(p) === id) ?? lowest((p) => p.live && p.chat === id);
		return !owner || owner === pane;
	}
	async function look() {
		const out = await run("tmux", ["display-message", "-p", "-t", pane, FORMAT, ";", "list-panes", "-a", "-F", FORMAT]);
		if (!out) return false;
		const [me, ...all] = out.split("\n").map(parse);
		if (me.manager !== self.manager || me.member !== self.member) seen = "";
		self = me;
		panes = [me, ...all.filter((p) => p.pane !== pane)];
		lookedAt = Date.now();
		if (state.chat && !mine(state.chat)) lose();
		// One that another pane has taken is that pane's to report.
		for (const id of left) if (!mine(id)) left.delete(id);
		if ((me.chat || undefined) !== state.chat) await publish();
		return true;
	}
	async function claim(id) {
		if (!(await look())) return false;
		tried.add(id);
		if (!mine(id)) return false;
		const before = state.chat;
		claiming = true;
		try {
			state.chat = id;
			await publish();
			// Another pane may have looked just before that, and claims it about now.
			await new Promise((resolve) => setTimeout(resolve, 200));
			if ((await look()) && state.chat === id) {
				if (before && before !== id && running(before)) left.add(before);
				left.delete(id);
				return true;
			}
			state.chat = before;
			await publish();
			return false;
		} finally {
			claiming = false;
		}
	}
	// This pane has no conversation any more.
	function lose() {
		state.chat = undefined;
		state.lost = true;
	}
	// Before apex marks anything as read: is the conversation still this pane's, and is
	// the service there to take a message for it?
	async function ready() {
		if (!(await look()) || !state.chat) return false;
		const id = state.chat;
		try {
			await ctx.client.session.get({ sessionID: id }, { signal: AbortSignal.timeout(5_000) });
		} catch (err) {
			if (err?.name === "SessionNotFoundError" && state.chat === id) lose();
			return false;
		}
		return state.chat === id;
	}
	const withSubagents = (id) => [...new Set([id, ...session.family(id)])];
	const family = () => withSubagents(state.chat);
	const running = (id) => withSubagents(id).some((s) => session.status(s) === "running");
	const busy = () => running(state.chat);

	// Is anything typed into the input box, or into a dialog's? There is no documented
	// way to ask. When it cannot be found that counts as no: a turn started over a
	// draft leaves it alone, and never starting one would leave the manager blind.
	function draft() {
		try {
			const nodes = [ctx.renderer.root];
			while (nodes.length) {
				const node = nodes.pop();
				if (typeof node?.plainText === "string" && "cursorOffset" in node) {
					hasBox = true;
					if (node.visible !== false && node.plainText.trim()) return true;
				}
				nodes.push(...(node?.getChildren?.() ?? []));
			}
		} catch {}
		return false;
	}
	// May pings start a turn, or keep one going, right now?
	const mayWake = () => self.wake !== "quiet" && (busy() || self.wake === "eager" || !draft());

	// Did the human send that message from here? Every TUI hears of it, and opencode does
	// not say. It was if the last input here found text in the box, in that conversation
	// or on the home screen of a new one, and that text has left the box: it is empty now,
	// or a later key found it empty and the human has typed on. Text that was deleted has
	// left the box too, so it counts only briefly: the event came within 1.4 s of Return on
	// a busy machine, and a late message is better than one in the wrong conversation.
	// The hook is not documented: undefined when it is missing, or no box is found.
	const input = () => {
		if (draft()) typed = { id: shown(), at: Date.now() };
		else gone = typed;
		return false;
	};
	function fromHere(id) {
		const text = draft();
		if (!ctx.renderer.prependInputHandler || !hasBox) return undefined;
		const from = text ? gone : typed;
		if (!from || Date.now() - from.at > 2_000) return false;
		if (from.id ? from.id !== id : !(session.get(id)?.time.created >= from.at)) return false;
		if (typed === from) typed = undefined;
		gone = undefined;
		return true;
	}

	// ── pill ──
	function wanted() {
		if (claiming) return;
		// A turn that goes on in a conversation the human went on from is still this pane's.
		for (const id of left) if (!running(id)) left.delete(id);
		const ids = [...(state.chat ? family() : []), ...[...left].flatMap(withSubagents)];
		// With none, what was reported no longer holds.
		if (!ids.length) return state.lost && state.pill ? "clear" : undefined;
		if (state.chat) state.lost = false;
		const asks = (id) => session.permission.list(id)?.length || session.form.list(id)?.length;
		const now = ids.some(asks) ? "notify" : ids.some((id) => session.status(id) === "running") ? "set" : "clear";
		// Idle from the start is nothing to report.
		if (state.pill === undefined && now === "clear") return;
		return now;
	}
	// One at a time, so that two reports cannot overtake each other.
	async function pill() {
		if (painting || stopped) return;
		painting = true;
		try {
			while (!stopped) {
				const next = wanted();
				// A member's report also puts its conversation on record, which has to be the
				// one the human is in, also where the state stays the same.
				const chat = self.member && !claiming ? state.chat : undefined;
				if (next && next !== state.pill) {
					state.pill = next;
					state.told = chat;
					await run(STATUS, [next], state.chat);
				} else if (chat && chat !== state.told) {
					state.told = chat;
					await run(APEX, ["event", "conversation"], chat);
				} else break;
			}
		} catch {
		} finally {
			painting = false;
		}
	}

	// ── delivery ──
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
				if (m.sessionID === state.chat) lose();
				m.sessionID = m.id = undefined;
			}
		}
		// One report per batch: the manager learns it reached the conversation.
		if (last) await run(APEX, ["event", "injected", String(last)], state.chat);
	}

	async function collect() {
		// Re-read state only when its file changed, or every RESCAN_MS.
		const m = mtime(join(APEX_ROOT, self.manager, self.member ? `inbox/${self.member}.jsonl` : "members"));
		if (m !== seen || Date.now() - scannedAt >= RESCAN_MS) {
			seen = m;
			scannedAt = Date.now();
			due = self.member ? 1 : (await run(APEX, ["pending"], state.chat)).split("\n").filter((l) => l.startsWith("[apex] ")).length;
		}
		// `check` and `poll` mark what they print.
		if (!due || !(self.member || busy() || mayWake()) || !(await ready())) return;
		due = 0;
		if (!self.member) return void ping(await run(NOTIFY, ["poll"], state.chat));
		for (const raw of (await run(APEX, ["check", "--json", self.member], state.chat)).split("\n")) {
			try {
				const { text, line } = JSON.parse(raw);
				if (typeof text === "string" && text) outbox.push({ text, line, raw });
			} catch {}
		}
	}

	// A server elsewhere does not get the TUI's environment from the TUI either.
	const remote = process.argv.some((a) => a === "--server" || a.startsWith("--server="));
	// Gives a session's commands the TMUX_PANE of this pane.
	function environ(sessionID) {
		if (remote) return;
		const { OPENCODE_PASSWORD, OPENCODE_SERVER_PASSWORD, ...variables } = process.env;
		ctx.client.session.environment({ sessionID, variables }).catch(() => {});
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
				if (prompted) {
					const id = prompted;
					prompted = undefined;
					if (id === state.chat || (await claim(id))) greet = "prompt";
				} else if (!state.chat && shown() && (!tried.has(shown()) || recorded(self) === shown()) && (await claim(shown())))
					greet = "session-start";
				// A TUI that opens the conversation during a turn gives it its own.
				if (state.chat) for (const id of family()) if (session.status(id) === "running") environ(id);
				void pill();
				if (greet && (await ready())) {
					// What comes with the human's message is part of the answer to it, in every
					// mode and also when that turn has already ended.
					const resume = greet === "prompt" || undefined;
					ping(await run(NOTIFY, [greet], state.chat), resume);
					greet = undefined;
					// Relinking may have given or taken a role.
					lookedAt = 0;
				}
				// Roles are assigned after opencode starts (init, member registration).
				if (Date.now() - lookedAt >= 5_000) await look();
				// While opencode refuses some, the rest is safer where it is: leave them unread.
				if (self.manager && state.chat && !outbox.length) await collect();
				await flush();
			} while (again);
		} catch {
			// The next tick tries again.
		} finally {
			ticking = false;
		}
	}

	const unlisten = ctx.data.listen(({ details: { type, data } }) => {
		try {
			if (type === "session.execution.started" && !claiming && session.root(data.sessionID) === state.chat) environ(data.sessionID);
			// A message from the human. Not one that a subagent was given, that went to a
			// session which is not on screen, or that came from here.
			if (type === "session.inbox.enqueued" && data.item.type === "user"
				&& data.sessionID === shown() && !sent.has(data.inboxID)) {
				const id = data.sessionID;
				const here = id === state.chat || fromHere(id);
				if (here) {
					prompted = id;
					void tick();
				} else if (here === undefined && state.chat) {
					// The human may have gone on in this one, or not: neither is sure now.
					tried.add(id);
					if (running(state.chat)) left.add(state.chat);
					lose();
				}
			}
			if (type === "session.deleted") {
				left.delete(data.sessionID);
				if (data.sessionID === state.chat) lose();
			}
			if (/^(session\.execution|permission|form)\./.test(type)) setTimeout(() => void pill(), 0);
		} catch {}
	});

	ctx.renderer.prependInputHandler?.(input);
	// The conversation first, as a TUI that was killed here may have left one.
	void run("tmux", [...option("@opencode_session", state.chat), ";", ...option("@apex_native_delivery", String(process.pid))]).then(() => {
		ticking = false;
		return tick();
	});
	const timer = setInterval(() => void tick(), 1_000);
	timer.unref?.();

	const stop = () => {
		if (stopped) return;
		stopped = true;
		clearInterval(timer);
		process.off("exit", stop);
		unlisten();
		ctx.renderer.removeInputHandler?.(input);
		try {
			execFileSync("tmux", [...option("@apex_native_delivery"), ";", ...option("@opencode_session")],
				{ stdio: "ignore", timeout: 2_000 });
		} catch {}
	};
	process.once("exit", stop);
	return stop;
}

export default { id: "tmux-delta", setup };
