#!/usr/bin/env zsh
# A picker row is one line and its key ends at a tab (issue #182): a folder with
# a tab or a newline in its name is in no list, and is never taken for the folder
# beside it that has the shorter name. The same for what starts from a pane's
# folder and not from a row.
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
# The issue and its PR in one.
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
echo '{"title":"t","linkedPullRequests":[{"number":2,"state":"OPEN","title":"x","headRefName":"odd1-issue-1"}],
"headRefName":"odd1-issue-1","headRefOid":"0123456789012345678901234567890123456789","url":"https://x/o/r/pull/2",
"headRepository":{"name":"r"},"headRepositoryOwner":{"login":"o"}}'
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
tmux -f /dev/null new-session -d -s base -c "$T" sleep 300 || exit 1

# ─── folders: each odd one beside the one with the shorter name ───────────────
REPO=$T/work/p/repo
git init -q -b main "$REPO" && git -C "$REPO" commit -q --allow-empty -m i || exit 1
git -C "$REPO" remote add origin "$T/o/r"

P=$T/work/p
# The last two are what fzf would make of the odd name beside them.
typeset -a short=($P/a $P/c $P/e $P/f $P/xy $P/pq)
typeset -a odd=($P/$'a\tb' $P/$'c\nd' $P/$'e\t' $P/$'f\n' $P/$'x\e[31my' $P/$'p\x0eq')
integer i
for i in {1..6}; do
	git -C "$REPO" worktree add -q -b short$i "$short[i]" || exit 1
	git -C "$REPO" worktree add -q -b odd$i-issue-$i "$odd[i]" || exit 1
	tmux new-session -d -s odd$i -c "$odd[i]" sleep 300 || exit 1
done
# A folder above the listed one has the tab.
mkdir -p "$T/work/g/x" "$T/work/"$'g\th'/x
# What tmux calls `a<tab>b` to a client whose locale is not UTF-8.
git -C "$REPO" worktree add -q -b under "$P/a_b" || exit 1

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
	"$(want dir:$^short dir:$P/a_b dir:$REPO dir:$T/work/g/x dir:$T/extra)" "$(keys dirs)"
eq "Worktrees has each other worktree once" "$(want wt:$^short wt:$P/a_b wt:$REPO)" "$(keys worktrees)"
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
for i in {1..6}; do
	there "the shorter worktree ${short[i]:t} stays" "$short[i]"
	there "and the odd one ${(q)odd[i]:t}" "$odd[i]"
done
eq "every session is left" "base odd1 odd2 odd3 odd4 odd5 odd6" \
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

# ─── from a pane's folder ─────────────────────────────────────────────────────
print -- "pane folder"
here() { tmux set-option -g @tmux_delta_here_session "$1"; tmux set-option -g @tmux_delta_here_path "$2" }
delete_here() { (cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER" --delete-here "$@" 2>&1) }

out=$(delete_here odd4 "$odd[4]"); rc=$?
eq "M-x refuses a folder with a newline" 1 $rc
[[ $out == *"newline in its name"* ]] && ok "and says why" || bad "and says why" "$out"
here odd4 "$odd[4]"
for locale in C.UTF-8 C; do
	LC_ALL=$locale delete_here >/dev/null; rc=$?
	eq "also from the key's options, in $locale" 1 $rc
done
there "the shorter worktree f stays" "$short[4]"
there "and the odd one" "$odd[4]"

# M-d asks first unless the pane's folder is known to be clean.
: >"$odd[1]/uncommitted"
LC_ALL=C sh "$ROOT_DIR/scripts/tmux-safe-to-kill.sh" odd1:
eq "M-d asks for a folder with changes, whatever is beside it" 1 $?

# No agent is added: it would start in the folder with the shorter name.
cat >"$T/bin/direnv" <<EOF
#!/bin/sh
printf '%s' "\$2" >'$T/agent-dir'
sleep 30
EOF
chmod +x "$T/bin/direnv"
integer panes=$(tmux list-panes -a | wc -l)
out=$(cd "$odd[4]" && TMUX="$T/sock,0,0" DEV_EDITOR=true zsh "$ROOT_DIR/scripts/tmux-dev-layout.sh" 2>&1); rc=$?
eq "no agent is added in a folder with a newline" 1 $rc
[[ $out == *"newline in its name"* ]] && ok "and it says why" || bad "and it says why" "$out"
eq "and no pane is made" $panes "$(tmux list-panes -a | wc -l | tr -d ' ')"

# A tab is kept whole, so that folder itself is the one removed.
here odd1 "$odd[1]"
LC_ALL=C delete_here >/dev/null
[[ ! -e $odd[1] ]] && ok "M-x removes the folder with the tab" || bad "M-x removes the folder with the tab" "still there"
there "not the one tmux would call it" "$P/a_b"
there "nor the shorter one" "$short[1]"

# ─── a symlink to a folder with a newline ─────────────────────────────────────
# The symlink fits a row. git answers with the real path, which does not.
print -- "symlinks"
W=$T/wt
mkdir -p "$W" "$T/repos"
git -C "$REPO" worktree add -q -b linked "$W/s" || exit 1
git -C "$REPO" worktree add -q -b linked-nl "$W/"$'s\n' || exit 1
: >"$W/s/untracked"
ln -s "$W/"$'s\n' "$T/lnk"
tmux new-session -d -s lnk -c "$T/lnk" sleep 300 || exit 1
out=$(cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER" --delete-session "session:lnk:$T/lnk" 2>&1); rc=$?
eq "ctrl-x on a symlink to such a worktree is refused" 1 $rc
[[ $out == *"newline in its name"* ]] && ok "and says why" || bad "and says why" "$out"
there "the shorter worktree keeps its untracked file" "$W/s/untracked"
there "and the one the link leads to stays" "$W/"$'s\n'

for name in m $'m\n'; do
	git init -q -b main "$T/repos/$name" && git -C "$T/repos/$name" commit -q --allow-empty -m i || exit 1
done
: >"$T/repos/m/untracked"
ln -s "$T/repos/"$'m\n' "$T/mlnk"
# A whole repository is only deleted for someone at a terminal: a pane.
cat >"$T/bin/in-pane" <<EOF
#!/bin/sh
cd "$REPO" && "$PICKER" --delete-session "session:mlnk:$T/mlnk"
echo \$? >'$T/status'
sleep 300
EOF
chmod +x "$T/bin/in-pane"
tmux new-session -d -s asker -x 200 -y 50 "$T/bin/in-pane" || exit 1
for i in {1..100}; do
	screen=$(tmux capture-pane -p -J -t asker:)
	[[ $screen == *'Press any key'* || $screen == *'[y/N]'* ]] && break
	sleep 0.1
done
# Yes, if it asks.
"$REAL_TMUX" -S "$T/sock" send-keys -t asker: y
for i in {1..100}; do [[ -s $T/status ]] && break; sleep 0.1; done
eq "ctrl-x on a symlink to such a repository is refused" 1 "$(cat "$T/status" 2>/dev/null)"
there "the shorter repository keeps its untracked file" "$T/repos/m/untracked"
there "and the one the link leads to stays" "$T/repos/"$'m\n'

# ─── whose a session is ───────────────────────────────────────────────────────
print -- "sessions of such folders"
for name in h j k n; do
	git -C "$REPO" worktree add -q -b own-$name "$W/$name" || exit 1
	git -C "$REPO" worktree add -q -b own-$name-nl "$W/$name"$'\n' || exit 1
done
alive() { tmux list-sessions -F '#{session_name}' | grep -qxF "$1" && ok "$2" || bad "$2" "session $1 is gone" }

# Named as the shorter folder, but made in the one with the newline.
tmux new-session -d -s h -c "$W/"$'h\n' sleep 300 || exit 1
rm -f "$T/switched"
print -r -- "select"$'\n'"wt:$W/h" >|"$T/fzf-out"
out=$(cd "$REPO" && "$PICKER" 2>&1)
eq "enter does not switch to its session" "" "$(cat "$T/switched" 2>/dev/null)"
[[ $out == *"is for a folder with a newline in its name"* ]] && ok "and says whose it is" \
	|| bad "and says whose it is" "$out"

tmux new-session -d -s j -c "$W/"$'j\n' sleep 300 || exit 1
out=$(cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER" --delete-wt "wt:$W/j" 2>&1)
[[ ! -e $W/j ]] && ok "ctrl-x removes the folder picked" || bad "ctrl-x removes the folder picked" "$out"
alive j "and leaves that session"
[[ $out == *"it is for a folder with a newline in its name"* ]] && ok "saying so" || bad "saying so" "$out"

# A session of the other folder whose shell has gone to this one, then M-x.
tmux new-session -d -s went -c "$W/"$'h\n' sleep 300 || exit 1
delete_here went "$W/h" >/dev/null
[[ ! -e $W/h ]] && ok "M-x removes the pane's folder" || bad "M-x removes the pane's folder" "still there"
alive went "and leaves the session it was pressed in"

# The same, with the session on a symlink.
ln -s "$W/"$'k\n' "$T/klnk"
tmux new-session -d -s klnk-session -c "$T/klnk" sleep 300 || exit 1
delete_here klnk-session "$W/k" >/dev/null
alive klnk-session "also when that session is on a symlink"

# A mark that cannot be read back is not the same as no mark.
tmux new-session -d -s n -c "$W/n" sleep 300 || exit 1
tmux set-option -t n: @delta_session_dir "$W/"$'n\n'
(cd "$REPO" && TMUX_DELTA_ASSUME_YES=1 "$PICKER" --delete-wt "wt:$W/n") >/dev/null 2>&1
alive n "a session made for the other folder stays"

# ─── ctrl-e ───────────────────────────────────────────────────────────────────
print -- "open explorer"
cat >"$T/bin/xdg-open" <<EOF
#!/bin/sh
printf '%s' "\$1" >'$T/explored'
EOF
chmod +x "$T/bin/xdg-open"
# The function alone, with no /usr/bin/open, which a stub cannot stand in for.
fn=$(sed -n '/^_open_finder() {/,/^}/p' "$PICKER")
zsh -fc "${fn//\/usr\/bin\/open/$T/no-open}"$'\n''_open_finder "$1"' zsh "dir:$T/work/g/x" >/dev/null 2>&1
eq "ctrl-e finds the opener" "$T/work/g/x" "$(cat "$T/explored" 2>/dev/null)"

print -r -- ""
print -r -- "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
