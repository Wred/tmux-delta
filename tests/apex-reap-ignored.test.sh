#!/usr/bin/env zsh
# What `reap` deletes along with a worktree (issue #140): ignored files hold the
# member unless nothing is lost with them, and each member is judged again right
# before it is removed.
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

# $TMPROOT/on-kill runs once, when a pane is first closed.
cat > "$BIN/tmux" <<EOF
#!/bin/sh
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
cat > "$BIN/gh" <<'EOF'
#!/bin/sh
case "$*" in
"pr view "*) echo '{"state":"MERGED","closedAt":"2026-02-01T00:00:00Z"}' ;;
*) exit 1 ;;
esac
EOF
# $TMPROOT/on-remove runs once, when git is about to remove a worktree.
cat > "$BIN/git" <<EOF
#!/bin/sh
case "\$*" in
*"ls-files -v"*) [ ! -f '$TMPROOT/on-look' ] || { mv '$TMPROOT/on-look' '$TMPROOT/on-look.ran'; . '$TMPROOT/on-look.ran'; } ;;
*"worktree remove"*) [ ! -f '$TMPROOT/on-remove' ] || { mv '$TMPROOT/on-remove' '$TMPROOT/on-remove.ran'; . '$TMPROOT/on-remove.ran'; } ;;
esac
exec '$(whence -p git)' "\$@"
EOF
chmod +x "$BIN/tmux" "$BIN/gh" "$BIN/git"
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
git -C main worktree lock "$WT"
out=$(reap --yes)
contains "the second is kept" "Kept team:%2 — its record" "$out"
there "the worktree stays" "$WT/src/code"
there "its record stays" "$MEMBERS/team:%2.json"
git -C main worktree unlock "$WT"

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
