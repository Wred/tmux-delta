#!/usr/bin/env zsh
# What a clean install depends on, against a real tmux server:
#
#   - tmux-delta.tmux makes status-interval 5 when it is still tmux's default
#     (15), and leaves any other value alone. The status-right polling is the
#     only update path for a `git switch` inside one pane, so the default lags.
#   - examples/tmux.conf loads without errors when TPM and catppuccin are not
#     installed, and runs TPM when it is.
#
# The server lives on a private socket under a throwaway HOME. tmux-delta.tmux
# runs from a copy next to no-op stubs of its scripts, so nothing is installed
# into a real home and no daemon outlives the test.
#
# Run: tests/clean-install.test.sh
set -u
emulate -L zsh

REPO="${0:A:h:h}"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"
	else bad "$1" "expected: \"$2\"$'\n'       actual  : \"$3\""; fi
}

command -v tmux >/dev/null || { bad "tmux is installed" "not on PATH"; exit 1 }

# Short path: a unix socket path is limited to ~100 bytes and $TMPDIR on macOS
# is already half of that.
TMPROOT=$(mktemp -d /tmp/clean-install.XXXXXX)
cleanup() { tmux kill-server 2>/dev/null; rm -rf "$TMPROOT" }
trap cleanup EXIT
# TMUX_TMPDIR is pointed into TMPROOT before any tmux command runs, including
# the kill-server in cleanup: without it those would hit the real server.
export HOME="$TMPROOT/home" TMUX_TMPDIR="$TMPROOT/sock0"
mkdir -p "$HOME" "$TMUX_TMPDIR" "$TMPROOT/bin"
unset TMUX
# A real tmux, but no agent CLIs, so nothing resolves outside the throwaway HOME.
ln -s "$(command -v tmux)" "$TMPROOT/bin/tmux"
export PATH="$TMPROOT/bin:/usr/bin:/bin"

PLUGIN="$TMPROOT/plugin/tmux-delta.tmux"
mkdir -p "$TMPROOT/plugin/scripts"
cp "$REPO/tmux-delta.tmux" "$PLUGIN"
for s in ${(u)${(f)"$(grep -o '[A-Za-z0-9_-]*\.sh' "$REPO/tmux-delta.tmux")"}}; do
	print '#!/bin/sh' > "$TMPROOT/plugin/scripts/$s"
	chmod +x "$TMPROOT/plugin/scripts/$s"
done

# Each server gets its own socket directory: starting one right after
# kill-server races the old server's exit, which unlinks the socket path the
# new one just bound ("server exited unexpectedly" on a fast runner).
typeset -i socks=0
newsock() {
	tmux kill-server 2>/dev/null
	export TMUX_TMPDIR="$TMPROOT/sock$(( ++socks ))"; mkdir -p "$TMUX_TMPDIR"
}
fresh() { newsock; tmux -f /dev/null new-session -d -s t }
opt()   { tmux show-option -gqv "$1" }

# ── status-interval ──────────────────────────────────────────────────
print "status-interval"

fresh
eq "tmux's own default is 15" 15 "$(opt status-interval)"
"$PLUGIN" >/dev/null 2>&1
eq "the default 15 becomes 5" 5 "$(opt status-interval)"

for v in 2 10 60; do
	fresh
	tmux set-option -g status-interval $v
	"$PLUGIN" >/dev/null 2>&1
	eq "a user-chosen $v is left alone" $v "$(opt status-interval)"
done

# ── examples/tmux.conf ───────────────────────────────────────────────
print "examples/tmux.conf"
EXAMPLE="$REPO/examples/tmux.conf"

# Without this the check below could pass on a tmux that never reports errors.
print 'set -g not-an-option 1' > "$TMPROOT/bad.conf"
fresh
tmux source-file "$TMPROOT/bad.conf" >/dev/null 2>&1 \
	&& bad "source-file reports a config error" "a bad file exited 0" \
	|| ok "source-file reports a config error"

fresh
out=$(tmux source-file "$EXAMPLE" 2>&1) && rc=0 || rc=$?
eq "sources without errors while TPM and catppuccin are missing" "0:" "$rc:$out"
eq "mouse is on"                    on  "$(opt mouse)"
eq "detach-on-destroy is off"       off "$(opt detach-on-destroy)"
eq "extended-keys is on"            on  "$(opt extended-keys)"
eq "TPM is pinned to ~/.tmux/plugins" "$HOME/.tmux/plugins/" \
	"$(tmux show-environment -g TMUX_PLUGIN_MANAGER_PATH | sed 's/^[^=]*=//')"
[[ $(tmux show-option -sv terminal-features) == *RGB* ]] \
	&& ok "true colour is requested" || bad "true colour is requested" "no RGB feature"

# TPM present: the last line must run it. tmux config `run` does not wait for
# the command from a client's source-file, so poll for its marker.
mkdir -p "$HOME/.tmux/plugins/tpm"
printf '#!/bin/sh\ntouch %s\n' "$TMPROOT/tpm-ran" > "$HOME/.tmux/plugins/tpm/tpm"
chmod +x "$HOME/.tmux/plugins/tpm/tpm"
fresh
tmux source-file "$EXAMPLE" >/dev/null 2>&1
for _ in {1..20}; do [[ -e $TMPROOT/tpm-ran ]] && break; sleep 0.1; done
[[ -e $TMPROOT/tpm-ran ]] && ok "runs TPM once it is installed" \
	|| bad "runs TPM once it is installed" "the tpm script never ran"

# The way the issue's acceptance criterion says to start it.
newsock
tmux -f "$EXAMPLE" new-session -d -s t 2>&1
eq "tmux -f examples/tmux.conf starts a server" on "$(opt mouse)"

# ── README "Clean install" ───────────────────────────────────────────
print "README clean-install links"
section=$(awk '/^## Clean install/{f=1; next} /^## /{f=0} f' "$REPO/README.md")
[[ -n $section ]] && ok "the section exists" || bad "the section exists" "no '## Clean install'"

# GitHub's heading anchor: lowercase, drop punctuation, spaces to hyphens.
slugs=$(grep -E '^#{1,6} ' "$REPO/README.md" | sed -E 's/^#+ //' \
	| tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g')
for target in ${(f)"$(print -r -- "$section" | grep -oE '\]\([^)]+\)' | sed -E 's/^\]\(//; s/\)$//')"}; do
	case $target in
		http*) ;;
		'#'*) print -r -- "$slugs" | grep -qxF -- "${target#\#}" \
			&& ok "anchor $target exists" || bad "anchor $target exists" "no such heading" ;;
		*) [[ -e $REPO/$target ]] && ok "$target exists" || bad "$target exists" "not in the repo" ;;
	esac
done

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
