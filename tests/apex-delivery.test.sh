#!/usr/bin/env zsh
# Tests for apex ping delivery: the per-event output-channel split in
# scripts/apex-manager-notify.sh, and `tmux-apex.sh doctor`'s wiring detection.
#
# Both are pure functions of a string argument and a JSON file, so neither needs
# a live agent: tmux and tmux-apex.sh are stubbed on PATH, and doctor reads
# fixture settings files via $APEX_REPO.
#
# Run: tests/apex-delivery.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

SCRIPTS="${0:A:h:h}/scripts"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-delivery-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0

# `(( x++ ))` returns the *old* value as its status, which is 1 for the first
# increment — fatal under err_return. Assign instead.
ok()   { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad()  { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

# eq <name> <expected> <actual>
eq() {
	if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}

# contains <name> <needle> <haystack>
contains() {
	if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}

# ── stub environment ─────────────────────────────────────────────────
# A fake tmux that reports a manager session, and a fake tmux-apex.sh whose
# `pending` output is controlled by $STUB_PENDING. Both live in a directory
# alongside a copy of the script under test, because the script resolves
# tmux-apex.sh relative to its own location.
BIN="$TMPROOT/bin"
mkdir -p "$BIN"
cp "$SCRIPTS/apex-manager-notify.sh" "$BIN/"
mkdir -p "$BIN/lib" && cp "$SCRIPTS/lib/agent-session.sh" "$BIN/lib/"

cat > "$BIN/tmux" <<'EOF'
#!/usr/bin/env bash
case "$*" in
	"display-message -p #S") echo "$STUB_SESSION" ;;
	*"@apex_role"*)          echo "$STUB_ROLE" ;;
esac
EOF

cat > "$BIN/tmux-apex.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
	relink)  echo "relink $*" >> "$STUB_RELINK_LOG"; exit 0 ;;
	pending) echo "$*" >> "$STUB_PENDING_LOG"; printf '%s' "$STUB_PENDING"; [ -n "$STUB_PENDING" ] && echo; exit 0 ;;
esac
exit 0
EOF
chmod +x "$BIN/tmux" "$BIN/tmux-apex.sh"

# A stub `claude` covering the bits of `claude plugin ...` that
# install-agent-hooks.sh and doctor's plugin check depend on. State lives at
# $HOME/.claude-stub-plugins.json, exactly the way the real CLI's plugin
# config lives under $HOME — so tests that vary $HOME (the fixtures below,
# each install-agent-hooks.sh run against its own throwaway HOME) get
# naturally isolated state without any extra plumbing, and a HOME nothing has
# touched yet reads back as "no marketplace, nothing installed" rather than
# erroring.
cat > "$BIN/claude" <<'EOF'
#!/usr/bin/env bash
set -u
state="${HOME:?}/.claude-stub-plugins.json"
[[ -f "$state" ]] || echo '{"marketplaces":[],"plugins":[]}' > "$state"

[[ "${1:-}" == plugin ]] || exit 0
sub="${2:-}"
case "$sub" in
	--help) exit 0 ;;
	marketplace)
		case "${3:-}" in
			list) jq '.marketplaces' "$state" ;;
			add)
				path="${4:-}"
				jq --arg p "$path" '
					.marketplaces = ([.marketplaces[] | select(.name != "tmux-delta")]
						+ [{name: "tmux-delta", path: $p}])
				' "$state" > "$state.tmp" && mv "$state.tmp" "$state" ;;
		esac ;;
	list) jq '.plugins' "$state" ;;
	install)
		id="${3:-}"
		jq --arg id "$id" '
			.plugins = ([.plugins[] | select(.id != $id)] + [{id: $id, enabled: true}])
		' "$state" > "$state.tmp" && mv "$state.tmp" "$state" ;;
esac
EOF
chmod +x "$BIN/claude"

export PATH="$BIN:$PATH" TMUX=fake-socket
export STUB_SESSION=fake-manager STUB_ROLE=manager
export STUB_PENDING='[apex] session=w role=worker task=issue:42 status=idle — branch=b pr=#17(draft).'
export STUB_RELINK_LOG="$TMPROOT/relink.log"
export STUB_PENDING_LOG="$TMPROOT/pending.log"

# stdin is /dev/null, as a hook with no payload sees it: inheriting the test
# runner's stdin (an open pipe under some harnesses) would leave `prompt`
# waiting on a payload that never comes.
notify() { : > "$STUB_RELINK_LOG"; : > "$STUB_PENDING_LOG"; "$BIN/apex-manager-notify.sh" "$@" 2>/dev/null </dev/null }

# ── channel selection ────────────────────────────────────────────────
# Plain stdout only reaches the agent on UserPromptSubmit and SessionStart;
# the other two events must return hookSpecificOutput JSON instead. Getting
# this pairing wrong is silent — the text goes to the debug log.
print "channel selection"

for verb hook in post-tools PostToolBatch stop Stop; do
	out=$(notify $verb)
	eq "$verb emits JSON for $hook" \
		"$hook" \
		"$(print -r -- $out | jq -r '.hookSpecificOutput.hookEventName')"
	contains "$verb JSON carries the pending text" "status=idle" \
		"$(print -r -- $out | jq -r '.hookSpecificOutput.additionalContext')"
	eq "$verb emits nothing but the JSON object" 1 "$(print -r -- $out | wc -l | tr -d ' ')"
done

for verb in prompt session-start; do
	out=$(notify $verb)
	contains "$verb emits plain text" "pending events since you last checked" "$out"
	eq "$verb emits no JSON" "" "$(print -r -- $out | jq -e . 2>/dev/null && print BAD)"
done

# Extensions (pi, opencode) inject the text themselves, at points that are no
# hook at all: plain text, and no relink — they relink on their own prompt and
# session-start calls.
out=$(notify poll)
contains "poll emits plain text" "pending events since you last checked" "$out"
eq "poll does not relink" "" "$(cat "$STUB_RELINK_LOG")"
eq "poll consumes what it prints" 1 "$(grep -c mark-delivered "$STUB_PENDING_LOG")"

# codex takes hook context only as JSON, so its hooks ask for it.
out=$(notify prompt json)
eq "prompt json emits JSON for UserPromptSubmit" UserPromptSubmit \
	"$(print -r -- $out | jq -r '.hookSpecificOutput.hookEventName')"
out=$(notify session-start json)
eq "session-start json emits JSON for SessionStart" SessionStart \
	"$(print -r -- $out | jq -r '.hookSpecificOutput.hookEventName')"
out=$(notify poll json)
contains "poll has no hook to answer for, so stays text" "pending events since you last checked" "$out"

# A caller that hands the id over leaves stdin as a pipe it never closes
# (node's execFile). Reading it for a payload would block until the caller's
# timeout killed the hook — which is how a pi manager silently got no pings.
print "
session id handed over"
mkfifo "$TMPROOT/open-pipe"
( sleep 30 > "$TMPROOT/open-pipe" ) &
holder=$!
start=$SECONDS
: > "$STUB_RELINK_LOG"; : > "$STUB_PENDING_LOG"
out=$(DELTA_AGENT_SESSION_ID=handed-over-1 "$BIN/apex-manager-notify.sh" prompt 2>/dev/null < "$TMPROOT/open-pipe")
kill $holder 2>/dev/null
(( SECONDS - start < 5 )) && ok "an open, silent stdin does not stall the hook" \
	|| bad "an open, silent stdin does not stall the hook" "took $(( SECONDS - start ))s"
eq "relink gets the handed-over id" "relink relink --agent-session handed-over-1" "$(cat "$STUB_RELINK_LOG")"
contains "and the pings are delivered" "pending events since you last checked" "$out"

# ── the misconfiguration that used to eat pings ───────────────────────
# An argument-less command duplicated under PostToolBatch/Stop used to default
# to `prompt`, print plain text nobody reads, and consume the events anyway.
# It must now deliver nothing, consume nothing, and say so. See PR #11 review.
print "\nunrecognized invocation"

out=$(notify)
contains "no argument warns" "not a delivery point" "$out"
contains "no argument names the fix" "doctor" "$out"
eq "no argument exits 0" 0 "$(notify >/dev/null 2>&1; print $?)"

out=$(notify bogus-verb)
contains "unknown argument warns" "not a delivery point" "$out"
eq "unknown argument exits 0" 0 "$(notify bogus-verb >/dev/null 2>&1; print $?)"

# The warning must not fire in sessions that aren't apex managers — the hooks
# run in every Claude Code session on the machine.
out=$(STUB_ROLE= notify bogus-verb)
eq "unknown argument is silent for non-managers" "" "$out"

# The point of the whole change: an invocation that cannot deliver must not
# consume. `pending --mark-delivered` advances pinged_seq in the same pass that
# prints, so calling it at all on a dead channel loses the events for good.
notify bogus-verb >/dev/null
eq "unknown argument does not consume pings" 0 "$(grep -c mark-delivered "$STUB_PENDING_LOG")"
notify stop >/dev/null
eq "a working channel does consume pings" 1 "$(grep -c mark-delivered "$STUB_PENDING_LOG")"

# ── jq missing from the hook's PATH ──────────────────────────────────
# The JSON channel needs jq, and hooks run with whatever PATH Claude Code hands
# them. An unmet dependency must leave the events pending, not eat them.
print "\nmissing jq"

NOJQ="$TMPROOT/nojq"
mkdir -p "$NOJQ"
# env and bash included because the scripts' shebangs need them; jq
# deliberately absent, which is the whole point of this PATH.
for c in env bash dirname readlink grep; do ln -sf "$(command -v $c)" "$NOJQ/$c"; done
ln -sf "$BIN/tmux" "$NOJQ/tmux"
ln -sf "$BIN/tmux-apex.sh" "$NOJQ/tmux-apex.sh"

nojq_notify() {
	: > "$STUB_PENDING_LOG"
	PATH="$NOJQ" "$BIN/apex-manager-notify.sh" "$@" 2>/dev/null
}

eq "no jq: json channel emits nothing" "" "$(nojq_notify stop)"
eq "no jq: json channel does not consume pings" 0 "$(grep -c mark-delivered "$STUB_PENDING_LOG")"
out=$(PATH="$NOJQ" "$BIN/apex-manager-notify.sh" stop 2>&1 || true)
contains "no jq: says why on stderr" "jq not found" "$out"
# The text channel doesn't need jq and must keep working without it.
contains "no jq: text channel still delivers" "status=idle" "$(nojq_notify prompt)"

# ── no-op paths ──────────────────────────────────────────────────────
print "\nno-op paths"

eq "nothing pending emits nothing" "" "$(STUB_PENDING= notify stop)"
eq "non-manager emits nothing" "" "$(STUB_ROLE=worker notify stop)"
eq "outside tmux emits nothing" "" "$(TMUX= notify prompt)"

# ── relink only on turn-opening events ───────────────────────────────
print "\nrelink"

for verb in prompt session-start; do
	notify $verb >/dev/null
	eq "$verb relinks" 1 "$(grep -c relink "$STUB_RELINK_LOG")"
done
for verb in post-tools stop; do
	notify $verb >/dev/null
	eq "$verb does not relink" 0 "$(grep -c relink "$STUB_RELINK_LOG")"
done

# ── doctor detection ─────────────────────────────────────────────────
print "\ndoctor"

# fixture <name> <json> — a repo whose .claude/settings.json is <json>
fixture() {
	local d="$TMPROOT/fx-$1"
	mkdir -p "$d/.claude"
	print -r -- "$2" > "$d/.claude/settings.json"
	print -r -- "$d"
}

# Output only; `doctor` exits non-zero when hooks are missing, and under
# err_return that status would abort the run if it escaped a substitution.
doctor() { APEX_REPO="$1" HOME="$TMPROOT/nohome" "$SCRIPTS/tmux-apex.sh" doctor 2>&1 || true }
# Status only. The `|| rc=$?` matters: under err_return a bare non-zero
# command would return from the function before it could report the status.
doctor_rc() {
	local rc=0
	APEX_REPO="$1" HOME="$TMPROOT/nohome" "$SCRIPTS/tmux-apex.sh" doctor >/dev/null 2>&1 || rc=$?
	print $rc
}
mkdir -p "$TMPROOT/nohome"

N='~/.tmux/plugins/tmux-delta/scripts/apex-manager-notify.sh'
entry() { print -r -- "{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$N $1\"}]}" }

all_wired=$(fixture all "{\"hooks\":{
	\"UserPromptSubmit\":[$(entry prompt)],
	\"SessionStart\":[$(entry session-start)],
	\"PostToolBatch\":[$(entry post-tools)],
	\"Stop\":[
		{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"~/.tmux/plugins/tmux-delta/scripts/agent-tmux-status.sh clear\"}]},
		$(entry stop)
	]
}}")
out=$(doctor "$all_wired")
contains "all four wired passes" "all hooks wired" "$out"
eq "all four wired exits 0" 0 "$(doctor_rc "$all_wired")"
# The shipped skills are reported, and are advisory: a HOME without them still
# exits 0 above. A reviewer's prompt invokes delta-review (#93).
contains "doctor reports the review skill missing" "~/.agents/skills/delta-review" "$out"
skills_home="$TMPROOT/home-skills"
for d in .claude .agents; do
	mkdir -p "$skills_home/$d/skills"
	ln -s "${SCRIPTS:h}/skills/delta-apex" "$skills_home/$d/skills/delta-apex"
	ln -s "${SCRIPTS:h}/skills/delta-review" "$skills_home/$d/skills/delta-review"
done
contains "…and linked once installed" "Skills: delta-apex and delta-review linked" \
	"$(APEX_REPO="$all_wired" HOME="$skills_home" "$SCRIPTS/tmux-apex.sh" doctor 2>&1 || true)"

none=$(fixture none '{"hooks":{}}')
out=$(doctor "$none")
contains "nothing wired reports all four" "UserPromptSubmit, SessionStart, PostToolBatch, Stop" "$out"
eq "nothing wired exits 1" 1 "$(doctor_rc "$none")"

# The BLOCKING finding on PR #11: wired, but with no argument. The old check
# matched on the path alone and certified this as healthy, while the script
# defaulted to `prompt` and dropped the pings.
bare=$(fixture bare "{\"hooks\":{
	\"UserPromptSubmit\":[{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$N\"}]}],
	\"SessionStart\":[{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$N\"}]}],
	\"PostToolBatch\":[{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$N\"}]}],
	\"Stop\":[{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$N\"}]}]
}}")
out=$(doctor "$bare")
contains "argument-less wiring counts as missing" "missing Claude Code hooks: UserPromptSubmit, SessionStart, PostToolBatch, Stop" "$out"
eq "argument-less wiring exits 1" 1 "$(doctor_rc "$bare")"

# Right script, wrong verb for the event: same silent-channel-mismatch class.
crossed=$(fixture crossed "{\"hooks\":{
	\"PostToolBatch\":[$(entry prompt)],
	\"Stop\":[$(entry post-tools)]
}}")
out=$(doctor "$crossed")
contains "verb from another event counts as missing" "PostToolBatch, Stop" "$out"

# A verb that is a prefix of the real one must not match. Anchored to the
# missing-line text, not to a bare "SessionStart": doctor names the event on
# the "wired already" line too, so a looser needle passes even with the verb
# check removed entirely — i.e. it could not fail for the bug it guards.
prefix=$(fixture prefix "{\"hooks\":{\"SessionStart\":[$(entry session)]}}")
contains "prefix of a verb does not match" \
	"missing Claude Code hooks: UserPromptSubmit, SessionStart" "$(doctor "$prefix")"

# Malformed JSON must not crash or read as wired.
malformed=$(fixture malformed '{"hooks": {"Stop": [')
out=$(doctor "$malformed")
contains "malformed settings reads as unwired" "Stop" "$out"
eq "malformed settings exits 1" 1 "$(doctor_rc "$malformed")"

# Path spellings that all mean the same install.
for spelling in '~/.tmux/plugins/tmux-delta/scripts/apex-manager-notify.sh' \
                '$HOME/.tmux/plugins/tmux-delta/scripts/apex-manager-notify.sh' \
                '/Users/x/.config/tmux/plugins/tmux-delta/scripts/apex-manager-notify.sh'
do
	fx=$(fixture "path-${#spelling}" "{\"hooks\":{\"Stop\":[{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"$spelling stop\"}]}]}}")
	out=$(doctor "$fx")
	if [[ $out == *"wired already"*Stop* ]]; then
		ok "path spelling accepted: $spelling"
	else
		bad "path spelling accepted: $spelling" "$out"
	fi
done

# opencode's plugin can be linked and still not load (#104). The plugin itself is the
# proof: the live pid it sets on its pane.
oc_root="$TMPROOT/oc"; mkdir -p "$oc_root/bin" "$oc_root/home/.config/opencode/plugins"
ln -s "${SCRIPTS:h}/extensions/opencode" "$oc_root/home/.config/opencode/plugins/tmux-delta"
print -r -- '#!/bin/sh
echo "${OC_VERSION:-opencode v2.7.0}"' > "$oc_root/bin/opencode"
# $OC_PANES: what list-panes prints, one "<pane> <command> <pid> <role> <conversation>
# <agent pane>" per pane; "-" for one that is empty.
cat > "$oc_root/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
[[ "$1 $*" == list-panes*apex_native_delivery* ]] && for p in "${(@s:,:)OC_PANES}"; do f=(${=p}); row="$f[1]|$f[2]|${f[3]#-}|${f[4]#-}|${f[5]#-}"; [[ "$*" != *@agent_pane* ]] || row+="|${f[6]#-}"; print -r -- "$row"; done
exit 0
STUB
chmod +x "$oc_root/bin/"*
# A process called opencode2, for a pane of a loaded plugin to name.
ln -s "$(whence -p zsh)" "$oc_root/opencode2"
"$oc_root/opencode2" -fc 'zmodload zsh/zselect; zselect -t 12000; true' &
oc_pid=$!
# oc_doctor [<name=value>...] — the line about the plugin and what follows it.
oc_doctor() { env PATH="$oc_root/bin:$PATH" HOME="$oc_root/home" XDG_CONFIG_HOME= APEX_REPO="$all_wired" "$@" "$SCRIPTS/tmux-apex.sh" doctor 2>&1 | grep -A3 '^opencode plugin' || true }
contains "a loaded opencode plugin" "opencode plugin: loaded in %3." "$(oc_doctor OC_PANES="%1 zsh,%3 opencode $oc_pid")"
out=$(oc_doctor OC_PANES="%3 opencode $oc_pid,%4 opencode,%5 opencode 999999999")
contains "one that is linked but not loaded, or that has died" "NOT LOADED in %4, %5" "$out"
contains "…next to one that is" "loaded in %3." "$out"
out=$(oc_doctor OC_PANES="%3 opencode $oc_pid worker ses_a,%4 opencode $oc_pid worker,%6 opencode $oc_pid")
contains "one of apex that has no conversation" "NO CONVERSATION in %4, so apex messages stay unread there" "$out"
contains "…is loaded all the same" "loaded in %3, %4, %6." "$out"
# The id stays on the pane of a killed TUI, and can be another process's later (#190).
out=$(oc_doctor OC_PANES="%3 opencode $$,%4 opencode2 $$")
contains "an id that is another process's by now is no loaded plugin" "NOT LOADED in %3, %4." "$out"
# tmux has another name for the pane: npm installs `opencode2` too, and under npx it
# says `npm`. The process the plugin names there is then called opencode.
out=$(oc_doctor OC_PANES="%3 npm $oc_pid,%4 opencode2 $oc_pid,%5 opencode2,%6 npm $$,%7 npm")
contains "a loaded plugin in a pane that tmux does not call opencode" "loaded in %3, %4." "$out"
contains "…and an opencode2 without it is NOT LOADED" "NOT LOADED in %5." "$out"
# A wrapper, as nixpkgs has one, renames the binary and keeps the name it is started as.
ln -s "$(whence -p zsh)" "$oc_root/.opencode-wrapped"
(exec -a opencode "$oc_root/.opencode-wrapped" -fc 'zmodload zsh/zselect; zselect -t 12000; true') &
oc_wrapped=$!
contains "a wrapped opencode with the plugin is loaded" "loaded in %3." "$(oc_doctor OC_PANES="%3 opencode $oc_wrapped")"
# Under npx there need be no opencode on the PATH.
mkdir -p "$oc_root/npx"
ln -s "$oc_root/bin/tmux" "$oc_root/npx/tmux"
npx_path=("$oc_root/npx")
for d in $path; do [[ -x $d/opencode ]] || npx_path+=($d); done
out=$(oc_doctor PATH="${(j.:.)npx_path}" OC_PANES="%3 npm $oc_pid,%4 opencode2")
contains "without opencode on the PATH a loaded plugin is reported too" "loaded in %3." "$out"
contains "…and a pane without it" "NOT LOADED in %4." "$out"
out=$(oc_doctor PATH="${(j.:.)npx_path}" OC_PANES="%1 zsh")
[[ -z $out ]] && ok "…and with neither there is nothing to say" \
	|| bad "…and with neither there is nothing to say" "$out"
out=$(oc_doctor OC_PANES="%3 opencode $oc_pid manager ses_a %3,%4 opencode $oc_pid manager - %3")
contains "a second opencode in the manager's session is loaded" "loaded in %3, %4." "$out"
[[ $out != *"NO CONVERSATION"* ]] && ok "…and is not one that apex has messages for" \
	|| bad "…and is not one that apex has messages for" "$out"
contains "the manager's own pane without a conversation is" "NO CONVERSATION in %3," \
	"$(oc_doctor OC_PANES="%3 opencode $oc_pid manager - %3,%4 opencode $oc_pid manager - %3")"
contains "with no opencode running it says that it cannot tell" "Whether it loads can only be told" "$(oc_doctor OC_PANES="%1 zsh")"
contains "one that is not linked" "opencode plugin: NOT linked" "$(oc_doctor HOME="$TMPROOT/nohome" OC_PANES="%1 zsh")"
# An opencode manager: whether pings reach it is what the exit status says.
cat > "$oc_root/bin/tmux" <<'STUB'
#!/usr/bin/env zsh
case "$*" in
	*"#S"*) print mgr ;;
	*@apex_role*) print manager ;;
	*@agent_pane*) print %3 ;;
	list-panes*@apex_native_delivery*) print -r -- "%3|opencode|$OC_PID|manager|${OC_CHAT-ses_m}" ;;
	*@apex_native_delivery*) print -r -- "$OC_PID" ;;
	*@opencode_session*) print -r -- "${OC_CHAT-ses_m}" ;;
esac
exit 0
STUB
ln -s "$(command -v zsh)" "$oc_root/opencode"
# Its caller is called opencode, so that is the managing agent.
oc_manager() { local rc=0; PATH="$oc_root/bin:$PATH" HOME="$oc_root/home" XDG_CONFIG_HOME= TMUX=fake TMUX_PANE=%3 "$oc_root/opencode" -c '"$0" doctor; exit $?' "$SCRIPTS/tmux-apex.sh" 2>&1 || rc=$?; print "rc=$rc" }
out=$(OC_PID=$oc_pid oc_manager)
contains "an opencode manager with the plugin loaded is wired" "all hooks wired (opencode integration)" "$out"
contains "…and doctor passes" "rc=0" "$out"
out=$(OC_PID=$oc_pid OC_CHAT= oc_manager)
contains "one without a conversation is not" "In %3, the opencode there has no conversation of its own" "$out"
contains "…and doctor fails" "rc=1" "$out"
out=$(OC_PID=$$ oc_manager)
contains "one whose recorded id is another process's by now has not loaded it" "has not loaded it" "$out"
contains "…and doctor fails" "rc=1" "$out"
out=$(OC_PID=$oc_wrapped oc_manager)
contains "a wrapped opencode manager is wired" "all hooks wired (opencode integration)" "$out"
out=$(OC_PID= oc_manager)
contains "one where it is only linked is not" "is linked, but the opencode in %3 has not loaded it" "$out"
contains "…and doctor fails" "rc=1" "$out"
contains "one on 1.x is told that it is not supported" "supports opencode 2.x only, and this is 1.18.3" "$(OC_VERSION=1.18.3 OC_PID= oc_manager)"
contains "opencode 1.x is not supported" "opencode 1.18.3 is NOT SUPPORTED, tmux-delta needs 2.x" "$(oc_doctor OC_VERSION=1.18.3 OC_PANES="%3 opencode")"
kill $oc_pid $oc_wrapped

# The fix hint must not hand out a worktree path: both hooks and the plugin
# marketplace are global config and would break silently once the worktree is
# removed. Give doctor a HOME with a plugin install in it and check it prefers
# that over its own location.
fake_home="$TMPROOT/home-with-install"
mkdir -p "$fake_home/.tmux/plugins/tmux-delta/scripts"
touch "$fake_home/.tmux/plugins/tmux-delta/scripts/apex-manager-notify.sh"
out=$(APEX_REPO="$none" HOME="$fake_home" "$SCRIPTS/tmux-apex.sh" doctor 2>&1 || true)
contains "fix hint uses the stable install path" \
	'~/.tmux/plugins/tmux-delta/claude-plugin' "$out"
# The unrelated "run '<SELF> pending' by hand" line always names this
# checkout (it invokes the running copy directly, not a stable install), so
# check the plugin hint specifically rather than the whole output.
if [[ $out != *"$SCRIPTS:h/claude-plugin"* ]]; then
	ok "fix hint avoids this checkout's path"
else
	bad "fix hint avoids this checkout's path" "$out"
fi

# With no install location to point at, falling back to the running copy is the
# only thing left — but it must still be an absolute, working path.
bare_home="$TMPROOT/home-no-install"
mkdir -p "$bare_home"
out=$(APEX_REPO="$none" HOME="$bare_home" XDG_CONFIG_HOME="$bare_home/.config" \
	"$SCRIPTS/tmux-apex.sh" doctor 2>&1 || true)
contains "fix hint falls back to the running copy" "$SCRIPTS:h/claude-plugin" "$out"

# ── installer contract ──────────────────────────────────────────────
# scripts/install-agent-hooks.sh runs backgrounded on every plugin load, so
# whatever it does is what most machines actually get. Since issue #73 that
# means installing the tmux-delta-claude plugin (marketplace add + install)
# rather than jq-merging settings.json directly, and cleaning up whatever an
# older run of this same installer left in settings.json so the two delivery
# paths don't both fire. `claude` is stubbed above; state lives under each
# scenario's own $HOME.
print "\ninstaller contract"

REPO_ROOT="${SCRIPTS:h}"
plugin_dir="$REPO_ROOT/claude-plugin"

# marketplace()/plugin_enabled() read the stub's own state file back — the
# same thing a real `claude plugin marketplace|list --json` would report.
marketplace() { jq -r '.marketplaces[]? | select(.name=="tmux-delta") | .path // empty' "$1/.claude-stub-plugins.json" 2>/dev/null }
plugin_enabled() { jq -e --arg id "$2" 'any(.plugins[]?; .id==$id and .enabled==true)' "$1/.claude-stub-plugins.json" >/dev/null 2>&1 }

inst_home="$TMPROOT/home-installer"
mkdir -p "$inst_home/.claude"

# Seed the pre-plugin wiring this same installer used to write, right down to
# the argument-less entry PR #11 fixed — the migration has to clear it too,
# not just the well-formed kind.
cat > "$inst_home/.claude/settings.json" <<JSON
{"hooks":{
	"UserPromptSubmit":[{"matcher":"","hooks":[{"type":"command","command":"/old/clone/scripts/apex-manager-notify.sh","timeout":10}]}],
	"SessionStart":[{"matcher":"startup|resume","hooks":[
		{"type":"command","command":"/old/clone/scripts/apex-manager-notify.sh session-start","timeout":10},
		{"type":"command","command":"/unrelated/other-tool.sh init"}]}],
	"Stop":[{"matcher":"","hooks":[{"type":"command","command":"/old/clone/scripts/agent-tmux-status.sh clear"}]}]
}}
JSON

HOME="$inst_home" "$SCRIPTS/install-agent-hooks.sh" >/dev/null 2>&1 || true
installed="$inst_home/.claude/settings.json"

eq "installer leaves valid JSON" 0 "$(jq -e . "$installed" >/dev/null 2>&1; print $?)"
eq "installer points the marketplace at this checkout's plugin" "$plugin_dir" "$(marketplace "$inst_home")"
if plugin_enabled "$inst_home" "tmux-delta-claude@tmux-delta"; then ok "installer installs and enables the plugin"
else bad "installer installs and enables the plugin" "$(cat "$inst_home/.claude-stub-plugins.json")"; fi

# The contract test: doctor must accept what the installer produced, purely
# off the plugin — settings.json has nothing left to find.
inst_rc=0
APEX_REPO="$TMPROOT/nonexistent" HOME="$inst_home" \
	"$SCRIPTS/tmux-apex.sh" doctor >/dev/null 2>&1 || inst_rc=$?
eq "doctor accepts what the installer wrote" 0 "$inst_rc"

# Migration must remove exactly the entries it owns and nothing else.
eq "migration removes the old apex-manager-notify.sh entries" 0 \
	"$(jq '[.. | .command? // empty | select(test("apex-manager-notify\\.sh"))] | length' "$installed")"
eq "migration removes the old agent-tmux-status.sh entries" 0 \
	"$(jq '[.. | .command? // empty | select(test("agent-tmux-status\\.sh"))] | length' "$installed")"
contains "migration leaves an unrelated hook on the same event alone" "other-tool.sh" \
	"$(jq -r '[.hooks.SessionStart[]?.hooks[]?.command? // ""] | join(" | ")' "$installed")"
eq "migration drops an event left with nothing but our own hooks" 0 \
	"$(jq '[.hooks.Stop // empty] | length' "$installed")"

# Same contract from nothing at all, not just from a stale wiring.
fresh_home="$TMPROOT/home-fresh"
mkdir -p "$fresh_home"
HOME="$fresh_home" "$SCRIPTS/install-agent-hooks.sh" >/dev/null 2>&1 || true
fresh_rc=0
APEX_REPO="$TMPROOT/nonexistent" HOME="$fresh_home" \
	"$SCRIPTS/tmux-apex.sh" doctor >/dev/null 2>&1 || fresh_rc=$?
eq "doctor accepts a from-scratch install" 0 "$fresh_rc"

# Re-running must be a no-op, since it runs on every plugin load: no further
# marketplace/install calls (the stub is idempotent either way, but the point
# is the installer doesn't need it to be — it checks state before acting).
before_mp=$(marketplace "$inst_home")
before_settings=$(cat "$installed")
HOME="$inst_home" "$SCRIPTS/install-agent-hooks.sh" >/dev/null 2>&1 || true
eq "installer is idempotent (marketplace)" "$before_mp" "$(marketplace "$inst_home")"
eq "installer is idempotent (settings.json)" "$before_settings" "$(cat "$installed")"

# `claude` present but too old for `plugin` support: the installer must leave
# whatever wiring already exists alone rather than deleting it with nothing to
# take its place. Different HOME from $inst_home so the stub's own state can't
# leak the "already installed" answer in from a different test.
noplugin_home="$TMPROOT/home-noplugin"
mkdir -p "$noplugin_home/.claude"
cat > "$noplugin_home/.claude/settings.json" <<JSON
{"hooks":{"Stop":[{"matcher":"","hooks":[{"type":"command","command":"/old/clone/scripts/agent-tmux-status.sh clear"}]}]}}
JSON
# Shadow just `claude`, ahead of the working stub already on \$PATH — jq,
# mkdir, ln and everything else the installer needs still resolve normally.
OLDBIN="$TMPROOT/oldbin"
mkdir -p "$OLDBIN"
cat > "$OLDBIN/claude" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-} ${2:-}" == "plugin --help" ]] && exit 1
exit 0
EOF
chmod +x "$OLDBIN/claude"
before_noplugin=$(cat "$noplugin_home/.claude/settings.json")
HOME="$noplugin_home" PATH="$OLDBIN:$PATH" "$SCRIPTS/install-agent-hooks.sh" >/dev/null 2>&1 || true
eq "no plugin support: settings.json is untouched" "$before_noplugin" "$(cat "$noplugin_home/.claude/settings.json")"

# Dry run must not call the stub's mutating paths at all.
dry_home="$TMPROOT/home-dry"
mkdir -p "$dry_home"
HOME="$dry_home" "$SCRIPTS/install-agent-hooks.sh" --dry-run >/dev/null 2>&1 || true
eq "dry run adds no marketplace" "" "$(marketplace "$dry_home")"

# ── summary ──────────────────────────────────────────────────────────
print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
