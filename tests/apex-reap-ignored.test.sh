#!/usr/bin/env zsh
# What `reap` deletes along with a worktree (issue #140): ignored files hold the
# member unless nothing is lost with them, and each member is judged again right
# before it is removed. And what keeps it from finishing (issue #156): a process of
# the pane that still runs on the next run, a directory it cannot empty, a submodule.
#
# Runs the real `reap` on real repositories, against a stubbed tmux and gh.
#
# Run: tests/apex-reap-ignored.test.sh
#      REAP_TEST_SCRIPTS=<dir> runs it against another copy of the scripts.

source "${0:A:h}/lib/hermetic.zsh"

set -euo pipefail

SCRIPTS="${REAP_TEST_SCRIPTS:-${0:A:h:h}/scripts}"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
contains() {
	if [[ $3 == *$2* ]]; then ok "$1"
	else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}
lacks() {
	if [[ $3 != *$2* ]]; then ok "$1"
	else bad "$1" "expected not to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi
}
there() { [[ -e $2 ]] && ok "$1" || bad "$1" "gone: $2" }
gone()  { [[ ! -e $2 ]] && ok "$1" || bad "$1" "still there: $2" }

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/ri.XXXXXX")
TMPROOT=${TMPROOT:A}
trap 'rm -rf "${TMPROOT:?}"' EXIT
cd "$TMPROOT"
# Nothing below may run git anywhere else.
[[ ${PWD:A} == $TMPROOT ]] || exit 1

export XDG_CACHE_HOME="$TMPROOT/cache" TMUX=fake-socket
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
	GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
MEMBERS="$XDG_CACHE_HOME/tmux-delta/apex/manager/members"
BIN="$TMPROOT/bin"
mkdir -p "$MEMBERS" "$BIN"

# $TMPROOT/on-kill runs once, when a pane is first closed. While there is a
# $TMPROOT/closed, there are no panes but the manager's, and while there is a
# $TMPROOT/closed-1, the first member has none. The manager has a pane only while there
# is a $TMPROOT/manager-at, which says where.
cat > "$BIN/tmux" <<EOF
#!/bin/sh
[ ! -e '$TMPROOT/closed' ] || case "\$*" in *%1*|*%2*|list-panes*) exit 1 ;; esac
[ ! -e '$TMPROOT/manager-at' ] || case "\$*" in
	list-panes*session_name*) printf 'manager:%%0\nteam:%%1\nteam:%%2\n'; exit ;;
	*%0*pane_current_path*) cat '$TMPROOT/manager-at'; exit ;;
esac
[ ! -e '$TMPROOT/closed-1' ] || case "\$*" in
	*%1*) exit 1 ;;
	list-panes*session_name*) echo team:%2; exit ;;
	list-panes*) echo %2; exit ;;
esac
case "\$1" in
display-message)
	case "\$*" in *pane_pid*) [ ! -f '$TMPROOT/pane-pid' ] || { cat '$TMPROOT/pane-pid'; exit 0; } ;; esac
	echo manager ;;
show-option)
	case "\$*" in
	*"-p "*@apex_session*) echo manager ;;
	*"-p -t %1 "*@apex_member*) echo team:%1 ;;
	*"-p -t %2 "*@apex_member*) echo team:%2 ;;
	*) [ "\$5" = @apex_role ] && echo manager ;;
	esac ;;
list-panes) case "\$*" in *session_name*) printf 'team:%%1\nteam:%%2\n' ;; *) printf '%%1\n%%2\n' ;; esac ;;
kill-pane) [ ! -f '$TMPROOT/on-kill' ] || { mv '$TMPROOT/on-kill' '$TMPROOT/on-kill.ran'; . '$TMPROOT/on-kill.ran'; } ;;
esac
exit 0
EOF
# The PR is merged, or open while there is a $TMPROOT/open.
cat > "$BIN/gh" <<EOF
#!/bin/sh
case "\$*" in
"pr view "*) [ ! -e '$TMPROOT/open' ] || { echo '{"state":"OPEN","closedAt":null}'; exit; } ;;
esac
case "\$*" in
"pr view "*) echo '{"state":"MERGED","closedAt":"2026-02-01T00:00:00Z"}' ;;
*) exit 1 ;;
esac
EOF
# $TMPROOT/on-remove runs once, when git is about to remove a worktree, and
# $TMPROOT/on-remote when the remote is asked for a branch. $TMPROOT/on-forced runs
# once, at the first look of the picker that is to have git forced for a submodule.
cat > "$BIN/git" <<EOF
#!/bin/sh
case "\$TMUX_DELTA_WITH_SUBMODULES:\$*" in
1:*"status --porcelain"*) [ ! -f '$TMPROOT/on-forced' ] || { mv '$TMPROOT/on-forced' '$TMPROOT/on-forced.ran'; . '$TMPROOT/on-forced.ran'; } ;;
*ls-remote*) [ ! -f '$TMPROOT/on-remote' ] || { mv '$TMPROOT/on-remote' '$TMPROOT/on-remote.ran'; . '$TMPROOT/on-remote.ran'; } ;;
*"ls-files -v"*) [ ! -f '$TMPROOT/on-look' ] || { mv '$TMPROOT/on-look' '$TMPROOT/on-look.ran'; . '$TMPROOT/on-look.ran'; } ;;
*"worktree remove"*) [ ! -f '$TMPROOT/on-remove' ] || { mv '$TMPROOT/on-remove' '$TMPROOT/on-remove.ran'; . '$TMPROOT/on-remove.ran'; } ;;
esac
exec '$(whence -p git)' "\$@"
EOF
# What is on the terminal "faketty": the ids in $TMPROOT/on-tty.
cat > "$BIN/ps" <<EOF
#!/bin/sh
case "\$*" in *"-t faketty") cat '$TMPROOT/on-tty'; exit ;; esac
exec '$(whence -p ps)' "\$@"
EOF
chmod +x "$BIN/tmux" "$BIN/gh" "$BIN/git" "$BIN/ps"
export PATH="$BIN:$PATH"

source "$SCRIPTS/lib/pr-cache.sh"

git init -q --bare remote.git
git init -q main
print -rl -- '*.local' '*.log' '*.tsbuildinfo' next-env.d.ts .coverage '.coverage.*' .eslintcache .DS_Store \
	'node_modules/' '/linked' > main/.gitignore
mkdir -p main/src
print -r -- code > main/src/code
git -C main add -A
git -C main commit -qm init
git -C main remote add origin "$TMPROOT/remote.git"

typeset -i N=0
# member <pane> <worktree> — a live one whose PR is merged.
member() {
	jq -n --arg wt "$2" '{role:"worker", worktree:$wt, spawned_at:1767225600}' > "$MEMBERS/team:$1.json"
}
# worktree — a clean, pushed one with a member in it. Sets WT.
worktree() {
	N=$(( N + 1 ))
	WT="$TMPROOT/wt$N"
	git -C main worktree add -q -b "b$N" "$WT"
	git -C "$WT" push -q origin "b$N" 2>/dev/null
	pr_cache_write "$WT" "b$N" '{"pr_number":50,"state":"OPEN","icons":""}'
	command rm -f "$MEMBERS"/*.json(N)
	member %1 "$WT"
}
# put <file> [content] — in $WT.
put() {
	mkdir -p "$WT/${1:h}"
	print -r -- "${2:-secret-content-$1}" > "$WT/$1"
}
reap() { ( cd "$TMPROOT/main" && "$SCRIPTS/tmux-apex.sh" reap "$@" 2>&1 ) || true }

# held <what> <file...> — the dry run holds for them, and --yes deletes nothing.
held() {
	local what=$1 out file; shift
	out=$(reap)
	contains "$what: held" "team:%1  — HOLD: ignored" "$out"
	for file in "$@"; do contains "$what: names $file" "$file" "$out"; done
	lacks "$what: prints no content" secret-content "$out"
	out=$(reap --yes)
	lacks "$what: not reaped" "Reaped" "$out"
	for file in "$@"; do there "$what: $file stays" "$WT/$file"; done
}
# goes <what> <name...> — offered, the dry run naming those, and removed.
goes() {
	local what=$1 out name; shift
	out=$(reap)
	lacks "$what: not held" "HOLD" "$out"
	for name in "$@"; do contains "$what: the dry run names $name" "$name" "$out"; done
	out=$(reap --yes)
	contains "$what: reaped" "Reaped team:%1" "$out"
	gone "$what: the worktree goes" "$WT"
}

print "\nan ignored file that is only in the worktree"
worktree
put notes.local
put 'src/with space.local'
held "ignored file" notes.local 'src/with space.local'
out=$(reap --yes --force)
contains "--force takes it" "Reaped team:%1" "$out"
gone "--force removes the worktree" "$WT"

print "\nthe main tree has the same file"
print -r -- same > main/config.local
worktree
put config.local same
goes "a copy"
worktree
put config.local different
held "a changed copy" config.local
command rm -f main/config.local

print "\na directory git only collapses"
worktree
put logs/a.log
held "logs/" logs/a.log

print "\ndirectories that a rule names, or that ignore themselves"
worktree
put node_modules/pkg/index.js
put src/node_modules/x
put .venv/.gitignore '# by a tool
*'
put .venv/lib/site
goes "ignored directories" node_modules/ src/node_modules/ .venv/
worktree
put keep/.gitignore '*
!other'
put keep/data
held "a .gitignore with an exception" keep/data
worktree
put data/.gitignore '*'
git -C "$WT" add -f data/.gitignore
git -C "$WT" commit -qm data
git -C "$WT" push -q origin "b$N" 2>/dev/null
put data/big
held "a tracked .gitignore" data/big

# commit_rules <file> <line...> — add them to an ignore file of $WT's branch.
commit_rules() {
	local file=$1; shift
	mkdir -p "$WT/${file:h}"
	print -rl -- "$@" >> "$WT/$file"
	git -C "$WT" add -f "$file"
	git -C "$WT" commit -qm rules
	git -C "$WT" push -q origin "b$N" 2>/dev/null
}

print "\ndirectories that only a wildcard matches"
worktree
commit_rules data/.gitignore '*' '!.gitignore'
put data/sub/big
held "data/.gitignore with *" data/sub/
worktree
commit_rules results/.gitkeep
commit_rules .gitignore '/results/*' '!/results/.gitkeep'
put results/run1/out.csv
held "/results/*" results/run1/
worktree
commit_rules .gitignore '/*' '!/src/' '!/.gitignore'
put notes/plan.md
held "/*" notes/
worktree
commit_rules .gitignore 'deep/**'
put deep/in/side
held "deep/**" deep/in/

print "\nfiles a tool writes again"
worktree
names=(.coverage .coverage.host.1 tsconfig.tsbuildinfo next-env.d.ts .eslintcache src/.DS_Store)
for name in $names; do put "$name"; done
goes "regenerated files" $names
worktree
commit_rules .gitignore '*.pyc' coverage.xml '.pnp.*' '.yarn/*'
names=(src/mod.pyc coverage.xml .pnp.cjs .pnp.loader.mjs .yarn/install-state.gz)
for name in $names; do put "$name"; done
put .yarn/cache/pkg.zip
put .yarn/unplugged/pkg/index.js
goes "Python and Yarn files" $names .yarn/cache/ .yarn/unplugged/
worktree
commit_rules .gitignore coverage.out '.yarn/*' '/tool'
put coverage.out
put tool
put .yarn/other/x
put sub/install-state.gz.local
held "names that are not on the list" coverage.out tool .yarn/other/
worktree
put .coverage
put notes.local
out=$(reap)
contains "one beside a real file still holds for the real one" "HOLD: ignored" "$out"
lacks "and does not hold for itself" "HOLD: ignored file(s) not in the main tree: .coverage" "$out"

print "\nwhat goes with --yes is named"
worktree
put node_modules/pkg/index.js
out=$(reap --yes)
contains "by --yes too" "also deletes, ignored by git: node_modules/" "$out"

print "\nnames that print would read"
worktree
odd='x\n  team:%9  — gone\e[31m.local'
put "$odd"
put 'a\b/a.local'
for flag in "" --yes; do
	out=$(reap $flag)
	contains "$flag: the name is as it is" "$odd" "$out"
	contains "$flag: so is the one with a directory" 'a\b/a.local' "$out"
	lacks "$flag: no line of its own" $'\n  team:%9' "$out"
	lacks "$flag: no escape code" $'\e' "$out"
done
# The same in the line for a member that changed after the list.
worktree; first=$WT
N=$(( N + 1 )); WT="$TMPROOT/wt$N"
git -C main worktree add -q -b "b$N" "$WT"
git -C "$WT" push -q origin "b$N" 2>/dev/null
pr_cache_write "$WT" "b$N" '{"pr_number":50,"state":"OPEN","icons":""}'
member %2 "$WT"
print -r -- "printf x > '$WT/$odd'" > on-kill
out=$(reap --yes)
contains "a kept member's line has the name as it is" "$odd" "$out"
lacks "and no line of its own" $'\n  team:%9' "$out"
command rm -f on-kill.ran

print "\ngit cannot say what is there"
worktree
print -r -- junk > "$(git -C "$WT" rev-parse --absolute-git-dir)/index"
out=$(reap)
contains "holds" "team:%1  — HOLD: could not read git state" "$out"
out=$(reap --yes)
lacks "and is not reaped" "Reaped" "$out"
there "its worktree stays" "$WT"

print "\na link into the main tree"
mkdir -p main/linked
worktree
ln -s "$TMPROOT/main/linked" "$WT/linked"
goes "a link"
there "its target stays" main/linked

print "\nmany of them"
worktree
for i in {1..9}; do put "f$i.local"; done
out=$(reap)
contains "a few, then a count" "f1.local, f2.local, f3.local, f4.local, f5.local and 4 more" "$out"

print "\nuntracked files that git is set not to show"
worktree
git -C main config status.showUntrackedFiles no
put untracked
out=$(reap)
contains "still hold" "HOLD: uncommitted changes" "$out"
git -C main config --unset status.showUntrackedFiles

# The second member's worktree changes while the first is being removed.
for change in ignored untracked commit; do
	print "\n$change work done after the list was made"
	worktree; first=$WT
	N=$(( N + 1 )); WT="$TMPROOT/wt$N"
	git -C main worktree add -q -b "b$N" "$WT"
	git -C "$WT" push -q origin "b$N" 2>/dev/null
	pr_cache_write "$WT" "b$N" '{"pr_number":50,"state":"OPEN","icons":""}'
	member %2 "$WT"
	case $change in
		ignored)   print -r -- "echo work > '$WT/late.local'" > on-kill ;;
		untracked) print -r -- "echo work > '$WT/late'" > on-kill ;;
		commit)    print -r -- "git -C '$WT' commit -q --allow-empty -m late" > on-kill ;;
	esac
	out=$(reap --yes)
	there "$change: the hook ran" on-kill.ran
	contains "$change: the first is reaped" "Reaped team:%1" "$out"
	contains "$change: the second is kept" "Kept team:%2" "$out"
	there "$change: its worktree stays" "$WT"
	there "$change: its record stays" "$MEMBERS/team:%2.json"
	command rm -f on-kill.ran
done

# kept <what> <why> <hook> <command> — the command runs as the member is being
# removed; its worktree, branch and record stay, and reap says why.
kept() {
	local what=$1 why=$2 hook=$3 out
	print -r -- "$4" > "$hook"
	out=$(reap --yes)
	there "$what: the hook ran" "$hook.ran"
	lacks "$what: not reaped" "Reaped" "$out"
	contains "$what: says why" "$why" "$out"
	lacks "$what: does not claim to delete it" "also deletes" "$out"
	there "$what: the worktree stays" "$WT/src/code"
	there "$what: the record stays" "$MEMBERS/team:%1.json"
	contains "$what: the branch stays" "b$N" "$(git -C main branch --list "b$N")"
	lacks "$what: no \$'\\n' in the output" "\$'\\n'" "$out"
	contains "$what: no longer marked as being reaped" null "$(jq -c .reaping "$MEMBERS/team:%1.json")"
	command rm -f "$hook.ran"
}

print "\nwhat is written while the member's own pane closes"
worktree
kept "an ignored file" "ignored file(s) not in the main tree: late.local" on-kill "echo work > '$WT/late.local'"
there "an ignored file: it is still there" "$WT/late.local"
worktree
kept "a tracked file" "uncommitted changes" on-kill "echo work > '$WT/src/code'"
contains "a tracked file: so is the change" work "$(<"$WT/src/code")"
worktree
kept "a commit" "its HEAD moved" on-kill "git -C '$WT' commit -q --allow-empty -m late"
worktree
git -C "$WT" update-index --skip-worktree src/code
kept "a hidden change" "that git status hides: src/code" on-kill "echo work > '$WT/src/code'"
worktree
print -r -- "echo work > '$WT/late.local'" > on-kill
out=$(reap --yes --force)
contains "--force takes what came late" "Reaped team:%1" "$out"
gone "--force: and the worktree" "$WT"
command rm -f on-kill.ran

# agent <what it does on the hangup> — a process that stands for what runs in the
# pane: closing the pane signals it and does not wait. Sets AGENT.
# One that is never signalled ends after 30s, as after a killed run: a few times
# what a check needs.
LIVE='i=0; while [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done'
agent() {
	command rm -f ready
	sh -c "trap '$1' HUP; : > '$TMPROOT/ready'; $LIVE" >/dev/null 2>&1 &
	AGENT=$!
	until [[ -e ready ]]; do sleep 0.05; done
	print -r -- "$AGENT none" > pane-pid
}
no_agent() {
	kill -KILL $AGENT 2>/dev/null || true
	wait $AGENT 2>/dev/null || true
	command rm -f pane-pid ready
}

print "\nwhat the agent writes after kill-pane has returned"
for change in ignored tracked hidden; do
	worktree
	case $change in
		ignored) file=late.local why="ignored file(s) not in the main tree: late.local" ;;
		tracked) file=src/code why="uncommitted changes" ;;
		hidden)  file=src/code why="that git status hides: src/code"
		         git -C "$WT" update-index --skip-worktree src/code ;;
	esac
	agent "sleep 0.5; echo work > \"$WT/$file\"; exit"
	kept "$change, late" "$why" on-kill "kill -HUP $AGENT"
	contains "$change, late: the work is there" work "$(<"$WT/$file")"
	no_agent
done
worktree
sh -c "sh -c 'trap \"sleep 0.5; echo work > \\\"$WT/late.local\\\"; exit\" HUP; : > \"$TMPROOT/ready\"; $LIVE' & echo \$! > '$TMPROOT/child'; trap 'exit' HUP; wait" >/dev/null 2>&1 &
AGENT=$!
until [[ -e ready && -s child ]]; do sleep 0.05; done
print -r -- "$AGENT none" > pane-pid
kept "from below the pane's process" "late.local" on-kill "kill -HUP $AGENT $(<child)"
no_agent
command rm -f child

worktree
agent ""
kept "a process that does not end" "a process from its pane still runs (pid $AGENT" on-kill "kill -HUP $AGENT"
no_agent

worktree
agent "exit"
print -r -- "kill -HUP $AGENT" > on-kill
out=$(reap --yes)
contains "a process that ends: reaped" "Reaped team:%1" "$out"
no_agent
command rm -f on-kill.ran

# outlived — reap closes the pane of a member, and its process goes on.
outlived() {
	agent ""
	print -r -- "jq -c .closed_procs '$MEMBERS/team:%1.json' > '$TMPROOT/noted'; : > '$TMPROOT/closed'; kill -HUP $AGENT" > on-kill
	out=$(reap --yes)
	contains "$1: kept the first time" "a process from its pane still runs (pid $AGENT)" "$out"
	command rm -f on-kill.ran
}

print "\nreap is run again while a process of the closed pane still runs"
worktree
member %2 "$WT"
outlived "again"
contains "its id was noted before the pane was closed" "\"$AGENT " "$(<noted)"
out=$(reap)
contains "the dry run holds the member, and says for what" \
	"team:%1  — HOLD: a process from a closed pane of its worktree still runs (pid $AGENT): run reap again once it has ended" "$out"
contains "and the other one of that worktree" "team:%2  — HOLD: a process from a closed pane of its worktree still runs (pid $AGENT)" "$out"
out=$(reap --yes)
lacks "--yes reaps neither" "Reaped" "$out"
there "the worktree stays" "$WT/src/code"
contains "so does the branch" "b$N" "$(git -C main branch --list "b$N")"
there "and the record" "$MEMBERS/team:%1.json"
no_agent
out=$(reap --yes)
contains "once it has ended: reaped" "Reaped team:%1" "$out"
contains "and the other one" "Reaped team:%2" "$out"
gone "the worktree goes" "$WT"
command rm -f closed noted

worktree
outlived "--force"
out=$(reap --yes --force)
contains "--force: does not wait for it" "Reaped team:%1" "$out"
no_agent
command rm -f closed noted

print "\nanother reap closes the pane while this one asks the remote"
worktree
agent ""
# What the other one does: it notes the process, and closes the pane. In the second
# look at the member, which has asked for such processes by then.
print -r -- "jq --arg p '$AGENT ' '.closed_procs = [\$p]' '$MEMBERS/team:%1.json' > '$TMPROOT/edited'
mv '$TMPROOT/edited' '$MEMBERS/team:%1.json'
: > '$TMPROOT/closed'" > second
print -r -- "mv '$TMPROOT/second' '$TMPROOT/on-remote'" > on-remote
out=$(reap --yes)
there "the other one was there" closed
contains "kept" "Kept team:%1 — a process from a closed pane of its worktree still runs (pid $AGENT)" "$out"
there "the worktree stays" "$WT/src/code"
there "and the record" "$MEMBERS/team:%1.json"
no_agent
command rm -f closed on-remote.ran
contains "once it has ended: reaped" "Reaped team:%1" "$(reap --yes)"

print "\nthe manager goes into the worktree while the remote is asked"
for flag in "" --force; do
	worktree
	print -r -- "echo '$WT/src' > '$TMPROOT/manager-at'" > on-kill
	out=$(reap --yes $flag)
	contains "$flag: kept" "Kept team:%1 — the manager is in its worktree now" "$out"
	there "$flag: the worktree stays" "$WT/src/code"
	command rm -f manager-at on-kill.ran
done

print "\n--force, and git does not remove the worktree"
worktree
# Locked as git starts, so that it is git that fails: reap holds one locked before.
print -r -- "git -C '$TMPROOT/main' worktree lock '$WT'" > on-remove
agent ""
print -r -- "kill -HUP $AGENT; : > '$TMPROOT/closed'" > on-kill
contains "kept" "Kept team:%1" "$(reap --yes --force)"
git -C main worktree unlock "$WT"
command rm -f on-remove.ran
out=$(reap --yes)
contains "the next one knows of the process" "a process from a closed pane of its worktree still runs (pid $AGENT)" "$out"
there "the worktree stays" "$WT/src/code"
no_agent
command rm -f closed on-kill.ran

print "\nits id was given to another process"
worktree
outlived "another one"
# The same id, and not the time that one was started.
jq '.closed_procs = [(.closed_procs // [])[] | sub(" .*"; " 1")]' "$MEMBERS/team:%1.json" > edited
mv edited "$MEMBERS/team:%1.json"
goes "a process that is not the one of the pane"
no_agent
command rm -f closed noted

print "\na member of another manager is at work in the worktree"
worktree
other="$XDG_CACHE_HOME/tmux-delta/apex/other/members"
mkdir -p "$other"
member %2 "$WT"
mv "$MEMBERS/team:%2.json" "$other/"
agent ""
print -r -- "kill -HUP $AGENT" > on-kill
out=$(reap --yes)
contains "the one that is done keeps its record while its process runs" \
	"Kept team:%1 — a process from its pane still runs (pid $AGENT)" "$out"
contains "with the process" "\"$AGENT " "$(jq -c .closed_procs "$MEMBERS/team:%1.json")"
no_agent
out=$(reap --yes)
contains "then it is reaped" "Reaped team:%1" "$out"
contains "without the worktree" "Kept the worktree of team:%1: team:%2 is using it." "$out"
there "which stays" "$WT/src/code"
command rm -f on-kill.ran "$other/team:%2.json"

print "\na reap that was stopped before it closed the pane"
worktree
agent "exit"
jq --arg p "$AGENT " '.closed_procs = [$p]' "$MEMBERS/team:%1.json" > edited
mv edited "$MEMBERS/team:%1.json"
print -r -- "kill -HUP $AGENT" > on-kill
goes "its pane is open, and closing it ends the process"
there "the pane was closed" on-kill.ran
no_agent
command rm -f on-kill.ran

print "\nthe id of a process cannot be saved"
if [[ $EUID == 0 ]]; then
	print "  skipped: this user writes everywhere"
else
	worktree
	agent ""
	chmod 555 "$MEMBERS"
	print -r -- "kill -HUP $AGENT" > on-kill
	out=$(APEX_LOCK_WAIT=0 reap --yes)
	chmod 755 "$MEMBERS"
	contains "kept" "a process from its pane still runs (pid $AGENT)" "$out"
	contains "and says that the next run will not know" "its id could not be saved" "$out"
	there "the worktree stays" "$WT/src/code"
	no_agent
	command rm -f on-kill.ran
fi

print "\nwhere there is no /proc"
() {
	local fn
	for fn in _proc_stat _proc_starts _procs_left; do
		eval "$(awk "/^$fn\\(\\)/,/^}/" "$SCRIPTS/tmux-apex.sh" | sed 's|/proc/|/nonexistent/|g')"
	done
	agent ""
	local entry=$(_proc_starts $AGENT)
	[[ $entry == "$AGENT "*:*:* ]] && ok "the time is the one of ps" || bad "the time is the one of ps" "${(qqq)entry}"
	[[ $(_procs_left "$entry") == $AGENT ]] && ok "it still runs" || bad "it still runs" "not found by ${(qqq)entry}"
	[[ $(TZ=Asia/Tokyo _procs_left "$entry") == $AGENT ]] && ok "in another time zone too" \
		|| bad "in another time zone too" "not found by ${(qqq)entry}"
	[[ -z $(_procs_left "$AGENT Thu Jan  1 00:00:00 1970") ]] && ok "one from another time does not" \
		|| bad "one from another time does not" "found"
	[[ $(_procs_left "$AGENT ") == $AGENT ]] && ok "one of an unknown time counts as running" \
		|| bad "one of an unknown time counts as running" "not found"
	no_agent
	[[ -z $(_procs_left "$entry") ]] && ok "it has ended" || bad "it has ended" "still found"
}

# on_tty <folder> [below] — a process in a session of its own, in that folder, which
# ps lists with the pane's terminal, as it does for one in a sandbox that has a
# terminal with the same number. With `below`, one that the pane's process started.
on_tty() {
	command rm -f other
	if [[ -n ${2:-} ]]; then
		sh -c "cd '$1' && setsid sh -c 'trap \"\" HUP; echo \$\$ > \"$TMPROOT/other\"; $LIVE' & trap 'exit' HUP; : > '$TMPROOT/ready'; wait" >/dev/null 2>&1 &
		AGENT=$!
	else
		agent "exit"
		( cd "$1" && exec setsid sh -c "echo \$\$ > '$TMPROOT/other'; $LIVE" ) >/dev/null 2>&1 &
	fi
	until [[ -s other ]]; do sleep 0.05; done
	OTHER=$(<other)
	print -rl -- $AGENT $OTHER > on-tty
	print -r -- "$AGENT /dev/faketty" > pane-pid
}
no_tty() {
	kill -KILL $OTHER 2>/dev/null || true
	no_agent
	command rm -f on-tty other on-kill.ran
}

print "\na process on another terminal with the same number"
if [[ ! -r /proc/self/stat ]] || (( ! $+commands[setsid] )); then
	print "  skipped: no /proc, or no setsid"
else
worktree
on_tty "$TMPROOT"
print -r -- "kill -HUP $AGENT" > on-kill
out=$(reap --yes)
contains "is not one of the pane" "Reaped team:%1" "$out"
kill -0 $OTHER 2>/dev/null && ok "and still runs" || bad "and still runs" "it has ended"
no_tty
worktree
on_tty "$WT/src"
kept "one that works in the worktree" "a process from its pane still runs (pid $OTHER)" on-kill "kill -HUP $AGENT"
no_tty
worktree
on_tty "$TMPROOT" below
kept "one below the pane's process" "a process from its pane still runs (pid $OTHER)" on-kill "kill -HUP $AGENT"
no_tty
fi

print "\nwhat appears after the last look is not named"
worktree
print -r -- "echo 'echo work > \"$WT/late.local\"' > '$TMPROOT/on-look'" > on-kill
out=$(reap --yes)
there "the file came" on-look.ran
lacks "not named as if it were seen" "also deletes" "$out"
command rm -f on-kill.ran on-look.ran

print "\na pair, and the first writes as its pane closes"
for change in ignored tracked; do
	worktree
	member %2 "$WT"
	case $change in
		ignored) print -r -- "echo work > '$WT/late.local'" > on-kill ;;
		tracked) print -r -- "echo work > '$WT/src/code'" > on-kill ;;
	esac
	out=$(reap --yes)
	contains "$change: the first is kept" "Kept team:%1 — its worktree changed" "$out"
	there "$change: its record stays" "$MEMBERS/team:%1.json"
	there "$change: so does the second's" "$MEMBERS/team:%2.json"
	there "$change: and the worktree" "$WT/src/code"
	lacks "$change: neither is reaped" "Reaped" "$out"
	command rm -f on-kill.ran
done

print "\na pair, and the first is kept once its pane has closed"
for change in running commit; do
	worktree
	member %2 "$WT"
	case $change in
		running) agent ""; print -r -- "kill -HUP $AGENT" > on-kill ;;
		commit)  print -r -- "git -C '$WT' commit -q --allow-empty -m late && git -C '$WT' push -q origin 'b$N' 2>/dev/null" > on-kill ;;
	esac
	out=$(reap --yes)
	contains "$change: the second is kept for the first" "Kept team:%2 — it has the same worktree as team:%1" "$out"
	lacks "$change: neither is reaped" "Reaped" "$out"
	there "$change: the worktree stays" "$WT/src/code"
	contains "$change: the branch stays" "b$N" "$(git -C main branch --list "b$N")"
	there "$change: the first's record" "$MEMBERS/team:%1.json"
	there "$change: the second's record" "$MEMBERS/team:%2.json"
	[[ $change != running ]] || no_agent
	command rm -f on-kill.ran
done

print "\na pair, and the second is kept after the first has gone"
worktree
member %2 "$WT"
# The first close arms the second.
print -r -- "echo \"echo work > '$WT/late.local'\" > '$TMPROOT/on-kill'" > on-kill
out=$(reap --yes)
contains "the first is reaped" "Reaped team:%1" "$out"
contains "the second is kept" "Kept team:%2 — its worktree changed" "$out"
there "its file stays" "$WT/late.local"
there "its record stays" "$MEMBERS/team:%2.json"
contains "the branch stays" "b$N" "$(git -C main branch --list "b$N")"
command rm -f on-kill.ran

print "\na pair, and git cannot remove the worktree"
worktree
member %2 "$WT"
print -r -- "git -C '$TMPROOT/main' worktree lock '$WT'" > on-remove
out=$(reap --yes)
contains "the second is kept" "Kept team:%2 — its record" "$out"
there "the worktree stays" "$WT/src/code"
there "its record stays" "$MEMBERS/team:%2.json"
git -C main worktree unlock "$WT"
command rm -f on-remove.ran

print "\nwhat is written as git removes the worktree"
worktree
kept "a late tracked change" "contains modified or untracked files" on-remove "echo work > '$WT/src/code'"
worktree
git -C main config status.showUntrackedFiles no
kept "a late untracked file, not shown" "contains modified or untracked files" on-remove "echo work > '$WT/late'"
there "a late untracked file: it is still there" "$WT/late"
git -C main config --unset status.showUntrackedFiles

print "\nchanges that git status is told to hide"
for flag in skip-worktree assume-unchanged; do
	worktree
	git -C "$WT" update-index --$flag src/code
	print -r -- secret-content > "$WT/src/code"
	out=$(reap)
	contains "$flag: held" "team:%1  — HOLD: changed file(s) that git status hides: src/code" "$out"
	lacks "$flag: prints no content" secret-content "$out"
	out=$(reap --yes)
	lacks "$flag: not reaped" "Reaped" "$out"
	there "$flag: the file stays" "$WT/src/code"
	out=$(reap --yes --force)
	contains "$flag: --force names it" "also deletes changes that git status hides: src/code" "$out"
	gone "$flag: --force removes it" "$WT"
done
worktree
git -C "$WT" update-index --skip-worktree src/code
goes "marked and unchanged"
worktree
git -C "$WT" update-index --assume-unchanged src/code
command rm -f "$WT/src/code"
goes "marked and not there"
worktree
git -C "$WT" sparse-checkout set --no-cone '/*' '!/src/'
[[ ! -e $WT/src/code ]] || bad "a sparse checkout: set up" "src/code is still there"
goes "a sparse checkout"
print -r -- same > main/src/code
worktree
git -C "$WT" update-index --skip-worktree src/code
print -r -- same > "$WT/src/code"
goes "marked, and the main tree has it"
git -C main checkout -q -- src/code
# One line ending in the repository, and another by the rules for new files.
worktree
printf 'a\r\nb\r\n' > "$WT/dos.txt"
git -C "$WT" add dos.txt
git -C "$WT" commit -qm crlf
commit_rules .gitattributes '* text=auto'
git -C "$WT" update-index --skip-worktree dos.txt
goes "marked, with CRLF in the repository too"
worktree
git -C "$WT" merge -q --ff-only "$(git -C main rev-parse "origin/b$(( N - 1 ))")"
git -C "$WT" push -q origin "b$N" 2>/dev/null
git -C "$WT" update-index --skip-worktree dos.txt
printf 'a\r\nc\r\n' > "$WT/dos.txt"
contains "the same one, changed: held" "that git status hides: dos.txt" "$(reap)"
ln -s code main/src/link
git -C main add src/link
git -C main commit -qm link
git -C main push -q origin HEAD 2>/dev/null
worktree
git -C "$WT" update-index --skip-worktree src/link
goes "a marked link, unchanged"
worktree
git -C "$WT" update-index --skip-worktree src/link
ln -sfn elsewhere "$WT/src/link"
out=$(reap)
contains "a marked link, changed: held" "that git status hides: src/link" "$out"

print "\na directory that cannot be read"
worktree
mkdir "$WT/closed"
chmod 000 "$WT/closed"
if [[ -r $WT/closed ]]; then
	print "  skipped: this user reads every directory"
	chmod 755 "$WT/closed"
else
	out=$(reap)
	contains "held" "team:%1  — HOLD: directories that cannot be read: closed/" "$out"
	out=$(reap --yes)
	lacks "not reaped" "Reaped" "$out"
	there "nothing of it is removed" "$WT/src/code"
	[[ ! -d $WT/closed ]] || chmod 755 "$WT/closed"
	worktree
	kept "one made late" "directories that cannot be read: closed/" on-kill "mkdir '$WT/closed' && chmod 000 '$WT/closed'"
	[[ ! -d $WT/closed ]] || chmod 755 "$WT/closed"
fi

# shut — a directory in $WT, in an ignored one, that this user cannot empty.
shut() {
	put node_modules/pkg/ro/file
	chmod 555 "$WT/node_modules/pkg/ro"
}
listed() { git -C main worktree list --porcelain | grep -qxF "worktree $WT" }
stuck='this user cannot delete what is in node_modules/pkg/ro/'
no_git='git has it as a worktree, but the .git in its folder is gone or leads elsewhere, as when a disk is not mounted'

print "\na directory that cannot be emptied"
if [[ $EUID == 0 ]]; then
	print "  skipped: this user can delete everything"
else
	worktree
	shut
	print ": a pane was closed" > on-kill
	for flags in "" --yes "--yes --force"; do
		out=$(reap ${=flags})
		contains "reap $flags: kept, with its name" "team:%1  — KEPT: $stuck" "$out"
		lacks "reap $flags: not reaped" "Reaped" "$out"
		listed && ok "reap $flags: git still has the worktree" || bad "reap $flags: git still has the worktree" "it is off the list"
	done
	there "no pane was closed" on-kill
	command rm -f on-kill
	put notes.local
	out=$(reap)
	contains "with a file that holds it, both are named" \
		"HOLD: ignored file(s) not in the main tree: notes.local, $stuck" "$out"
	command rm -f "$WT/notes.local"
	chmod 755 "$WT/node_modules/pkg/ro"
	goes "once it can be" node_modules/
	worktree
	mkdir -p "$WT/node_modules/empty"
	chmod 555 "$WT/node_modules/empty"
	goes "an empty one with no right to write"
	worktree
	kept "one made late" "$stuck" on-kill "mkdir -p '$WT/node_modules/pkg/ro'; : > '$WT/node_modules/pkg/ro/file'; chmod 555 '$WT/node_modules/pkg/ro'"
	chmod 755 "$WT/node_modules/pkg/ro"
	worktree
	print -r -- "mkdir -p '$WT/node_modules/pkg/ro'; : > '$WT/node_modules/pkg/ro/file'; chmod 555 '$WT/node_modules/pkg/ro'" > on-kill
	out=$(reap --yes --force)
	contains "one made late, --force: kept" "Kept team:%1 — $stuck" "$out"
	listed && ok "one made late, --force: git still has the worktree" \
		|| bad "one made late, --force: git still has the worktree" "it is off the list"
	chmod 755 "$WT/node_modules/pkg/ro"
	command rm -f on-kill.ran

	print "\na folder that is no worktree of git's any more"
	worktree
	shut
	! git -C main worktree remove "$WT" 2>/dev/null || bad "git fails to remove it" "it did not"
	there "its folder is still there" "$WT"
	: > closed
	for flags in "" --yes "--yes --force"; do
		out=$(reap ${=flags})
		contains "reap $flags: says what it is" "team:%1  — KEPT: git does not have $WT as a worktree any more" "$out"
		contains "reap $flags: that it can hold work" "can still be the whole worktree, with work that was never committed" "$out"
		contains "reap $flags: and what to do" "Once nothing in it is needed, delete the folder yourself and run reap again." "$out"
		lacks "reap $flags: not reaped" "Reaped" "$out"
	done
	command rm -f "$WT/.git"
	contains "the same with no .git in it" "KEPT: git does not have $WT as a worktree any more" "$(reap --yes)"
	chmod 755 "$WT/node_modules/pkg/ro"
	command rm -rf "${WT:?}"
	contains "once the folder is gone: reaped" "Reaped team:%1" "$(reap --yes)"
	command rm -f closed
fi
worktree
mv "$WT/.git" dot-git
: > closed
listed && ok "a worktree without its .git: git still has it" || bad "a worktree without its .git: git still has it" "off the list"
for flags in "" --yes; do
	out=$(reap $flags)
	contains "a worktree without its .git, reap $flags: held" "HOLD: could not read git state, $no_git" "$out"
	lacks "a worktree without its .git, reap $flags: nobody is told to delete it" "delete the folder" "$out"
done
contains "a worktree without its .git, --force: kept" "KEPT: $no_git: put that right, then run reap again" "$(reap --yes --force)"
mv dot-git "$WT/.git"
command rm -f closed
goes "once it is back"
worktree
print -r -- "gitdir: $TMPROOT/moved/.git/worktrees/wt$N" > "$WT/.git"
: > closed
out=$(reap)
contains "a repository that is not where it was: held" "HOLD: could not read git state" "$out"
lacks "and nobody is told to delete the folder" "delete the folder" "$out"
command rm -f closed

print "\na submodule"
git init -q subrepo
git -C subrepo commit -q --allow-empty -m sub
# with_submodule — one in $WT, committed and pushed.
with_submodule() {
	git -C "$WT" -c protocol.file.allow=always submodule --quiet add "$TMPROOT/subrepo" lib/sub
	git -C "$WT" commit -qm submodule
	git -C "$WT" push -q origin "b$N" 2>/dev/null
}
worktree
with_submodule
print ": a pane was closed" > on-kill
for flags in "" --yes; do
	out=$(reap $flags)
	contains "reap $flags: held, with its name" \
		"team:%1  — HOLD: submodule(s) checked out, and reap does not look for work in them: lib/sub" "$out"
	lacks "reap $flags: not reaped" "Reaped" "$out"
done
there "no pane was closed" on-kill
command rm -f on-kill
out=$(reap --yes --force)
contains "--force names it" "also deletes submodule(s), with any work that is only there: lib/sub" "$out"
contains "--force takes it" "Reaped team:%1" "$out"
gone "--force: the worktree goes" "$WT"

print "\n--force takes no more than before where there is no submodule"
worktree
with_submodule; first=$WT
N=$(( N + 1 )); WT="$TMPROOT/wt$N"
git -C main worktree add -q -b "b$N" "$WT"
git -C "$WT" push -q origin "b$N" 2>/dev/null
pr_cache_write "$WT" "b$N" '{"pr_number":50,"state":"OPEN","icons":""}'
member %2 "$WT"
print -r -- work > "$WT/src/code"
print -r -- work > "$WT/new"
print -r -- junk > "$(git -C "$WT" rev-parse --absolute-git-dir)/index"
out=$(reap --yes --force)
contains "the one before has a submodule: reaped" "Reaped team:%1" "$out"
gone "and its worktree goes" "$first"
contains "a damaged index: kept" "Kept team:%2" "$out"
contains "a damaged index: the change is there" work "$(<"$WT/src/code")"
there "a damaged index: the new file too" "$WT/new"
worktree
print -r -- "echo work > '$WT/late'" > on-remove
contains "a file that comes as git starts: kept" "contains modified or untracked files" "$(reap --yes --force)"
there "a file that comes as git starts: it is still there" "$WT/late"
command rm -f on-remove.ran
# git does not look itself where it is forced, for a submodule. So gwtrm has to.
worktree
with_submodule
print -r -- work > "$WT/new"
print -r -- "echo junk > '$(git -C "$WT" rev-parse --absolute-git-dir)/index'" > on-forced
contains "a submodule, and an index damaged after the last look: kept" "Kept team:%1" "$(reap --yes --force)"
there "a submodule and a damaged index: git was to be forced" on-forced.ran
there "a submodule and a damaged index: the new file is there" "$WT/new"
command rm -f on-forced.ran

print "\na submodule that is not checked out"
worktree
with_submodule
git -C "$WT" submodule --quiet deinit --all
contains "no longer checked out, but its repository is there: held" "HOLD: submodule(s) checked out" "$(reap)"
worktree
git -C "$WT" merge -q --ff-only "b$(( N - 1 ))"
git -C "$WT" push -q origin "b$N" 2>/dev/null
goes "a submodule that was never checked out"
worktree
kept "one checked out late" "submodule(s) checked out" on-kill \
	"git -C '$WT' -c protocol.file.allow=always submodule --quiet add '$TMPROOT/subrepo' lib/sub; git -C '$WT' commit -qm late"

print "\na worktree that stays for a member at work in it"
# The first has died, the PR is open, and the second goes on.
for what in folder submodule leftover; do
	worktree
	member %2 "$WT"
	case $what in
		folder)    shut ;;
		submodule) with_submodule ;;
		leftover)  command rm -f "$WT/.git"; git -C main worktree prune ;;
	esac
	: > closed-1
	: > open
	flags=(--yes)
	# git says nothing about a folder that is no worktree.
	[[ $what != leftover ]] || flags+=(--force)
	out=$(reap $flags)
	contains "$what: the dead one is reaped" "Reaped team:%1" "$out"
	contains "$what: and the worktree stays" "Kept the worktree of team:%1: team:%2 is using it." "$out"
	there "$what: with all that is in it" "$WT/src/code"
	there "$what: and the record of the other" "$MEMBERS/team:%2.json"
	command rm -f closed-1 open
	[[ $what != folder ]] || chmod 755 "$WT/node_modules/pkg/ro"
done
if [[ $EUID != 0 ]]; then
	worktree
	member %2 "$WT"
	shut
	print ": a pane was closed" > on-kill
	out=$(reap --yes)
	contains "both are done, so it would go: the first is kept" "team:%1  — KEPT: $stuck" "$out"
	contains "and the second" "team:%2  — KEPT: $stuck" "$out"
	there "with their panes" on-kill
	command rm -f on-kill
	chmod 755 "$WT/node_modules/pkg/ro"
fi

# unchanged <what> <out> — nothing was closed, removed or unlocked.
unchanged() {
	lacks "$1: not reaped" "Reaped" "$2"
	there "$1: the worktree stays" "$WT/src/code"
	there "$1: and the record" "$MEMBERS/team:%1.json"
	contains "$1: and the branch" "b$N" "$(git -C main branch --list "b$N")"
}
lock_of() { print -r -- "$(git -C "$WT" rev-parse --absolute-git-dir)/locked" }

print "\na locked worktree"
worktree
git -C main worktree lock --reason $'on the \e[31mdisk\nin the drawer' "$WT"
locked="the worktree is locked (on the  [31mdisk in the drawer): if it need not be, unlock it with \`git -C '$WT' worktree unlock '$WT'\`"
print ": a pane was closed" > on-kill
for flags in "" --yes "--yes --force"; do
	out=$(reap ${=flags})
	contains "reap $flags: kept, with git's reason" "team:%1  — KEPT: $locked, then run reap again" "$out"
	unchanged "reap $flags" "$out"
	there "reap $flags: still locked" "$(lock_of)"
done
there "no pane was closed" on-kill
command rm -f on-kill
put notes.local
contains "with a file that holds it, both are named" \
	"HOLD: ignored file(s) not in the main tree: notes.local, $locked" "$(reap)"
command rm -f "$WT/notes.local"
git -C main worktree unlock "$WT"
goes "once unlocked"
worktree
git -C main worktree lock "$WT"
contains "locked with no reason" "the worktree is locked (no reason given)" "$(reap)"
git -C main worktree unlock "$WT"
for flags in --yes "--yes --force"; do
	worktree
	print -r -- "git -C '$TMPROOT/main' worktree lock --reason late '$WT'" > on-kill
	out=$(reap ${=flags})
	contains "locked after the list, $flags: kept" "Kept team:%1 — the worktree is locked (late)" "$out"
	unchanged "locked after the list, $flags" "$out"
	command rm -f on-kill.ran
	git -C main worktree unlock "$WT"
done
worktree
member %2 "$WT"
git -C main worktree lock "$WT"
: > closed-1
: > open
out=$(reap --yes)
contains "a member at work in it: the dead one still goes" "Reaped team:%1" "$out"
there "a member at work in it: the worktree stays" "$WT/src/code"
there "a member at work in it: still locked" "$(lock_of)"
command rm -f closed-1 open
git -C main worktree unlock "$WT"

# Stubbed: mounting takes root, and no user namespace may do it here or in CI.
print "\nsomething mounted in the worktree"
# mounts <path> ... — as Linux lists them, with a space as \040.
mounts() {
	local at
	for at in / "$TMPROOT" "$@"; do
		print -r -- "36 35 98:0 / ${at// /\\040} rw,noatime master:1 - ext3 /dev/root rw"
	done > mountinfo
}
export APEX_MOUNTINFO="$TMPROOT/mountinfo"
worktree
put 'node_modules/a mount/file'
print ": a pane was closed" > on-kill
for at in 'node_modules/a mount' ./; do
	if [[ $at == ./ ]]; then mounts "$WT"; else mounts "$WT/$at"; fi
	for flags in "" --yes "--yes --force"; do
		out=$(reap ${=flags})
		contains "$at, reap $flags: kept" "team:%1  — KEPT: something is mounted at $at, which git would delete from" "$out"
		unchanged "$at, reap $flags" "$out"
	done
done
there "no pane was closed" on-kill
there "what is mounted is there" "$WT/node_modules/a mount/file"
command rm -f on-kill
mounts "${WT}x" "${WT}x/in"
goes "a mount beside it, with a name that begins alike"
worktree
mounts
print -r -- "echo '36 35 98:0 / $WT/src rw - tmpfs tmpfs rw' >> '$TMPROOT/mountinfo'" > on-kill
out=$(reap --yes --force)
contains "mounted after the list: kept" "Kept team:%1 — something is mounted at src" "$out"
unchanged "mounted after the list" "$out"
command rm -f on-kill.ran mountinfo
unset APEX_MOUNTINFO
if [[ -r /proc/self/mountinfo ]]; then
	# The real list: / is on it, and a worktree is not.
	goes "with the system's own list"
fi

print "\nwhich ignore rules name a directory"
() {
	eval "$(awk '/^_names_directory\(\)/,/^}/' "$SCRIPTS/tmux-apex.sh")"
	local rule want got
	for want rule in \
		no '/data/[^/]*' no '/data/[!/]*' no '/data/[!./]*' no '/data/[^.]*' \
		no '/data/[a-z]*' no '/data/[[:alpha:]]*/' no '/data/[]a]*' \
		yes 'node_modules/' yes '[Bb]in/' yes '[Oo][Uu][Tt]/' yes '/app/\[id]/' \
		yes '/data/run[0-9]' yes '[Bb]uild*/'; do
		got=no
		! _names_directory "$rule" || got=yes
		[[ $got == $want ]] && ok "$rule: $want" || bad "$rule" "names a directory: $got, expected $want"
	done
}

print "\na branch that moved after the last look"
worktree
print -r -- "git -C '$WT' commit -q --allow-empty -m late" > on-remove
out=$(reap --yes)
there "the commit was made" on-remove.ran
contains "reaped, and says the branch stays" "Branch kept: b$N is not at" "$out"
contains "the commit is on it" late "$(git -C main log -1 --format=%s "b$N")"
command rm -f on-remove.ran
worktree
git -C "$WT" config "branch.b$N.description" x
goes "a branch that did not move"
[[ -z $(git -C main branch --list "b$N") ]] && ok "its branch goes" || bad "its branch goes" "b$N is there"
[[ -z $(git -C main config --get "branch.b$N.description" || true) ]] && ok "and its config" || bad "and its config" "still set"

print "\na clean pair goes in one run"
worktree
member %2 "$WT"
out=$(reap --yes)
contains "the first is reaped" "Reaped team:%1" "$out"
contains "and the second" "Reaped team:%2" "$out"
gone "the worktree goes" "$WT"

print "\nrules with brackets"
worktree
commit_rules .gitignore '/data/[^.]*'
put data/run.1/out
held "/data/[^.]*" data/run.1/
worktree
commit_rules .gitignore '/data/[[:alpha:]]*/'
put data/run/out
held "/data/[[:alpha:]]*/" data/run/
worktree
commit_rules .gitignore '/data/[^/]*'
put data/run.1/out
held "/data/[^/]*" data/run.1/
worktree
commit_rules .gitignore '/data/[!./]*'
put data/run.1/out
held "/data/[!./]*" data/run.1/
worktree
commit_rules .gitignore '[Bb]in/' '[Oo][Uu][Tt]/' '/app/\[id]/'
put bin/tool
put OUT/x
put 'app/[id]/x'
goes "names with brackets" bin/ OUT/ 'app/[id]/'

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
