#!/usr/bin/env zsh
# The key bindings tmux-delta.tmux installs: the opt-in preset
# (@tmux_delta_keys), its per-key overrides, the ssh passthrough, reload
# hygiene, and PageUp.
#
# The plugin only talks to tmux, so a stub on PATH is enough: it keeps options
# and root-table bindings as files, which makes "what is bound after this load"
# a directory listing. The one thing a stub cannot answer — whether PageUp's
# condition picks the right panes — is evaluated by a real tmux when one is
# installed.
#
# Run: tests/keys.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

PLUGIN="${0:A:h:h}/tmux-delta.tmux"
REAL_TMUX=$(command -v tmux || true)
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/keys-test.XXXXXX")
# The real tmux gets a socket inside TMPROOT (never the default one), so removing
# TMPROOT also removes the socket tmux leaves behind after kill-server.
SOCK="$TMPROOT/tmux.sock"
trap '[[ -n $REAL_TMUX ]] && "$REAL_TMUX" -S "$SOCK" kill-server 2>/dev/null; rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}

STATE="$TMPROOT/state"
mkdir -p "$TMPROOT/bin" "$TMPROOT/home"
cat > "$TMPROOT/bin/tmux" <<'STUB'
#!/bin/sh
# Options live in $STATE/opts/<name>, root-table bindings in $STATE/binds/<key>
# (one argv entry per line) and their `bind -N` notes in $STATE/notes/<key>; a
# bind without -N drops the note, as in tmux. Capitals are escaped (M-H -> _M-_H) so that M-h and
# M-H stay two files on a case-insensitive filesystem, and / is escaped (M-/ ->
# _M-_=) so a key name stays one file name. Anything else is accepted
# and ignored.
cmd=$1; [ $# -gt 0 ] && shift
case $cmd in
show-option)
	flags=$1; name=$2
	[ -f "$STATE/opts/$name" ] || exit 0
	case $flags in
	*v*) cat "$STATE/opts/$name" ;;
	*)   printf '%s "%s"\n' "$name" "$(cat "$STATE/opts/$name")" ;;
	esac ;;
set-option)
	flags=$1; name=$2
	case $flags$name in -g@*) printf '%s' "$3" > "$STATE/opts/$name" ;; esac ;;
show-environment) echo "PATH=$PATH" ;;
bind)
	note=
	while [ "${1#-}" != "$1" ]; do [ "$1" = -N ] && { note=$2; shift; }; shift; done
	f=$(printf %s "$1" | sed 's/[A-Z]/_&/g; s,/,_=,g'); shift
	printf '%s\n' "$@" > "$STATE/binds/$f"
	rm -f "$STATE/notes/$f"
	[ -z "$note" ] || printf %s "$note" > "$STATE/notes/$f" ;;
unbind)
	f=$(printf %s "$2" | sed 's/[A-Z]/_&/g; s,/,_=,g')
	rm -f "$STATE/binds/$f" "$STATE/notes/$f" ;;
list-keys)
	# list-keys [-N] -T root <key> — fails for an unbound key, and under -N for
	# one without a note, like tmux.
	n=
	while [ "${1#-}" != "$1" ]; do [ "$1" = -N ] && n=1; [ "$1" = -T ] && shift; shift; done
	f=$(printf %s "$1" | sed 's/[A-Z]/_&/g; s,/,_=,g')
	[ -f "$STATE/binds/$f" ] || exit 1
	if [ -z "$n" ]; then echo "bind-key -T root $1"
	elif [ -f "$STATE/notes/$f" ]; then echo "C-b $1 $(cat "$STATE/notes/$f")"
	else exit 1; fi ;;
esac
exit 0
STUB
chmod +x "$TMPROOT/bin/tmux"

# fresh — a tmux with no options and no bindings, as at first load.
fresh() { rm -rf "$STATE"; mkdir -p "$STATE/opts" "$STATE/binds" "$STATE/notes" }
# userbind <key> <command> — a binding of the user's own, made by tmux.conf
# before the plugin loads (no note).
userbind() { PATH="$TMPROOT/bin:$PATH" STATE="$STATE" tmux bind -n "$1" "${@:2}" }
setopt_() { printf '%s' "$2" > "$STATE/opts/$1" }
# load — run the plugin once, as TPM does.
load() {
	PATH="$TMPROOT/bin:$PATH" STATE="$STATE" HOME="$TMPROOT/home" \
		XDG_CACHE_HOME="$TMPROOT/cache" bash "$PLUGIN" >/dev/null 2>&1
}
# bound — the sorted keys currently bound in the root table, space separated.
bound() { local -a f=( $STATE/binds/*(N:t) ); sorted ${(f)"$(print -rl -- $f | sed 's,_=,/,g; s/_\(.\)/\1/g')"} }
sorted() { print -r -- ${(j: :)${(o)@}} }
bf() { print -r -- "$STATE/binds/$(print -r -- $1 | sed 's/[A-Z]/_&/g; s,/,_=,g')" }   # a key's file
is_bound() { [[ -f $(bf $1) ]] }
bind_arg() { sed -n "$2p" "$(bf $1)" }   # <key> <1-based argv index>

typeset -a PRESET=(
	M-y M-o M-g M-d M-x
	C-y M-u M-i
	C-h C-j C-k C-l
	M-h M-j M-k M-l M-Left M-Down M-Up M-Right
	M-H M-J M-K M-L
	M-C-h M-C-j M-C-k M-C-l
	M-m M-/
)

# ── preset off (default) ─────────────────────────────────────────────
print "preset off"
fresh; load
eq "binds only the picker and PageUp" "C-g PageUp" "$(bound)"
load
eq "a second load changes nothing" "C-g PageUp" "$(bound)"
fresh; setopt_ @tmux_delta_keys off; load
eq "an explicit off is the same" "C-g PageUp" "$(bound)"
fresh; setopt_ @tmux_delta_keys yes; load
eq "only the exact value on turns it on" "C-g PageUp" "$(bound)"

# ── preset on ────────────────────────────────────────────────────────
print "\npreset on"
fresh; setopt_ @tmux_delta_keys on; load
typeset -a missing=()
for k in $PRESET; do is_bound $k || missing+=( $k ); done
[[ ${#missing} -eq 0 ]] && ok "every key in the table is bound (${#PRESET})" \
	|| bad "every key in the table is bound" "missing: ${missing}"
eq "nothing beyond the table, the picker and PageUp" \
	"$(sorted $PRESET C-g PageUp)" "$(bound)"
load
eq "reloading does not add or drop bindings" \
	"$(sorted $PRESET C-g PageUp)" "$(bound)"
typeset -a listed=( ${=$(<$STATE/opts/@tmux_delta_keys_bound)} ) uniq
uniq=( ${(u)listed} )
eq "the recorded list has each key once" "$(( ${#PRESET} + 1 )) $(( ${#PRESET} + 1 ))" "${#listed} ${#uniq}"

eq "split right is in the pane's directory" \
	"split-window -h -c '#{pane_current_path}'" "$(bind_arg C-l 4)"
eq "split left goes before" \
	"split-window -h -b -c '#{pane_current_path}'" "$(bind_arg C-h 4)"
eq "window left does not wrap" \
	"if -F '#{window_start_flag}' '' 'previous-window'" "$(bind_arg M-u 4)"
eq "window right does not wrap" \
	"if -F '#{window_end_flag}' '' 'next-window'" "$(bind_arg M-i 4)"
eq "pane left does not wrap" \
	"if -F '#{pane_at_left}' '' 'select-pane -L'" "$(bind_arg M-h 4)"
eq "Alt+arrow does the same as Alt+h" "$(bind_arg M-h 4)" "$(bind_arg M-Left 4)"
eq "swap is directional" "swap-pane -s '{left-of}'" "$(bind_arg M-H 4)"
eq "move flips the split" "move-pane -v -s '{left-of}'" "$(bind_arg M-C-h 4)"

# ── ssh passthrough ──────────────────────────────────────────────────
print "\nssh passthrough"
picker_test=$(bind_arg C-g 2)
typeset -a bad_form=()
for k in $PRESET; do
	[[ $(bind_arg $k 1) == if-shell \
		&& $(bind_arg $k 2) == $picker_test \
		&& $(bind_arg $k 3) == "send-keys $k" ]] || bad_form+=( $k )
done
[[ ${#bad_form} -eq 0 ]] \
	&& ok "every preset key is if-shell <is_ssh> 'send-keys <key>' <action>" \
	|| bad "every preset key passes its own key through under ssh" "wrong: ${bad_form}"
[[ $picker_test == *"grep -iqE '^ssh\$'"* ]] && ok "the test is the picker's own is_ssh" \
	|| bad "the test is the picker's own is_ssh" "got: $picker_test"

# ── per-key overrides ────────────────────────────────────────────────
print "\nper-key options"
fresh; setopt_ @tmux_delta_keys on
setopt_ @tmux_delta_key_split_right C-r
setopt_ @tmux_delta_key_split_left ''
setopt_ @tmux_delta_key_pane_left 'M-a M-b'
load
eq "an overridden key is bound" "split-window -h -c '#{pane_current_path}'" "$(bind_arg C-r 4)"
! is_bound C-l && ok "the default it replaced is not" || bad "the default it replaced is not" "C-l is bound"
! is_bound C-h && ok "an empty value skips the binding" || bad "an empty value skips the binding" "C-h is bound"
is_bound C-j && is_bound C-k && ok "the neighbouring keys are untouched" \
	|| bad "the neighbouring keys are untouched" "$(bound)"
eq "an option may list several keys" "M-a M-b" \
	"$(is_bound M-a && print -n 'M-a '; is_bound M-b && print -n M-b)"
! is_bound M-h && ! is_bound M-Left && ok "and replaces the defaults of that option" \
	|| bad "and replaces the defaults of that option" "$(bound)"
eq "the ssh passthrough follows an overridden key" "send-keys C-r" "$(bind_arg C-r 3)"

print "\nreload hygiene"
setopt_ @tmux_delta_key_split_right C-l
load
! is_bound C-r && is_bound C-l && ok "re-pointing a key unbinds the old one" \
	|| bad "re-pointing a key unbinds the old one" "$(bound)"
setopt_ @tmux_delta_keys off
load
eq "turning the preset off removes every preset binding" "C-g PageUp" "$(bound)"
setopt_ @tmux_delta_keys on
load
eq "and turning it on again brings them back" \
	"$(sorted ${PRESET:#(C-h|M-h|M-Left)} C-g M-a M-b PageUp)" "$(bound)"

# ── PageUp ───────────────────────────────────────────────────────────
print "\nPageUp"
fresh; load
eq "is bound by default" "if-shell" "$(bind_arg PageUp 1)"
eq "to send the key or open copy mode" "send-keys PageUp|copy-mode -u" \
	"$(bind_arg PageUp 4)|$(bind_arg PageUp 5)"
setopt_ @tmux_delta_pageup off; load
eq "off binds nothing, so the pane gets the key" "C-g" "$(bound)"
setopt_ @tmux_delta_keys on; setopt_ @tmux_delta_pageup on; load
setopt_ @tmux_delta_pageup off; load
! is_bound PageUp && is_bound M-y \
	&& ok "off after on removes it and keeps the preset" \
	|| bad "off after on removes it and keeps the preset" "$(bound)"
setopt_ @tmux_delta_keys off; setopt_ @tmux_delta_pageup on; load
eq "the preset being off does not take PageUp with it" "C-g PageUp" "$(bound)"

# ── bindings that are not ours ───────────────────────────────────────
# tmux.conf runs before the plugin, so a binding of the user's own is already in
# place on every load, and on a reload it replaces ours (dropping the note).
print "\nthe user's own bindings"
fresh; userbind PageUp user-pageup; load
eq "a PageUp binding of their own is not replaced" "user-pageup" "$(bind_arg PageUp 1)"
eq "and the plugin does not record it as its own" "" "$(<$STATE/opts/@tmux_delta_keys_bound)"

fresh; setopt_ @tmux_delta_keys on; load
setopt_ @tmux_delta_keys off; userbind M-h user-m-h; load
eq "turning the preset off keeps a key the user took back" "user-m-h" "$(bind_arg M-h 1)"
! is_bound M-y && ok "and still removes the rest" || bad "and still removes the rest" "$(bound)"

fresh; setopt_ @tmux_delta_keys on; load
setopt_ @tmux_delta_key_split_right C-r; userbind C-l user-c-l; load
eq "re-pointing a key keeps the user's binding on the old one" "user-c-l" "$(bind_arg C-l 1)"
is_bound C-r && ok "and binds the new one" || bad "and binds the new one" "$(bound)"

fresh; setopt_ @tmux_delta_keys on; load
setopt_ @tmux_delta_key_pane_left ''; userbind M-h user-m-h; load
eq "skipping a key keeps the user's binding on it" "user-m-h" "$(bind_arg M-h 1)"

fresh; setopt_ @tmux_delta_keys on; load
setopt_ @tmux_delta_pageup off; userbind PageUp user-pageup; load
eq "PageUp off keeps the user's binding" "user-pageup" "$(bind_arg PageUp 1)"

fresh; setopt_ @tmux_delta_keys on; load
setopt_ @tmux_delta_key_session_home ''; setopt_ @tmux_delta_picker_key M-g; load
[[ $(bind_arg M-g 4) == *display-popup* ]] && ok "a picker key moved onto a preset key stays bound" \
	|| bad "a picker key moved onto a preset key stays bound" "M-g: $(bind_arg M-g 4)"

print "\nsession_home"
fresh; setopt_ @tmux_delta_keys on; load
eq "starts in the real home directory, not a literal ~" \
	"new-session -A -c '$TMPROOT/home' -s home" "$(bind_arg M-g 4)"

print "\nsession_delete"
fresh; setopt_ @tmux_delta_keys on; load
del=$(bind_arg M-x 4)
[[ $del == *"tmux-picker.sh --delete-here"* ]] && ok "M-x runs the picker's --delete-here" \
	|| bad "M-x runs the picker's --delete-here" "got: $del"
[[ $del == *"@tmux_delta_here_session '#{session_name}'"*"@tmux_delta_here_path '#{pane_current_path}'"* ]] \
	&& ok "and hands over the session and path as options" \
	|| bad "and hands over the session and path as options" "got: $del"
fresh; setopt_ @tmux_delta_keys on; setopt_ @tmux_delta_key_session_delete ''; load
is_bound M-x && bad "an empty override leaves it unbound" "still bound" || ok "an empty override leaves it unbound"

print "\nPageUp condition (real tmux)"
if [[ -z $REAL_TMUX ]]; then
	print "  skip no tmux installed"
else
	fresh; load
	cond=$(bind_arg PageUp 3)
	T() { "$REAL_TMUX" -S "$SOCK" -f /dev/null "$@" }
	T new-session -d -s t
	T set -g @tmux_delta_apex_agent_cmds 'node bun claude codex gemini pi opencode'
	# pane_current_command and alternate_on are replaced by literals: a live
	# pane's foreground process and screen can't be chosen from here, the rest of
	# the format is the real thing. passes <command> [<alternate_on>].
	passes() {
		local c=${cond//\#\{pane_current_command\}/$1}
		[[ $(T display-message -p "${c//\#\{alternate_on\}/${2:-0}}") == 1 ]]
	}
	for c in vim nvim vi view vimdiff nvimdiff gvim node bun claude codex gemini pi opencode; do
		passes $c && ok "$c gets PageUp" || bad "$c gets PageUp" "condition is false"
	done
	for c in zsh bash fish python vimium pip; do
		passes $c && bad "$c on the main screen opens copy mode" "condition is true" \
			|| ok "$c on the main screen opens copy mode"
	done
	for c in less man top htop k9s lazygit ssh python; do
		passes $c 1 && ok "$c on the alternate screen gets PageUp" \
			|| bad "$c on the alternate screen gets PageUp" "condition is false"
	done
	T set -g @tmux_delta_apex_agent_cmds 'myagent'
	passes myagent && ok "the agent list is read live" || bad "the agent list is read live" "myagent not matched"
	passes node && bad "and node is no longer one" "still matched" || ok "and node is no longer one"
	passes myagent 1 && passes node 1 && ok "the alternate screen needs no list" \
		|| bad "the alternate screen needs no list" "condition is false"

	print "\nsession_kill (real tmux)"
	fresh; setopt_ @tmux_delta_keys on; load
	# The prompt and the kill are swapped for markers; the git test is the real one.
	kill=$(bind_arg M-d 4)
	kill=${kill//confirm-before -p \'*\' kill-session/set -g @r confirm}
	kill=${kill/ kill-session / \'set -g @r kill\' }
	T set-environment -g TMUX_DELTA_SCRIPTS "${PLUGIN:h}/scripts"
	mkdir -p $TMPROOT/k/{clean,dirty,plain,broken,orphan,'a space','a space clean',$'end\n'}
	git -C $TMPROOT/k/clean init -q && git -C $TMPROOT/k/clean -c user.name=t -c user.email=t commit -q --allow-empty -m i
	git -C $TMPROOT/k/dirty init -q && touch $TMPROOT/k/dirty/x
	git -C $TMPROOT/k/'a space' init -q && touch $TMPROOT/k/'a space'/x
	git -C $TMPROOT/k/'a space clean' init -q
	git -C $TMPROOT/k/$'end\n' init -q && touch $TMPROOT/k/$'end\n'/x
	# `git status` fails here, and there are changes nobody can see.
	git -C $TMPROOT/k/broken init -q && print junk > $TMPROOT/k/broken/.git/index
	# A linked worktree whose repository is gone.
	print "gitdir: $TMPROOT/k/gone/.git/worktrees/orphan" > $TMPROOT/k/orphan/.git
	# kill_in <session> <folder> <expected>
	kill_in() {
		local d=$1 dir=$2 want=$3
		T new-session -d -s $d -c $dir; T set -g @r none
		# pane_current_path is read from the pane's process: until that has started
		# it is the server's own cwd (this repo), which makes the verdict depend on
		# whether the repo is dirty.
		for _ in {1..100}; do [[ $(T display -p -t $d: '#{pane_current_path}'; print x) == ${dir:A}$'\nx' ]] && break; sleep 0.05; done
		T source - <<<"${kill/if-shell/if-shell -t $d:}"
		# if-shell runs its condition as a background job: wait for the verdict.
		for _ in {1..100}; do [[ $(T show -gv @r) != none ]] && break; sleep 0.05; done
		eq "$d worktree -> $want" $want "$(T show -gv @r)"
		T kill-session -t $d
	}
	# A session that stays, so that killing the last one does not end the server.
	T new-session -d -s keep
	kill_in clean $TMPROOT/k/clean kill
	kill_in dirty $TMPROOT/k/dirty confirm
	kill_in plain $TMPROOT/k/plain kill
	kill_in space "$TMPROOT/k/a space" confirm
	kill_in space_clean "$TMPROOT/k/a space clean" kill
	kill_in newline $TMPROOT/k/$'end\n' confirm
	kill_in broken_index $TMPROOT/k/broken confirm
	kill_in orphaned $TMPROOT/k/orphan confirm
	# A server started by full path, with no tmux on its PATH.
	mkdir -p $TMPROOT/notmux
	ln -s $(whence -p sh) $(whence -p git) $TMPROOT/notmux/
	T set-environment -g PATH $TMPROOT/notmux
	kill_in no_tmux_dirty $TMPROOT/k/dirty confirm
	kill_in no_tmux_clean $TMPROOT/k/clean confirm
fi

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
