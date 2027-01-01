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
display-message) echo manager ;;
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
chmod +x "$BIN/tmux" "$BIN/gh"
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

print "\n$PASS passed, $FAIL failed"
(( FAIL == 0 ))
