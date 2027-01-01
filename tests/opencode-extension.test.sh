#!/usr/bin/env zsh
# Tests for in-process apex delivery in the opencode plugin (issue #86):
# extensions/opencode/tmux-status.js, driven by a fake `client` under node.
#
# The plugin finds its scripts at ../../scripts relative to itself, so it is
# copied into a temp tree next to stub scripts; tmux is a stub on PATH. The
# fake client records every promptAsync. Pattern: tests/pi-extension.test.sh.
#
# Run: tests/opencode-extension.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
T=$(mktemp -d "${TMPDIR:-/tmp}/opencode-extension-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/extensions/opencode" "$T/scripts" "$T/bin"
cp "$ROOT/extensions/opencode/tmux-status.js" "$T/extensions/opencode/"
print '{"type":"module"}' > "$T/package.json"

# tmux: identity from $IDENT ("session<TAB>pane<TAB>role<TAB>manager"), the rest logged.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$1" in
	display-message) print -r -- "$IDENT" ;;
	*) print -r -- "$*" >> "$LOG/tmux" ;;
esac
STUB
# check: prints the inbox stub and empties it, like the real one marks handled.
cat > "$T/scripts/tmux-apex.sh" <<'STUB'
#!/usr/bin/env zsh
print -r -- "$*" >> "$LOG/apex"
# unsaved: as when the read position cannot be saved after printing.
[[ $1 == check && -e $LOG/unsaved ]] && { cat "$LOG/inbox"; exit 1 }
[[ $1 == check && -e $LOG/signal ]] && { cat "$LOG/inbox"; : > "$LOG/inbox"; kill -TERM $$ }
[[ $1 == check && ! -e $LOG/checkfail ]] && { cat "$LOG/inbox" 2>/dev/null; : > "$LOG/inbox" }
exit 0
STUB
print '#!/bin/sh' > "$T/scripts/agent-tmux-status.sh"
print -r -- '#!/bin/sh
echo "$*" >> "$LOG/notify"' > "$T/scripts/apex-manager-notify.sh"
chmod +x "$T/bin/tmux" "$T/scripts/"*.sh

cat > "$T/run.mjs" <<'JS'
import assert from "node:assert/strict";
import { mkdirSync, rmSync, writeFileSync, readFileSync, appendFileSync } from "node:fs";
import { join } from "node:path";

const T = process.env.T, LOG = process.env.LOG;
const { TmuxDeltaStatus } = await import(join(T, "extensions/opencode/tmux-status.js"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// Positive outcomes are awaited, not slept for: a loaded CI runner can be slow.
const until = async (pred, ms = 8000) => { for (const end = Date.now() + ms; !pred() && Date.now() < end; ) await sleep(50); };
let pass = 0, fail = 0;
const ok = (name, fn) => { try { fn(); console.log(`  ok   ${name}`); pass++; } catch (e) { console.error(`  FAIL ${name}\n       ${e.message}`); fail++; } };
const read = (f) => { try { return readFileSync(join(LOG, f), "utf8"); } catch { return ""; } };
const inboxDir = join(process.env.XDG_CACHE_HOME, "tmux-delta/apex/mgr/inbox");
const inboxFile = join(inboxDir, "w:%5.jsonl");
const msg = (text) => JSON.stringify({ at: 1, from: "mgr", text }) + "\n";
// The real inbox changes (what the plugin watches) and the check stub has it to hand over.
const put = (...texts) => { const l = texts.map(msg).join(""); appendFileSync(join(LOG, "inbox"), l); appendFileSync(inboxFile, l); };

// start(ident) → a live plugin with a recording client.
async function start(ident, { failPrompts = 0, resolveError = false } = {}) {
	rmSync(LOG, { recursive: true, force: true });
	rmSync(inboxDir, { recursive: true, force: true });
	mkdirSync(LOG, { recursive: true });
	mkdirSync(inboxDir, { recursive: true });
	process.env.IDENT = ident;
	const prompts = [];
	let failing = failPrompts;
	const client = { session: { promptAsync: async (req) => {
		if (failing-- > 0) {
			if (resolveError) return { error: { name: "BadRequest" } }; // what the SDK does on an HTTP error
			throw new Error("refused");
		}
		prompts.push({ id: req.path.id, text: req.body.parts[0].text, type: req.body.parts[0].type });
	} } };
	const hooks = await TmuxDeltaStatus({ client });
	const event = (type, properties) => hooks.event({ event: { type, properties } });
	return { hooks, prompts, event, stop: () => event("server.instance.disposed", {}) };
}
const MEMBER = "w\t%5\tworker\tmgr";

console.log("advertisement");
{
	const x = await start(MEMBER);
	await until(() => read("tmux").includes("@apex_native_delivery"));
	ok("a member advertises its pid", () =>
		assert.match(read("tmux"), new RegExp(`set-option -p -t %5 @apex_native_delivery ${process.pid}`)));
	await x.stop();
	ok("it is withdrawn when the instance is disposed", () =>
		assert.match(read("tmux"), /set-option -p -u -t %5 @apex_native_delivery/));
}
{
	const x = await start("mgr\t%1\tmanager\t");
	await sleep(500);
	ok("a manager never advertises (watch must keep nudging it)", () => assert.doesNotMatch(read("tmux"), /@apex_native_delivery/));
	await x.stop();
}

console.log("injection");
{
	const x = await start(MEMBER);
	put("[apex from:mgr] early");
	await sleep(1500);
	ok("no session known: nothing is read, so nothing is lost", () => assert.equal(read("apex"), ""));
	await x.event("session.created", { info: { id: "ses_main" } });
	await until(() => x.prompts.length >= 1);
	ok("falls back to the created session", () => assert.deepEqual(x.prompts.map((p) => p.id), ["ses_main"]));
	ok("reads through check --json", () => assert.match(read("apex"), /^check --json w:%5$/m));
	ok("injects the text as a text part", () =>
		assert.deepEqual(x.prompts[0], { id: "ses_main", type: "text", text: "[apex from:mgr] early" }));

	const starts = () => read("notify").match(/session-start/g)?.length ?? 0;
	const before = starts();
	assert.ok(before > 0, "the main session's start was not logged");
	await x.event("session.created", { info: { id: "ses_sub", parentID: "ses_main" } });
	ok("a subagent's session is not reported as a new start", () => assert.equal(starts(), before));
	await x.hooks["chat.message"]({ sessionID: "ses_sub" });
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	await x.hooks["chat.message"]({ sessionID: "ses_sub" });
	put("[apex from:mgr] one", "[apex from:mgr] two");
	await until(() => x.prompts.length >= 3);
	ok("targets the last session with a user message, not a subagent", () =>
		assert.deepEqual(x.prompts.slice(1).map((p) => [p.id, p.text]),
			[["ses_user", "[apex from:mgr] one"], ["ses_user", "[apex from:mgr] two"]]));
	await sleep(1500);
	ok("an unchanged inbox is not re-read", () => assert.equal(read("apex").match(/check/g).length, 2));
	await x.stop();
}

console.log("check ended by a signal, and a long backlog (issue #144)");
for (const [name, text, signal] of [
	["what a check ended by a signal printed is taken", "[apex from:mgr] cut short", true],
	["a backlog over 1 MiB arrives whole", "[apex from:mgr] " + "x".repeat(2 * 1024 * 1024), false],
]) {
	const x = await start(MEMBER);
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	if (signal) writeFileSync(join(LOG, "signal"), "");
	put(text);
	await until(() => x.prompts.length >= 1);
	ok(name, () => assert.ok(x.prompts[0]?.text === text));
	await x.stop();
}

console.log("busy agent");
{
	// promptAsync is what queues behind a busy turn; the plugin must call it
	// regardless of whether the agent is working, never wait for idle.
	const x = await start(MEMBER);
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	await x.hooks["tool.execute.before"]({ sessionID: "ses_user" }); // mid-turn
	put("[apex from:mgr] while busy");
	await until(() => x.prompts.length >= 1);
	ok("a message arriving mid-turn is handed to promptAsync", () => assert.equal(x.prompts[0].text, "[apex from:mgr] while busy"));
	await x.stop();
}

console.log("refused injection");
{
	const x = await start(MEMBER, { failPrompts: 1 });
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	put("[apex from:mgr] keep me");
	await until(() => x.prompts.length >= 1);
	ok("a message check already marked handled is retried, not dropped", () => assert.equal(x.prompts[0].text, "[apex from:mgr] keep me"));
	ok("…and check ran once", () => assert.equal(read("apex").match(/check/g).length, 1));
	await x.stop();
}

console.log("refused injection, SDK style");
{
	const x = await start(MEMBER, { failPrompts: 1, resolveError: true });
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	put("[apex from:mgr] keep me too");
	await until(() => x.prompts.length >= 1);
	ok("a resolved { error } is retried, not dropped", () => assert.equal(x.prompts[0]?.text, "[apex from:mgr] keep me too"));
	await x.stop();
}

console.log("failed check");
{
	// check fails once (prints nothing, leaves the message unread); the file
	// does not change again, so only the periodic rescan can pick it up.
	const x = await start(MEMBER);
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	writeFileSync(join(LOG, "checkfail"), "");
	appendFileSync(inboxFile, msg("[apex from:mgr] unread"));
	appendFileSync(join(LOG, "inbox"), msg("[apex from:mgr] unread"));
	await until(() => read("apex").includes("check"));
	await sleep(1200);
	ok("nothing is injected while check fails", () => assert.equal(x.prompts.length, 0));
	rmSync(join(LOG, "checkfail"));
	const realNow = Date.now;
	Date.now = () => realNow() + 31_000; // the 30s rescan, without waiting for it
	await until(() => x.prompts.length >= 1);
	Date.now = realNow;
	ok("the rescan re-runs check and delivers it", () => assert.equal(x.prompts[0]?.text, "[apex from:mgr] unread"));
	await x.stop();
}

console.log("check that could not save (issue #134)");
{
	const x = await start(MEMBER);
	await x.hooks["chat.message"]({ sessionID: "ses_user" });
	writeFileSync(join(LOG, "unsaved"), "");
	appendFileSync(inboxFile, msg("[apex from:mgr] unsaved"));
	appendFileSync(join(LOG, "inbox"), msg("[apex from:mgr] unsaved"));
	await until(() => read("apex").includes("check"));
	await sleep(1200);
	ok("what check printed before failing is not injected", () => assert.equal(x.prompts.length, 0));
	rmSync(join(LOG, "unsaved"));
	const realNow = Date.now;
	Date.now = () => realNow() + 31_000;
	await until(() => x.prompts.length >= 1);
	Date.now = realNow;
	ok("…and is injected once it is marked handled", () =>
		assert.deepEqual(x.prompts.map((p) => p.text), ["[apex from:mgr] unsaved"]));
	await x.stop();
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
JS

export T LOG="$T/log" XDG_CACHE_HOME="$T/cache" TMUX=fake TMUX_PANE=%5
export PATH="$T/bin:$PATH"
node "$T/run.mjs"
