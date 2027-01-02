#!/usr/bin/env zsh
# Tests for the opencode 2.x plugin (issues #86 and #104):
# extensions/opencode/tmux-status.js, driven by a fake TUI context under node.
#
# The plugin finds its scripts at ../../scripts relative to itself, so it is
# copied into a temp tree next to stub scripts; tmux is a stub on PATH. The
# fake client records every message it takes, and like opencode takes an id only
# once. Pattern: tests/pi-extension.test.sh.
#
# Run: tests/opencode-extension.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
T=$(mktemp -d "${TMPDIR:-/tmp}/opencode-extension-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/extensions" "$T/scripts" "$T/bin"
cp -R "$ROOT/extensions/opencode" "$T/extensions/"

# tmux: a pane's identity from $LOG/ident.<pane>
# ("session<TAB>pane<TAB>role<TAB>manager<TAB>wake<TAB>agent pane"), what the panes
# advertise from $LOG/panes, the rest logged.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	display-message) cat "$LOG/ident.$4" 2>/dev/null ;;
	list-panes) cat "$LOG/panes" 2>/dev/null ;;
	*) print -r -- "$*" >> "$LOG/tmux" ;;
esac
exit 0
STUB
# pending: prints $LOG/pending (unconsumed). check: prints the member's inbox stub and
# empties it, like the real one marks handled.
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/apex"
[[ $1 == pending ]] && cat "$LOG/pending" 2>/dev/null
[[ $1 == check ]] || exit 0
in="$LOG/inbox.$3"
# unsaved: as when the read position cannot be saved after printing.
[[ -e $LOG/unsaved ]] && { cat "$in"; exit 1 }
[[ ! -e $LOG/checkfail ]] || exit 0
# Moved first: what arrives while this prints is for the next call.
mv "$in" "$in.$$" 2>/dev/null && cat "$in.$$"
[[ -e $LOG/signal ]] && kill -TERM $$
exit 0
STUB
print -r -- '#!/bin/sh
echo "$1 $DELTA_AGENT_SESSION_ID" >> "$LOG/pill"' > "$T/scripts/agent-tmux-status.sh"
# Each call consumes what it prints, like the real one.
cat > "$T/scripts/apex-manager-notify.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$1 $DELTA_AGENT_SESSION_ID" >> "$LOG/notify"
if [[ -s $LOG/pending ]]; then
	print "[apex] pending events since you last checked:"; cat "$LOG/pending"; : > "$LOG/pending"
fi
STUB
chmod +x "$T/bin/tmux" "$T/scripts/"*.sh

cat > "$T/run.mjs" <<'JS'
import assert from "node:assert/strict";
import { mkdirSync, rmSync, writeFileSync, readFileSync, appendFileSync } from "node:fs";
import { join } from "node:path";

const T = process.env.T, LOG = process.env.LOG;
// As opencode finds it: a folder whose package.json exports "./tui".
const dir = join(T, "extensions/opencode");
const pkg = JSON.parse(readFileSync(join(dir, "package.json"), "utf8"));
const { default: plugin } = await import(join(dir, pkg.exports["./tui"]));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// Positive outcomes are awaited, not slept for: a loaded CI runner can be slow.
const until = async (pred, ms = 8000) => { for (const end = Date.now() + ms; !pred() && Date.now() < end; ) await sleep(50); };
let pass = 0, fail = 0;
const ok = (name, fn) => { try { fn(); console.log(`  ok   ${name}`); pass++; } catch (e) { console.error(`  FAIL ${name}\n       ${e.message}`); fail++; } };
const read = (f) => { try { return readFileSync(join(LOG, f), "utf8"); } catch { return ""; } };
const count = (f, re) => read(f).match(re)?.length ?? 0;
const root = join(process.env.XDG_CACHE_HOME, "tmux-delta/apex/mgr");
let line = 0;
// One inbox line as `check --json` prints it.
const msg = (text) => JSON.stringify({ at: 1, from: "mgr", text, line: ++line }) + "\n";
// The real inbox changes (what the plugin watches) and the check stub has it to hand over.
const putFor = (member, ...texts) => {
	const l = texts.map(msg).join("");
	appendFileSync(join(LOG, `inbox.${member}`), l);
	appendFileSync(join(root, "inbox", `${member}.jsonl`), l);
};
const put = (...texts) => putFor("w:%5", ...texts);
// A member changed state: pending has something, and so has the folder the manager watches.
const event = (text) => {
	appendFileSync(join(LOG, "pending"), `[apex] ${text}\n`);
	writeFileSync(join(root, "members", `m${++line}.json`), "{}");
};
const MEMBER = "w\t%5\tworker\tmgr\t\t";
const manager = (wake = "") => `mgr\t%5\tmanager\t\t${wake}\t%5`;
const reset = () => {
	for (const d of [LOG, root]) rmSync(d, { recursive: true, force: true });
	for (const d of [LOG, join(root, "inbox"), join(root, "members")]) mkdirSync(d, { recursive: true });
};

// The service that all TUIs share: which ids it has taken, and for which session.
class Service {
	taken = new Map();
	messages = [];
	environments = {};
	failing = [];
	tuis = new Set();
	// Every TUI gets the events of every session.
	emit(type, data) { for (const t of this.tuis) t.receive({ type, data }); }
	accept(kind, req) {
		const failure = this.failing.shift();
		if (failure) throw Object.assign(new Error("refused"), failure);
		const had = this.taken.get(req.id);
		if (had && had !== req.sessionID) throw Object.assign(new Error("conflict"), { name: "ConflictError" });
		if (had) return;
		this.taken.set(req.id, req.sessionID);
		this.messages.push({ kind, ...req });
		this.emit("session.inbox.enqueued", { sessionID: req.sessionID, inboxID: req.id, item: { type: kind } });
	}
}

// start(ident) → a live plugin in the TUI of a pane, showing the home screen.
async function start(ident, { service = new Service(), pane = "%5", keep = false } = {}) {
	if (!keep) {
		if (!service.tuis.size) reset();
		delete globalThis[Symbol.for("tmux-delta.opencode")];
	}
	writeFileSync(join(LOG, `ident.${pane}`), ident);
	process.env.TMUX_PANE = pane;
	const t = { service, route: { type: "home" }, parents: {}, status: {}, permissions: {}, forms: {}, input: "", handlers: new Set() };
	t.receive = (details) => { for (const h of t.handlers) h({ details }); };
	const rootOf = (id) => (t.parents[id] ? rootOf(t.parents[id]) : id);
	const session = {
		root: rootOf,
		family: (id) => [id, ...Object.keys(t.parents).filter((c) => rootOf(c) === id)],
		status: (id) => t.status[id] ?? "idle",
		permission: { list: (id) => t.permissions[id] },
		form: { list: (id) => t.forms[id] },
	};
	const ctx = {
		ui: { router: { current: () => t.route } },
		data: { session, listen: (h) => { t.handlers.add(h); return () => t.handlers.delete(h); } },
		client: { session: {
			prompt: async (req) => service.accept("user", req),
			synthetic: async (req) => service.accept("synthetic", req),
			environment: async (req) => { service.environments[req.sessionID] = req.variables; },
		} },
		renderer: { root: { getChildren: () => [{ getChildren: () => [{ get plainText() { return t.input; }, cursorOffset: 0 }] }] } },
	};
	service.tuis.add(t);
	t.show = (sessionID) => { t.route = { type: "session", sessionID }; };
	// What the human types here, which the service reports to every TUI.
	t.type = (sessionID, text = "hi") => { t.show(sessionID); service.emit("session.inbox.enqueued", { sessionID, inboxID: `msg_h${++line}`, item: { type: "user", payload: { text } } }); };
	t.run = (sessionID) => { t.status[sessionID] = "running"; service.emit("session.execution.started", { sessionID }); };
	t.end = (sessionID) => { t.status[sessionID] = "idle"; service.emit("session.execution.succeeded", { sessionID }); };
	t.sent = () => service.messages.map((m) => [m.sessionID, m.text]);
	const cleanup = plugin.setup(ctx);
	t.stop = () => { cleanup?.(); service.tuis.delete(t); };
	t.reload = () => { cleanup(); process.env.TMUX_PANE = pane; return start(ident, { service, pane, keep: true }); };
	return t;
}
const rescan = async (pred) => {
	const realNow = Date.now;
	Date.now = () => realNow() + 31_000; // the 30s rescan, without waiting for it
	const end = realNow() + 8000;
	while (!pred() && realNow() < end) await sleep(50);
	Date.now = realNow;
};

console.log("format and advertisement");
{
	ok("it is a 2.x plugin: an id and a setup function", () => {
		assert.equal(typeof plugin.id, "string");
		assert.equal(typeof plugin.setup, "function");
	});
	const x = await start(MEMBER);
	await until(() => read("tmux").includes("@apex_native_delivery"));
	ok("a member advertises its pid", () =>
		assert.match(read("tmux"), new RegExp(`set-option -p -t %5 @apex_native_delivery ${process.pid}`)));
	x.stop();
	ok("it is withdrawn when the plugin is unloaded", () =>
		assert.match(read("tmux"), /set-option -pu -t %5 @apex_native_delivery/));
}
{
	// It takes its events itself now, so `watch` must not type them.
	const x = await start(manager());
	await until(() => read("tmux").includes("@apex_native_delivery"));
	ok("a manager advertises too", () =>
		assert.match(read("tmux"), new RegExp(`set-option -p -t %5 @apex_native_delivery ${process.pid}`)));
	x.stop();
}
{
	const { TMUX } = process.env;
	delete process.env.TMUX;
	const x = await start(MEMBER);
	await sleep(300);
	ok("outside tmux it does nothing", () => { assert.equal(x.handlers.size, 0); assert.equal(read("tmux"), ""); });
	process.env.TMUX = TMUX;
}

console.log("injection");
{
	const x = await start(MEMBER);
	put("[apex from:mgr] early");
	await sleep(1500);
	ok("no session shown: nothing is read, so nothing is lost", () => assert.equal(read("apex"), ""));
	x.show("ses_main");
	await until(() => x.sent().length >= 1);
	ok("goes to the session that the pane shows first", () => assert.deepEqual(x.sent(), [["ses_main", "[apex from:mgr] early"]]));
	ok("reads through check --json", () => assert.match(read("apex"), /^check --json w:%5$/m));
	ok("as a prompt, behind a running turn", () => {
		assert.equal(x.service.messages[0].kind, "user");
		assert.equal(x.service.messages[0].delivery, "queue");
	});
	await until(() => read("apex").includes("event injected"));
	ok("the manager is told which line arrived", () => assert.match(read("apex"), new RegExp(`^event injected ${line}$`, "m")));
	ok("its own message is not taken for one of the human's", () => assert.equal(count("notify", /^prompt/gm), 0));

	const starts = () => count("notify", /session-start/g);
	const before = starts();
	assert.ok(before > 0, "the main session's start was not logged");
	x.parents.ses_sub = "ses_main";
	x.service.emit("session.created", { sessionID: "ses_sub", parentID: "ses_main" });
	x.type("ses_user");
	x.service.emit("session.inbox.enqueued", { sessionID: "ses_sub", inboxID: "msg_s", item: { type: "user" } });
	await until(() => read("notify").includes("prompt ses_user"));
	ok("a message from the human relinks to its conversation", () => assert.match(read("notify"), /^prompt ses_user$/m));
	ok("a subagent's session is not reported as a new start", () => assert.equal(starts(), before));
	x.show("ses_other"); // looked at, not written to
	put("[apex from:mgr] one", "[apex from:mgr] two");
	await until(() => x.sent().length >= 3);
	ok("targets the last session with a user message, not a subagent or one that is only shown", () =>
		assert.deepEqual(x.sent().slice(1), [["ses_user", "[apex from:mgr] one"], ["ses_user", "[apex from:mgr] two"]]));
	await sleep(1500);
	ok("an unchanged inbox is not re-read", () => assert.equal(count("apex", /check/g), 2));
	x.service.emit("session.deleted", { sessionID: "ses_user" });
	x.route = { type: "home" };
	const reads = count("apex", /check/g);
	put("[apex from:mgr] for the next one");
	await sleep(1500);
	ok("with its conversation deleted, messages stay unread", () => assert.equal(count("apex", /check/g), reads));
	x.show("ses_next");
	await until(() => x.sent().length >= 4);
	ok("…until there is another", () => assert.deepEqual(x.sent().at(-1), ["ses_next", "[apex from:mgr] for the next one"]));
	x.stop();
}

console.log("check ended by a signal, and a long backlog (issue #144)");
for (const [name, text, signal] of [
	["what a check ended by a signal printed is taken", "[apex from:mgr] cut short", true],
	["a backlog over 1 MiB arrives whole", "[apex from:mgr] " + "x".repeat(2 * 1024 * 1024), false],
]) {
	const x = await start(MEMBER);
	x.show("ses_user");
	if (signal) writeFileSync(join(LOG, "signal"), "");
	put(text);
	await until(() => x.sent().length >= 1);
	ok(name, () => assert.ok(x.sent()[0]?.[1] === text));
	x.stop();
}

console.log("busy agent");
{
	// opencode queues it behind the turn; the plugin must hand it over regardless of
	// whether the agent is working, never wait for idle.
	const x = await start(MEMBER);
	x.show("ses_user");
	x.run("ses_user"); // mid-turn
	put("[apex from:mgr] while busy");
	await until(() => x.sent().length >= 1);
	ok("a message arriving mid-turn is handed over", () => assert.equal(x.sent()[0]?.[1], "[apex from:mgr] while busy"));
	x.stop();
}

console.log("refused injection");
for (const [name, failure] of [["no connection", { name: "ClientError", reason: "Transport" }], ["an HTTP error", { name: "BadRequest" }]]) {
	const x = await start(MEMBER);
	x.show("ses_user");
	x.service.failing.push(failure);
	put("[apex from:mgr] keep me", "[apex from:mgr] me too");
	await until(() => x.sent().length >= 2);
	ok(`${name}: messages that check already marked handled are retried in order, not dropped`, () =>
		assert.deepEqual(x.sent().map((m) => m[1]), ["[apex from:mgr] keep me", "[apex from:mgr] me too"]));
	ok("…and check ran once", () => assert.equal(count("apex", /check/g), 1));
	x.stop();
}
{
	// It arrived, and the answer did not: the retry must not make a second one.
	const x = await start(MEMBER);
	x.show("ses_user");
	const accept = x.service.accept;
	let lost = 1;
	x.service.accept = function (...args) { accept.apply(this, args); if (lost-- > 0) throw new Error("socket closed"); };
	put("[apex from:mgr] once");
	await until(() => lost < 0);
	await sleep(300);
	ok("one that was taken without an answer is not delivered twice", () =>
		assert.deepEqual(x.sent(), [["ses_user", "[apex from:mgr] once"]]));
	x.stop();
}
{
	const x = await start(MEMBER);
	x.show("ses_gone");
	await until(() => read("notify").includes("session-start ses_gone"));
	x.service.failing.push({ name: "SessionNotFoundError" });
	put("[apex from:mgr] move me");
	await until(() => !x.service.failing.length);
	x.show("ses_new");
	await until(() => x.sent().length >= 1);
	ok("one for a session that is gone goes to the next", () => assert.deepEqual(x.sent(), [["ses_new", "[apex from:mgr] move me"]]));
	x.stop();
}

console.log("failed check");
{
	// check fails once (prints nothing, leaves the message unread); the file
	// does not change again, so only the periodic rescan can pick it up.
	const x = await start(MEMBER);
	x.show("ses_user");
	writeFileSync(join(LOG, "checkfail"), "");
	put("[apex from:mgr] unread");
	await until(() => read("apex").includes("check"));
	await sleep(1200);
	ok("nothing is injected while check fails", () => assert.equal(x.sent().length, 0));
	rmSync(join(LOG, "checkfail"));
	await rescan(() => x.sent().length >= 1);
	ok("the rescan re-runs check and delivers it", () => assert.equal(x.sent()[0]?.[1], "[apex from:mgr] unread"));
	x.stop();
}

console.log("check that could not save (issue #134)");
{
	const x = await start(MEMBER);
	x.show("ses_user");
	writeFileSync(join(LOG, "unsaved"), "");
	put("[apex from:mgr] unsaved");
	await until(() => read("apex").includes("check"));
	await sleep(1200);
	ok("what check printed before failing is not injected", () => assert.equal(x.sent().length, 0));
	rmSync(join(LOG, "unsaved"));
	await rescan(() => x.sent().length >= 1);
	ok("…and is injected once it is marked handled", () =>
		assert.deepEqual(x.sent().map((m) => m[1]), ["[apex from:mgr] unsaved"]));
	x.stop();
}

console.log("reloaded by opencode");
{
	let x = await start(MEMBER);
	x.show("ses_user");
	await until(() => read("notify").includes("session-start"));
	const { route } = x;
	x.service.failing.push({ name: "ClientError" }, { name: "ClientError" });
	put("[apex from:mgr] r1", "[apex from:mgr] r2");
	await until(() => x.service.failing.length < 2);
	x = await x.reload();
	x.route = route;
	await until(() => x.sent().length >= 2);
	await sleep(1200);
	ok("what was on its way arrives, once", () =>
		assert.deepEqual(x.sent(), [["ses_user", "[apex from:mgr] r1"], ["ses_user", "[apex from:mgr] r2"]]));
	ok("…and the conversation is not started again", () => assert.equal(count("notify", /session-start/g), 1));
	ok("…and is still this pane's", () =>
		assert.match(read("tmux").split("-pu").at(-1), /@opencode_session ses_user/));
	x.stop();
}

console.log("several TUIs on one service");
{
	const service = new Service();
	const a = await start(MEMBER, { service });
	const b = await start("v\t%6\tworker\tmgr\t\t", { service, pane: "%6" });
	const panes = (a1, b1) => writeFileSync(join(LOG, "panes"), `%5\t${a1}\t${process.pid}\n%6\t${b1}\t${process.pid}\n`);
	a.type("ses_a");
	b.type("ses_b");
	panes("ses_a", "ses_b");
	await until(() => /prompt ses_a/.test(read("notify")) && /prompt ses_b/.test(read("notify")));
	putFor("w:%5", "[apex from:mgr] for a");
	putFor("v:%6", "[apex from:mgr] for b");
	await until(() => service.messages.length >= 2);
	await sleep(1200);
	ok("each pane gets its own messages only", () =>
		assert.deepEqual(a.sent().sort(), [["ses_a", "[apex from:mgr] for a"], ["ses_b", "[apex from:mgr] for b"]]));
	ok("each pane says which conversation it has", () => {
		assert.match(read("tmux"), /set-option -p -t %5 @opencode_session ses_a/);
		assert.match(read("tmux"), /set-option -p -t %6 @opencode_session ses_b/);
	});

	b.show("ses_a"); // b looks at a's conversation, and the human goes on writing in a
	const relinks = count("notify", /prompt ses_a/g);
	a.type("ses_a");
	await until(() => count("notify", /prompt ses_a/g) > relinks);
	putFor("v:%6", "[apex from:mgr] b again");
	await until(() => service.messages.length >= 3);
	ok("showing another pane's conversation does not take it over", () =>
		assert.deepEqual(service.messages.at(-1).sessionID, "ses_b"));

	process.env.WHOSE = "a";
	a.run("ses_a");
	await sleep(100);
	ok("a turn gets the environment of its pane", () => assert.equal(service.environments.ses_a?.WHOSE, "a"));
	a.parents.ses_child = "ses_a";
	process.env.OPENCODE_PASSWORD = "secret";
	a.run("ses_child");
	await sleep(100);
	ok("…and so does a subagent's", () => assert.equal(service.environments.ses_child?.WHOSE, "a"));
	ok("…without opencode's password", () => assert.ok(!("OPENCODE_PASSWORD" in service.environments.ses_child)));
	delete process.env.OPENCODE_PASSWORD;
	a.stop();
	b.stop();
}
{
	// The other pane's TUI is gone, and its options stayed.
	const x = await start(MEMBER);
	writeFileSync(join(LOG, "panes"), `%6\tses_left\t999999999\n%7\tses_left\t\n`);
	x.show("ses_left");
	await until(() => read("notify").includes("session-start ses_left"));
	ok("the conversation of a pane that has gone can be taken", () => assert.match(read("notify"), /session-start ses_left/));
	x.stop();
}

console.log("status");
{
	const x = await start(MEMBER);
	x.show("ses_user");
	await until(() => read("notify").includes("session-start"));
	await sleep(1200);
	ok("a session that is idle from the start reports nothing", () => assert.equal(read("pill"), ""));
	const step = async (name, want, act) => { act(); await until(() => read("pill").trim().split("\n").at(-1) === want); ok(name, () => assert.equal(read("pill").trim().split("\n").at(-1), want)); };
	await step("working", "set ses_user", () => x.run("ses_user"));
	x.parents.ses_sub = "ses_user";
	await step("blocked on a permission, also a subagent's", "notify ses_user", () => { x.permissions.ses_sub = [{ id: "p" }]; x.service.emit("permission.asked", { id: "p", sessionID: "ses_sub" }); });
	await step("answered", "set ses_user", () => { x.permissions.ses_sub = []; x.service.emit("permission.replied", { sessionID: "ses_sub", requestID: "p" }); });
	await step("blocked on a question", "notify ses_user", () => { x.forms.ses_user = [{ id: "f" }]; x.service.emit("form.created", { form: { id: "f", sessionID: "ses_user" } }); });
	await step("answered", "set ses_user", () => { x.forms.ses_user = []; x.service.emit("form.replied", { id: "f", sessionID: "ses_user" }); });
	await step("idle", "clear ses_user", () => x.end("ses_user"));
	const calls = () => read("pill").trim().split("\n").length;
	const before = calls();
	x.status.ses_foreign = "running";
	x.service.emit("session.execution.started", { sessionID: "ses_foreign" });
	await sleep(1200);
	ok("another TUI's session does not count, and nothing is said twice", () => assert.equal(calls(), before));
	await step("an event that was missed is made up for", "set ses_user", () => { x.status.ses_user = "running"; });
	x.stop();
}

console.log("manager");
const ping = (t) => t.service.messages.find((m) => m.kind === "synthetic");
async function managing(wake, { input = "", running = false } = {}) {
	const x = await start(manager(wake));
	x.show("ses_m");
	await until(() => read("notify").includes("session-start"));
	x.input = input;
	if (running) x.run("ses_m");
	event("session=w:%6 status=idle");
	return x;
}
{
	const x = await managing("");
	await until(() => ping(x));
	ok("an idle manager starts a turn for an event", () => {
		assert.equal(ping(x)?.sessionID, "ses_m");
		assert.match(ping(x).text, /session=w:%6 status=idle/);
		assert.equal(ping(x).resume, true);
	});
	ok("…which the transcript shows", () => assert.match(ping(x).description, /session=w:%6 status=idle/));
	await sleep(1500);
	ok("…once", () => assert.equal(x.service.messages.length, 1));
	ok("…and nothing is typed", () => assert.doesNotMatch(read("tmux"), /send-keys|paste-buffer/));
	x.stop();
}
{
	const x = await managing("polite", { input: "half a thought" });
	await until(() => read("apex").includes("pending"));
	await sleep(1500);
	ok("polite waits while there is a draft, and leaves the events pending", () => {
		assert.equal(x.service.messages.length, 0);
		assert.match(read("pending"), /status=idle/);
	});
	x.input = "";
	await until(() => ping(x));
	ok("…and goes on when it is gone", () => assert.equal(ping(x)?.resume, true));
	x.stop();
}
{
	const x = await managing("eager", { input: "half a thought" });
	await until(() => ping(x));
	ok("eager starts a turn over a draft, which stays", () => {
		assert.equal(ping(x)?.resume, true);
		assert.equal(x.input, "half a thought");
	});
	x.stop();
}
{
	const x = await managing("quiet");
	await until(() => read("apex").includes("pending"));
	await sleep(1500);
	ok("quiet never starts a turn", () => assert.equal(x.service.messages.length, 0));
	x.type("ses_m");
	await until(() => ping(x));
	ok("…and the events come with the next message of the human", () => {
		assert.match(ping(x)?.text, /status=idle/);
		assert.equal(ping(x).resume, true);
	});
	x.stop();
}
{
	const x = await managing("quiet", { running: true });
	await until(() => ping(x));
	ok("a running turn gets the events in every mode, and quiet does not prolong it", () => assert.equal(ping(x)?.resume, false));
	x.stop();
}
{
	const x = await start(manager());
	x.show("ses_m");
	await until(() => read("notify").includes("session-start"));
	x.service.failing.push({ name: "ClientError" }, { name: "ClientError" });
	event("session=w:%6 status=attention");
	await until(() => ping(x));
	await sleep(1200);
	ok("events that were refused are kept, and arrive once", () => {
		assert.equal(x.service.messages.length, 1);
		assert.match(ping(x).text, /status=attention/);
	});
	x.stop();
}
{
	// Taken, but the answer got lost, and then the conversation was deleted.
	const x = await start(manager());
	x.show("ses_m");
	await until(() => read("notify").includes("session-start"));
	const accept = x.service.accept;
	let calls = 0;
	x.service.accept = function (kind, req) {
		calls++;
		if (calls === 1) accept.call(this, kind, req);
		if (calls === 1) throw new Error("socket closed");
		if (req.sessionID === "ses_m") throw Object.assign(new Error("gone"), { name: "SessionNotFoundError" });
		accept.call(this, kind, req);
	};
	event("session=w:%6 status=idle");
	await until(() => calls >= 2);
	x.show("ses_next");
	await until(() => x.service.messages.length >= 2);
	ok("events for a conversation that is gone go to the next", () => assert.equal(x.service.messages[1]?.sessionID, "ses_next"));
	x.stop();
}
{
	// Another agent in the manager's session.
	const x = await start("mgr\t%5\tmanager\t\t\t%1");
	x.show("ses_m");
	await until(() => read("notify").includes("session-start"));
	event("session=w:%6 status=idle");
	await sleep(1500);
	ok("another pane in the manager's session gets no events", () => assert.equal(x.service.messages.length, 0));
	x.stop();
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS

export T LOG="$T/log" XDG_CACHE_HOME="$T/cache" TMUX=fake TMUX_PANE=%5
export PATH="$T/bin:$PATH"
node "$T/run.mjs"
