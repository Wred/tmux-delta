#!/usr/bin/env zsh
# A picker row is one line and its key ends at a tab (issue #182): a folder with
# a tab or a newline in its name is in no list, and is never taken for the folder
# beside it that has the shorter name.
#
# Runs the real picker against real folders, worktrees and a tmux server of its
# own, whose socket is in this suite's temp folder. fzf and gh are stubbed.
#
# Run: tests/row-paths.test.sh
source "${0:A:h}/lib/hermetic.zsh"

emulate -L zsh
setopt no_unset

ROOT_DIR=${0:A:h:h}
PICKER=$ROOT_DIR/scripts/tmux-picker.sh

typeset -i PASS=0 FAIL=0
ok()  { print -r -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -ru2 -- "  FAIL $1"; print -ru2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq()  { [[ $2 == "$3" ]] && ok "$1" || bad "$1" "expected: ${(qqq)2} got: ${(qqq)3}" }
there() { [[ -e $2 ]] && ok "$1" || bad "$1" "gone: $2" }

T=$(mktemp -d "$TMPDIR/rp.XXXXXX") || exit 1
T=${T:A}
[[ $T == ${TMPDIR:A}/rp.?????? ]] || exit 1
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export XDG_CACHE_HOME=$T/cache
export TMUX_SESSIONIZER_SEARCH_DIRS=$T/work TMUX_SESSIONIZER_EXTRA_DIRS=$T/extra
HIST=$XDG_CACHE_HOME/tmux/sessionizer-history

# ─── a tmux server of our own, fzf and gh ─────────────────────────────────────
REAL_TMUX=$(whence -p tmux)
mkdir -p "$T/bin" "$T/extra"
# What would need a client is written down instead.
cat >"$T/bin/tmux" <<EOF
#!/bin/sh
case "\$1" in
	switch-client | attach-session) printf '%s\n' "\$3" >>'$T/switched'; exit 0 ;;
	send-keys) exit 0 ;;
esac
exec '$REAL_TMUX' -S '$T/sock' "\$@"
EOF
# The picker's own fzf call answers with $T/fzf-out.
cat >"$T/bin/fzf" <<EOF
#!/bin/sh
cat >/dev/null
cat '$T/fzf-out'
EOF
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
echo '{"title":"t","linkedPullRequests":[{"number":2,"state":"OPEN","title":"x","headRefName":"odd1-issue-1"}]}'
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
tmux -f /dev/null new-session -d -s base -c "$T" sleep 300 || exit 1

# ─── folders: each odd one beside the one with the shorter name ───────────────
REPO=$T/work/p/repo
git init -q -b main "$REPO" && git -C "$REPO" commit -q --allow-empty -m i || exit 1

P=$T/work/p
typeset -a short=($P/a $P/c $P/e $P/f)
typeset -a odd=($P/$'a\tb' $P/$'c\nd' $P/$'e\t' $P/$'f\n')
integer i
for i in {1..4}; do
	git -C "$REPO" worktree add -q -b short$i "$short[i]" || exit 1
	git -C "$REPO" worktree add -q -b odd$i-issue-$i "$odd[i]" || exit 1
	tmux new-session -d -s odd$i -c "$odd[i]" sleep 300 || exit 1
done
# A folder above the listed one has the tab.
mkdir -p "$T/work/g/x" "$T/work/"$'g\th'/x

# keys <list> — the key of each row as fzf cuts it, sorted and quoted.
keys() {
	local row
	local -a found=()
	while IFS= read -r row; do found+=("${(qqq)row%%$'\t'*}"); done < <(cd "$REPO" && "$PICKER" --list-$1)
	print -r -- ${(F)${(o)found}}
}
want() { local k; local -a all=(); for k in "$@"; do all+=("${(qqq)k}"); done; print -r -- ${(F)${(o)all}} }

# ─── the lists ────────────────────────────────────────────────────────────────
print -- "lists"
eq "Sessions has no row for them" "$(want session:base:$T)" "$(keys sessions)"
eq "Directories has each other folder once" \
	"$(want dir:$^short dir:$REPO dir:$T/work/g/x dir:$T/extra)" "$(keys dirs)"
eq "Worktrees has each other worktree once" "$(want wt:$^short wt:$REPO)" "$(keys worktrees)"
eq "their sessions do not mark the shorter folder as open" "" \
	"$("$PICKER" --list-dirs | grep -F $'\e[33m' || true)"

# A history written before this holds a path with a tab.
mkdir -p "${HIST:h}"
print -r -- "$odd[1]"$'\n'"$odd[3]"$'\n'"$short[1]" >|"$HIST"
eq "Sessions leaves them out of the history rows" \
	"$(want session:base:$T dir:$short[1])" "$(keys sessions)"

# ─── delete and open ──────────────────────────────────────────────────────────
print -- "actions"
# Every row that stands for an odd folder, were there one: its key, cut as fzf
# cuts it, is what ctrl-x and enter are given.
for list in sessions dirs worktrees; do
	(cd "$REPO" && "$PICKER" --list-$list) | while IFS= read -r row; do
		[[ $row == *'session:odd'* || $row == *$'a\tb'* ]] || continue
		key=${row%%$'\t'*}
		(cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER" --delete-session "$key") >/dev/null 2>&1
		print -r -- "select"$'\n'"$key" >|"$T/fzf-out"
		(cd "$REPO" && "$PICKER") >/dev/null 2>&1
	done
done
for i in {1..4}; do
	there "the shorter worktree ${short[i]:t} stays" "$short[i]"
	there "and the odd one ${(q)odd[i]:t}" "$odd[i]"
done
eq "every session is left" "base odd1 odd2 odd3 odd4" \
	"${(j: :)${(of)$(tmux list-sessions -F '#{session_name}')}}"
eq "nothing was switched to" "" "$(cat "$T/switched" 2>/dev/null)"

# A branch is not picked by its path, so its worktree is still opened: here for
# an issue that has a PR from it. The history is a line per folder and must not
# get it.
rm -f "${HIST:?}" "$T/switched"
print -r -- "interactive"$'\n'"issue:9" >|"$T/fzf-out"
(cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER") >/dev/null 2>&1
eq "the branch of such a worktree still opens it" "1" "$(wc -l <"$T/switched" 2>/dev/null | tr -d ' ')"
eq "and leaves no line in the history" "" "$(cat "$HIST" 2>/dev/null)"

print -r -- ""
print -r -- "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
