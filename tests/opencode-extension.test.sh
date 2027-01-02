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

# tmux: what it has for a pane is in $LOG/panes/<pane>/<name>, one file for each, and a
# format is filled in from those. Settings are logged too. With $LOG/slow it answers
# late, with what was so before.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
setopt extendedglob
fill() {
	local out=$2 name
	while [[ $out == (#b)*'#{'([^\}]##)'}'* ]]; do
		name=$match[1]; out=${out/"#{$name}"/"$(cat $LOG/panes/$1/$name 2>/dev/null)"}
	done
	print -r -- "$out"
}
local -a cmd=()
out=$(for a in "$@" ";"; do
	[[ $a == ";" ]] || { cmd+=("$a"); continue }
	case $cmd[1] in
		display-message) fill $cmd[4] $cmd[5] ;;
		list-panes) for p in $LOG/panes/*(N:t); do fill $p $cmd[4]; done ;;
		*)
			print -r -- "$cmd" >> $LOG/tmux
			f=$LOG/panes/$cmd[4]/$cmd[5]
			[[ $cmd[2] == -pu ]] && rm -f $f || print -rn -- "$cmd[6]" > $f ;;
	esac
	cmd=()
done)
[[ -e $LOG/slow && $1 == display-message ]] && sleep 0.5
print -r -- "$out"
STUB
# pending: prints $LOG/pending (unconsumed). check: prints the member's inbox stub and
# empties it, like the real one marks handled.
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/apex"
# As the real one: an event puts the conversation it is about on the member's record.
rec="$XDG_CACHE_HOME/tmux-delta/apex/mgr/members/w:%5.json"
if [[ $1 == event && -e $rec ]]; then
	[[ $2 != conversation ]] || print -r -- "$DELTA_AGENT_SESSION_ID" >> "$LOG/told"
	print -r -- "{\"agent_session_id\":\"$DELTA_AGENT_SESSION_ID\"}" > "$rec"
fi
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
// Who a pane is: session, role, manager, wake mode, and the agent pane of the session.
const MEMBER = ["w", "worker", "mgr"];
const manager = (wake = "") => ["mgr", "manager", "", wake, "%5"];
const paneFile = (pane, name) => join(LOG, "panes", pane, name);
const setPane = (pane, options) => {
	mkdirSync(join(LOG, "panes", pane), { recursive: true });
	for (const [name, value] of Object.entries({ pane_id: pane, ...options })) writeFileSync(paneFile(pane, name), String(value ?? ""));
};
const chatOf = (pane) => { try { return readFileSync(paneFile(pane, "@opencode_session"), "utf8"); } catch { return ""; } };
// What apex has on record for a member, or for the manager.
const record = (file, data) => writeFileSync(join(root, file), JSON.stringify(data));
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
	away = false;
	gone = new Set();
	created = {};
	tuis = new Set();
	// Every TUI gets the events of every session.
	emit(type, data) { for (const t of this.tuis) t.receive({ type, data }); }
	get(sessionID) {
		if (this.away) throw Object.assign(new Error("away"), { name: "ClientError", reason: "Transport" });
		if (this.gone.has(sessionID)) throw Object.assign(new Error("gone"), { name: "SessionNotFoundError" });
		return { id: sessionID };
	}
	accept(kind, req) {
		this.get(req.sessionID);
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
// `options` is what tmux has for the pane already. With `hook: false` the input hook is
// missing, which is not a documented one.
async function start(ident, { service = new Service(), pane = "%5", keep = false, fresh = !service.tuis.size, options = {}, hook = true } = {}) {
	if (!keep) {
		if (fresh) reset();
		delete globalThis[Symbol.for("tmux-delta.opencode")];
		const [session_name, role, manages, wake, agent] = ident;
		setPane(pane, { session_name, "@apex_role": role, "@apex_session": manages, "@apex_wake_mode": wake, "@agent_pane": agent, ...options });
	}
	process.env.TMUX_PANE = pane;
	const t = { service, route: { type: "home" }, parents: {}, status: {}, permissions: {}, forms: {}, input: "", handlers: new Set() };
	t.receive = (details) => { for (const h of t.handlers) h({ details }); };
	const rootOf = (id) => (t.parents[id] ? rootOf(t.parents[id]) : id);
	const session = {
		root: rootOf,
		get: (id) => ({ id, time: { created: service.created[id] ?? 1 } }),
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
			get: async ({ sessionID }) => service.get(sessionID),
			environment: async (req) => { service.environments[req.sessionID] = req.variables; },
		} },
		renderer: { root: { getChildren: () => [{ getChildren: () => [{ get plainText() { return t.input; }, cursorOffset: 0 }] }] } },
	};
	const keys = new Set();
	if (hook) Object.assign(ctx.renderer, { prependInputHandler: (h) => keys.add(h), removeInputHandler: (h) => keys.delete(h) });
	service.tuis.add(t);
	t.show = (sessionID) => { t.route = { type: "session", sessionID }; };
	// What the human types here, which the service reports to every TUI. The handlers get
	// the input before the box does.
	t.key = (k) => { for (const h of keys) assert.equal(h(k), false); };
	t.type = (sessionID, text = "hi") => {
		t.show(sessionID);
		t.input = text;
		t.key("\r");
		t.input = "";
		service.emit("session.inbox.enqueued", { sessionID, inboxID: `msg_h${++line}`, item: { type: "user", payload: { text } } });
	};
	t.run = (sessionID) => { t.status[sessionID] = "running"; service.emit("session.execution.started", { sessionID }); };
	t.end = (sessionID) => { t.status[sessionID] = "idle"; service.emit("session.execution.succeeded", { sessionID }); };
	t.sent = () => service.messages.map((m) => [m.sessionID, m.text]);
	const cleanup = plugin.setup(ctx);
	t.stop = () => { cleanup?.(); service.tuis.delete(t); };
	// As after a kill -9: it does nothing more, and what it told tmux stays.
	t.kill = () => {
		const had = chatOf(pane);
		t.stop();
		setPane(pane, { "@opencode_session": had, "@apex_native_delivery": 999999999 });
	};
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
const OTHER = ["v", "worker", "mgr"];
{
	const service = new Service();
	const a = await start(MEMBER, { service });
	const b = await start(OTHER, { service, pane: "%6" });
	a.type("ses_a");
	b.type("ses_b");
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
	setPane("%6", { "@opencode_session": "ses_left", "@apex_native_delivery": 999999999 });
	setPane("%7", { "@opencode_session": "ses_left" });
	x.show("ses_left");
	await until(() => read("notify").includes("session-start ses_left"));
	ok("the conversation of a pane that has gone can be taken", () => assert.match(read("notify"), /session-start ses_left/));
	x.stop();
}

console.log("whose conversation it is");
const settled = () => sleep(1500); // longer than a claim, and than a tick
{
	// Both hear of the message, and look, before either has claimed the conversation.
	const service = new Service();
	const a = await start(MEMBER, { service });
	const b = await start(OTHER, { service, pane: "%6" });
	a.type("ses_a");
	b.type("ses_b");
	await until(() => chatOf("%5") === "ses_a" && chatOf("%6") === "ses_b");
	await settled();
	// The lower pane only looks on, so that it would win if it claimed it too.
	writeFileSync(join(LOG, "slow"), "");
	a.show("ses_c");
	b.type("ses_c");
	await until(() => /prompt ses_c/.test(read("notify")));
	rmSync(join(LOG, "slow"));
	await settled();
	ok("a message goes by the pane it was typed in, not by who shows the conversation", () =>
		assert.deepEqual([chatOf("%5"), chatOf("%6")], ["ses_a", "ses_c"]));
	ok("…and only that one relinks", () => assert.equal(count("notify", /ses_c/g), 1));
	putFor("w:%5", "[apex from:mgr] to a");
	putFor("v:%6", "[apex from:mgr] to b");
	await until(() => service.messages.length >= 2);
	ok("…so each still gets its own", () =>
		assert.deepEqual(a.sent().sort(), [["ses_a", "[apex from:mgr] to a"], ["ses_c", "[apex from:mgr] to b"]]));

	a.show("ses_e");
	a.input = "half a thought";
	a.key("x");
	writeFileSync(join(LOG, "slow"), "");
	b.type("ses_e");
	await until(() => /prompt ses_e/.test(read("notify")));
	rmSync(join(LOG, "slow"));
	await settled();
	ok("a draft there does not count as typed", () =>
		assert.deepEqual([chatOf("%5"), chatOf("%6")], ["ses_a", "ses_e"]));

	// Written to from both, at the same moment.
	writeFileSync(join(LOG, "slow"), "");
	a.show("ses_d");
	b.type("ses_d");
	a.type("ses_d");
	await until(() => /prompt ses_d/.test(read("notify")));
	rmSync(join(LOG, "slow"));
	await settled();
	ok("of two that write in one at the same moment, the other goes back to its own", () =>
		assert.deepEqual([chatOf("%5"), chatOf("%6")], ["ses_d", "ses_e"]));
	a.stop();
	b.stop();
}
{
	// The same one opened in two panes at the same moment.
	const service = new Service();
	const b = await start(OTHER, { service, pane: "%6" });
	const a = await start(MEMBER, { service });
	writeFileSync(join(LOG, "slow"), "");
	b.show("ses_same");
	a.show("ses_same");
	await until(() => chatOf("%5") === "ses_same" && /session-start/.test(read("notify")));
	rmSync(join(LOG, "slow"));
	await settled();
	ok("of two that claim one at the same moment, the lowest pane has it", () =>
		assert.deepEqual([chatOf("%5"), chatOf("%6")], ["ses_same", ""]));
	ok("…and the other never relinked to it", () => assert.equal(count("notify", /session-start ses_same/g), 1));
	putFor("v:%6", "[apex from:mgr] to b");
	await settled();
	ok("…which leaves its messages unread", () => { assert.equal(service.messages.length, 0); assert.doesNotMatch(read("apex"), /check --json v:%6/); });

	// However it came about, two do not keep one for long.
	setPane("%6", { "@opencode_session": "ses_same" });
	await until(() => !chatOf("%6"), 12_000);
	ok("a claim that is not its own is taken back", () => assert.equal(chatOf("%6"), ""));
	a.stop();
	b.stop();
}
{
	// The member's TUI restarts while another pane, a lower one, looks on.
	const service = new Service();
	const watching = await start(["x", "", ""], { service, pane: "%4" });
	let a = await start(MEMBER, { service });
	record("members/w:%5.json", { agent_session_id: "ses_a" });
	a.show("ses_a");
	await until(() => chatOf("%5") === "ses_a");
	watching.show("ses_a");
	await settled();
	a.stop();
	await settled();
	watching.type("ses_a");
	await settled();
	ok("a conversation that is on record for a pane is not taken while that one restarts", () => assert.equal(chatOf("%4"), ""));
	a = await start(MEMBER, { service });
	a.show("ses_a");
	putFor("w:%5", "[apex from:mgr] after the restart");
	await until(() => service.messages.length);
	ok("…which has it again afterwards", () => {
		assert.equal(chatOf("%5"), "ses_a");
		assert.deepEqual(a.sent(), [["ses_a", "[apex from:mgr] after the restart"]]);
	});
	a.stop();
	watching.stop();
}
{
	// The same for a manager, and for one that had it before it was on record.
	const service = new Service();
	const watching = await start(["x", "", ""], { service, pane: "%4" });
	watching.show("ses_m");
	await until(() => chatOf("%4") === "ses_m");
	setPane("%5", { session_name: "mgr", "@apex_role": "manager", "@agent_pane": "%5" });
	record("apex.json", { agent_session: "ses_m" });
	const m = await start(manager(), { service });
	m.show("ses_m");
	await until(() => chatOf("%5") === "ses_m" && !chatOf("%4"), 12_000);
	ok("the manager on record has its conversation", () => assert.deepEqual([chatOf("%4"), chatOf("%5")], ["", "ses_m"]));
	m.stop();
	await settled();
	ok("…and nobody else, when it is gone", () => assert.equal(chatOf("%4"), ""));
	// `init` in the other pane of that session.
	setPane("%4", { session_name: "mgr", "@apex_role": "manager", "@agent_pane": "%4" });
	setPane("%5", { "@agent_pane": "%4" });
	await until(() => chatOf("%4"), 12_000);
	ok("…until it is on record for that one, which has shown it before", () => assert.equal(chatOf("%4"), "ses_m"));
	watching.stop();
}
{
	// Neither is on record: one that only looks on does not step in later.
	const service = new Service();
	const a = await start(MEMBER, { service });
	const b = await start(OTHER, { service, pane: "%6" });
	a.show("ses_a");
	await until(() => chatOf("%5") === "ses_a");
	b.show("ses_a");
	await settled();
	a.stop();
	await settled();
	ok("a conversation that is only shown is tried once", () => assert.equal(chatOf("%6"), ""));
	b.type("ses_a");
	await until(() => chatOf("%6"));
	ok("…and is taken by writing to it", () => assert.equal(chatOf("%6"), "ses_a"));
	b.stop();
}
{
	// Typed on the home screen, so there is no conversation yet.
	const service = new Service();
	const x = await start(MEMBER, { service });
	x.type("ses_old");
	await until(() => chatOf("%5") === "ses_old");
	const home = async (id, created) => {
		x.route = { type: "home" };
		x.input = "hi";
		x.key("\r");
		x.input = "";
		service.created[id] = created();
		x.show(id);
		service.emit("session.inbox.enqueued", { sessionID: id, inboxID: `msg_h${++line}`, item: { type: "user" } });
		await settled();
	};
	await home("ses_before", () => Date.now() - 5_000);
	ok("one that was there before is not the one typed on the home screen", () => assert.equal(chatOf("%5"), "ses_old"));
	await home("ses_new", () => Date.now());
	ok("a new one is", () => assert.equal(chatOf("%5"), "ses_new"));
	// The box is empty after Return, and has text again when opencode reports the message.
	x.route = { type: "home" };
	x.input = "hi";
	x.key("\r");
	x.input = "";
	x.key("o");
	x.input = "o";
	x.key("n");
	x.input = "on";
	service.created.ses_typed_on = Date.now();
	x.show("ses_typed_on");
	service.emit("session.inbox.enqueued", { sessionID: "ses_typed_on", inboxID: `msg_h${++line}`, item: { type: "user" } });
	await until(() => chatOf("%5") === "ses_typed_on");
	ok("also when the human has typed on by then", () => assert.equal(chatOf("%5"), "ses_typed_on"));
	x.stop();
}
{
	// A later opencode without the hook.
	const x = await start(MEMBER, { hook: false });
	x.type("ses_one");
	await until(() => chatOf("%5") === "ses_one");
	x.type("ses_one");
	await until(() => count("notify", /prompt ses_one/g));
	ok("without the input hook, the first one shown is still this pane's", () => assert.match(read("notify"), /prompt ses_one/));
	x.type("ses_two");
	await until(() => !chatOf("%5"), 12_000);
	const reads = count("apex", /check/g);
	put("[apex from:mgr] where to?");
	await settled();
	ok("…and when the human may have gone on in another, it has none", () => {
		assert.equal(chatOf("%5"), "");
		assert.equal(x.service.messages.length, 0);
		assert.equal(count("apex", /check/g), reads);
	});
	x.stop();
}
{
	// kill -9, and then a new one there, which shows the home screen.
	const service = new Service();
	let x = await start(MEMBER, { service });
	x.show("ses_x");
	await until(() => chatOf("%5") === "ses_x");
	const y = await start(OTHER, { service, pane: "%6" });
	x.kill();
	const { length } = read("tmux");
	x = await start(MEMBER, { service, options: { "@opencode_session": "ses_x", "@apex_native_delivery": 999999999 } });
	await until(() => readFileSync(paneFile("%5", "@apex_native_delivery"), "utf8") === String(process.pid));
	ok("the claim of a killed TUI goes before the next one there says that it runs", () =>
		assert.match(read("tmux").slice(length).replace(/.* -t %6 .*\n/g, ""), /^set-option -pu -t %5 @opencode_session\nset-option -p -t %5 @apex_native_delivery/));
	y.show("ses_x");
	await until(() => chatOf("%6") === "ses_x");
	ok("…so another pane can have that conversation", () => assert.equal(chatOf("%6"), "ses_x"));
	x.stop();
	y.stop();
}

console.log("the service is away");
{
	const service = new Service();
	let x = await start(MEMBER, { service });
	x.show("ses_user");
	await until(() => read("notify").includes("session-start"));
	await settled();
	const checks = count("apex", /check/g);
	service.away = true;
	put("[apex from:mgr] while away");
	await settled();
	ok("nothing is marked as read meanwhile", () => assert.equal(count("apex", /check/g), checks));
	x.stop();
	service.away = false;
	x = await start(MEMBER, { service, fresh: false });
	x.show("ses_user");
	await until(() => service.messages.length);
	ok("…so a TUI that is closed then loses nothing", () => assert.deepEqual(x.sent(), [["ses_user", "[apex from:mgr] while away"]]));

	service.gone.add("ses_user");
	const before = count("apex", /check/g);
	put("[apex from:mgr] for the next");
	await until(() => !chatOf("%5"), 12_000);
	ok("a conversation that was deleted is noticed before that, too", () => {
		assert.equal(chatOf("%5"), "");
		assert.equal(count("apex", /check/g), before);
	});
	x.stop();
}
{
	const x = await start(manager());
	x.show("ses_m");
	await until(() => read("notify").includes("session-start"));
	x.service.away = true;
	event("session=w:%6 status=idle");
	await until(() => read("apex").includes("pending"));
	await settled();
	ok("a manager's events stay pending", () => { assert.match(read("pending"), /status=idle/); assert.equal(count("notify", /poll/g), 0); });
	x.service.away = false;
	await until(() => x.service.messages.length);
	ok("…and arrive once it is back", () => assert.match(x.service.messages[0]?.text, /status=idle/));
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

console.log("left behind by a turn (issue #168)");
const reports = () => read("pill").trim().split("\n").filter(Boolean);
{
	// Another TUI opens the conversation during a turn, and so sends its environment.
	const x = await start(MEMBER);
	x.show("ses_user");
	await until(() => chatOf("%5") === "ses_user");
	process.env.WHOSE = "this";
	x.parents.ses_sub = "ses_user";
	x.run("ses_user");
	x.status.ses_sub = "running";
	x.service.environments.ses_user = x.service.environments.ses_sub = { WHOSE: "the other" };
	const back = () => ["ses_user", "ses_sub"].map((id) => x.service.environments[id]?.WHOSE);
	await until(() => back().every((w) => w === "this"));
	ok("a running turn gets this pane's environment back, and so does a subagent's", () => assert.deepEqual(back(), ["this", "this"]));
	x.end("ses_user");
	x.status.ses_sub = "idle";
	await sleep(1200);
	x.service.environments.ses_user = { WHOSE: "the other" };
	await sleep(1500);
	ok("…and is left alone between turns", () => assert.equal(x.service.environments.ses_user.WHOSE, "the other"));
	x.stop();
}
{
	const x = await start(MEMBER);
	x.show("ses_user");
	await until(() => chatOf("%5") === "ses_user");
	x.run("ses_user");
	await until(() => reports().length);
	x.route = { type: "home" };
	x.service.emit("session.deleted", { sessionID: "ses_user" });
	await until(() => reports().at(-1)?.startsWith("clear"));
	ok("deleting the conversation during a turn clears the pill", () => assert.match(reports().at(-1), /^clear/));
	await sleep(1500);
	ok("…once", () => assert.equal(reports().length, 2));
	x.stop();
}
{
	// Another pane turns out to have it, as when both claimed it and it was settled late.
	const x = await start(MEMBER);
	x.show("ses_user");
	await until(() => chatOf("%5") === "ses_user");
	x.run("ses_user");
	await until(() => reports().length);
	setPane("%4", { session_name: "v", "@apex_role": "worker", "@apex_session": "mgr" });
	record("members/v:%4.json", { agent_session_id: "ses_user" });
	await until(() => reports().at(-1)?.startsWith("clear"), 12_000);
	ok("so does losing it to another pane", () => assert.match(reports().at(-1), /^clear/));
	x.stop();
}
{
	// A turn starts while the claim is not settled yet.
	const x = await start(MEMBER);
	await sleep(300);
	writeFileSync(join(LOG, "slow"), "");
	x.show("ses_user");
	await until(() => chatOf("%5") === "ses_user");
	x.run("ses_user");
	await sleep(100);
	ok("nothing is reported for a conversation that is still being claimed", () =>
		assert.deepEqual([reports(), Object.keys(x.service.environments)], [[], []]));
	rmSync(join(LOG, "slow"));
	await until(() => reports().length && x.service.environments.ses_user);
	ok("…and it is once it is this pane's", () => {
		assert.deepEqual(reports(), ["set ses_user"]);
		assert.ok(x.service.environments.ses_user);
	});
	await settled(); // a tick that is under way goes on after stop()
	x.stop();
}

// A message that another pane sent to `sessionID`, reported `ms` from now.
const elsewhere = (service, sessionID, ms) => {
	const realNow = Date.now;
	Date.now = () => realNow() + ms;
	service.emit("session.inbox.enqueued", { sessionID, inboxID: `msg_h${++line}`, item: { type: "user" } });
	Date.now = realNow;
};
for (const [name, keys] of [
	// What is in the box when a key gets there, and the key.
	["deleted text and then a draft", [["", "a"], ["a", "\x7f"], ["", "x"], ["x"]]],
	["a slash command and then a draft", [["/models", "\r"], ["", "\x1b"], ["", "d"], ["d"]]],
	["deleted text and an empty box", [["", "a"], ["a", "\x7f"], [""]]],
]) {
	// The pane has a conversation of its own, and shows one that nobody has.
	const x = await start(MEMBER);
	x.show("ses_own");
	await until(() => chatOf("%5") === "ses_own");
	x.show("ses_shared");
	await settled();
	for (const [box, key] of keys) { x.input = box; if (key) x.key(key); }
	elsewhere(x.service, "ses_shared", 3_000);
	await settled();
	ok(`${name}: a message from another pane takes nothing`, () => assert.equal(chatOf("%5"), "ses_own"));
	x.stop();
}
{
	// The event about a message from here can be late on a busy machine.
	const x = await start(MEMBER);
	x.show("ses_own");
	await until(() => chatOf("%5") === "ses_own");
	x.show("ses_shared");
	await settled();
	x.input = "hi";
	x.key("\r");
	x.input = "";
	elsewhere(x.service, "ses_shared", 1_500);
	await until(() => chatOf("%5") === "ses_shared");
	ok("one from here that is reported 1.5 s after Return still counts", () => assert.equal(chatOf("%5"), "ses_shared"));
	x.stop();
}
// Noticed without an event about the deletion, during a turn.
for (const [name, delete_] of [
	["before messages are fetched", (x) => x.service.gone.add("ses_user")],
	["when a message is refused", (x) => x.service.failing.push({ name: "SessionNotFoundError" })],
]) {
	const x = await start(MEMBER);
	x.show("ses_user");
	await until(() => chatOf("%5") === "ses_user");
	x.run("ses_user");
	await until(() => reports().length);
	delete_(x);
	x.route = { type: "home" };
	put("[apex from:mgr] to the deleted one");
	await until(() => reports().at(-1)?.startsWith("clear"));
	ok(`a deletion noticed ${name} clears the pill too`, () => assert.match(reports().at(-1), /^clear/));
	await settled();
	x.stop();
}

console.log("gone on from a running turn (issue #190)");
const last = () => reports().at(-1);
// A pane whose turn in ses_a runs, and that the human has gone on from to ses_b.
async function movedOn({ hook = true, service } = {}) {
	const x = await start(MEMBER, { hook, service });
	record("members/w:%5.json", { agent_session_id: "ses_a" });
	x.show("ses_a");
	await until(() => chatOf("%5") === "ses_a");
	x.run("ses_a");
	await until(() => reports().length);
	x.route = { type: "home" }; // /new
	x.type("ses_b");
	await until(() => chatOf("%5") === (hook ? "ses_b" : ""));
	// The claim is published before it is settled.
	if (hook) await until(() => count("notify", /prompt ses_b/g));
	return x;
}
{
	const x = await movedOn();
	x.run("ses_b");
	await settled();
	x.end("ses_b");
	await settled();
	ok("the pane is not idle while the turn it left goes on", () => assert.match(last(), /^set/));
	x.parents.ses_sub = "ses_a";
	x.status.ses_sub = "running";
	x.permissions.ses_sub = [{ id: "p" }];
	x.service.emit("permission.asked", { id: "p", sessionID: "ses_sub" });
	await until(() => last().startsWith("notify"));
	ok("…and is blocked when that one is", () => assert.match(last(), /^notify/));
	x.permissions.ses_sub = [];
	x.status.ses_sub = "idle";
	x.end("ses_a");
	await until(() => last().startsWith("clear"));
	ok("…and is idle once it has ended", () => assert.equal(last(), "clear ses_b"));
	x.stop();
}
{
	const x = await movedOn();
	await settled();
	ok("the new conversation being idle changes nothing", () => assert.match(last(), /^set/));
	x.service.emit("session.deleted", { sessionID: "ses_a" });
	await until(() => last().startsWith("clear"));
	ok("…and deleting the left one ends it", () => assert.match(last(), /^clear/));
	x.stop();
}
{
	const x = await movedOn();
	x.run("ses_b");
	x.route = { type: "home" };
	x.service.emit("session.deleted", { sessionID: "ses_b" });
	await settled();
	ok("deleting the new one does not end the left one", () => assert.match(last(), /^set/));
	x.end("ses_a");
	await until(() => last().startsWith("clear"));
	ok("…until that has ended", () => assert.match(last(), /^clear/));
	x.stop();
}
{
	const service = new Service();
	const x = await movedOn({ service });
	await settled();
	await settled();
	const onRecord = () => JSON.parse(readFileSync(join(root, "members/w:%5.json"), "utf8")).agent_session_id;
	ok("the record names the conversation the human is in, while the left one runs", () => {
		assert.equal(onRecord(), "ses_b");
		assert.match(last(), /^set/);
	});
	ok("…which apex is told once, and not as another report", () => {
		assert.equal(read("told"), "ses_b\n");
		assert.equal(reports().length, 1);
	});
	const other = await start(OTHER, { service, pane: "%6" });
	other.status.ses_a = "running";
	other.show("ses_a");
	await until(() => chatOf("%6") === "ses_a");
	ok("…so another pane can take the left one", () => assert.equal(chatOf("%6"), "ses_a"));
	await until(() => reports().some((r) => r === "clear ses_b"), 12_000);
	ok("…and it counts there, not here", () => assert.ok(reports().includes("clear ses_b"), reports().join()));
	x.stop();
	other.stop();
}
{
	// Without the input hook the pane cannot tell which is its own then.
	const x = await movedOn({ hook: false });
	await settled();
	ok("a pane that gives up its conversation stays working while its turn runs", () => assert.match(last(), /^set/));
	x.end("ses_a");
	await until(() => last().startsWith("clear"));
	ok("…and does not stay so afterwards", () => assert.match(last(), /^clear/));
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
	const x = await start(["mgr", "manager", "", "", "%1"]);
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
