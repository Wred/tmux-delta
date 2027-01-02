#!/usr/bin/env zsh
# The bash and sh scripts work in the system's bash, which is 3.2 on macOS:
# each of them parses, and the ones that have tripped up there run.
#
# On macOS tests/install.test.sh runs this suite, as that is the job CI has on a
# Mac. SYSTEM_BASH names another bash to try, such as a 3.2 built by hand.
#
# Run: tests/system-bash.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt extended_glob

ROOT="${0:A:h:h}"
# Also 3.2 parses a pattern with `(` after `=~`: Apple's does, and so does GNU's
# when its parser is made from the patched parse.y. The y.tab.c in the 3.2.57
# tarball is older than that and rejects it.
SH=${SYSTEM_BASH:-/bin/bash}

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -r -- "       $2"; FAIL=$(( FAIL + 1 )) }

TMPROOT=$(mktemp -d "$TMPDIR/system-bash.XXXXXX"); trap 'rm -rf "${TMPROOT:?}"' EXIT
print -- "$($SH -c 'echo "$BASH_VERSION"')"

# ─── Every script parses ─────────────────────────────────────────────────────
# From the tree, so that a new script is checked too: a file is one by its first
# line, and so is what such a script sources from lib/. The other files in lib/
# are for zsh.
typeset -A scripts   # path → bash | sh
for file in "$ROOT"/**/*(.D); do
	[[ $file == $ROOT/.git/* ]] && continue
	first=''
	IFS= read -r first < "$file" 2>/dev/null
	case $first in
		'#!'*zsh*) ;;
		'#!'*bash* | '# shellcheck shell=bash') scripts[$file]=bash ;;
		'#!'*[/\ ]sh | '# shellcheck shell=sh') scripts[$file]=sh ;;
	esac
done
for file in ${(k)scripts}; do
	for lib in ${(f)"$(sed -n -E 's/^[[:space:]]*(source|\.) .*lib\/([A-Za-z0-9_.-]+\.sh).*/\2/p' "$file")"}; do
		[[ -n ${scripts[$ROOT/scripts/lib/$lib]-} ]] || scripts[$ROOT/scripts/lib/$lib]=bash
	done
done

print "\nparse"
(( ${#scripts} )) && ok "found ${#scripts} scripts" || bad "found scripts" "the list is empty"
for file in ${(ko)scripts}; do
	# macOS runs `#!/bin/sh` with bash in POSIX mode.
	args=(-n); [[ ${scripts[$file]} == sh ]] && args=(--posix -n)
	if err=$($SH $args "$file" 2>&1) && [[ -z $err ]]; then
		ok "${file#$ROOT/}"
	else
		bad "${file#$ROOT/}" "$err"
	fi
done

# ─── What only a run shows ───────────────────────────────────────────────────
mkdir -p "$TMPROOT/bin" "$TMPROOT/tmux"
# One session, `repo-fix`. Its options are files in tmux/.
cat > "$TMPROOT/bin/tmux" <<'STUB'
#!/bin/sh
case $1 in
	list-sessions) echo repo-fix ;;
	display-message) echo "$PANE" ;;
	show-option) for name; do :; done; cat "$STATE/$name" 2>/dev/null ;;
	set-option) printf '%s\n' "$5" > "$STATE/$4" ;;
esac
STUB
cat > "$TMPROOT/bin/gh" <<'STUB'
#!/bin/sh
echo '{"number":12,"title":"Fix it","url":"u","state":"OPEN","isDraft":true,"reviewDecision":"","author":{"login":"a"},"statusCheckRollup":[]}'
STUB
chmod +x "$TMPROOT/bin/tmux" "$TMPROOT/bin/gh"
export STATE="$TMPROOT/tmux" PANE="$TMPROOT/repo"
git init -q -b fix "$PANE"
git -C "$PANE" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one

print "\ntmux-pr-status-refresh.sh"
# A label of another PR: the number in front is taken off and the new one put on.
print -r -- '7: old label' > "$STATE/@session_label"
err=$(PATH="$TMPROOT/bin:$PATH" $SH "$ROOT/scripts/tmux-pr-status-refresh.sh" 2>&1)
[[ $? == 0 && -z $err ]] && ok "runs without a message" || bad "runs without a message" "$err"
got=$(cat "$STATE/@session_label")
[[ $got == '12: old label' ]] && ok "relabels the session" || bad "relabels the session" "$got"
[[ -s $STATE/@pr_icons ]] && ok "sets the PR icons" || bad "sets the PR icons" "none"

print "\ntmux-help.sh"
out=$(PATH="$TMPROOT/bin:$PATH" $SH "$ROOT/scripts/tmux-help.sh" --plain 2>"$TMPROOT/err")
[[ $? == 0 && ! -s $TMPROOT/err ]] && ok "runs without a message" || bad "runs without a message" "$(<$TMPROOT/err)"
[[ $out == *'M-y / M-o'* ]] && ok "shows each key's own default" || bad "shows each key's own default" "no 'M-y / M-o'"

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
