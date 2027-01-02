#!/usr/bin/env zsh
# The help popup (scripts/tmux-help.sh) lists every key the preset binds, with
# the right default, and shows the keys actually in force.
#
# Run: tests/help.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh

ROOT="${0:A:h:h}"
HELP="$ROOT/scripts/tmux-help.sh"
PLUGIN="$ROOT/tmux-delta.tmux"

typeset -i PASS=0 FAIL=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }

TMPROOT=$(mktemp -d "$TMPDIR/help-test.XXXXXX"); trap 'rm -rf "$TMPROOT"' EXIT
mkdir -p "$TMPROOT/bin" "$TMPROOT/opts"
# A tmux that only knows options: opts/<name> holds the value.
cat > "$TMPROOT/bin/tmux" <<'STUB'
#!/bin/sh
[ "$1" = show-option ] || exit 0
flags=$2; name=$3
[ -f "$OPTS/$name" ] || exit 0
case $flags in *v*) cat "$OPTS/$name" ;; *) printf '%s "%s"\n' "$name" "$(cat "$OPTS/$name")" ;; esac
STUB
chmod +x "$TMPROOT/bin/tmux"
help() { PATH="$TMPROOT/bin:$PATH" OPTS="$TMPROOT/opts" bash "$HELP" --plain }
setopt_() { printf '%s' "$2" > "$TMPROOT/opts/$1" }

# Every preset action bound in tmux-delta.tmux, with its default keys.
typeset -A DEFAULTS
while IFS='|' read -r name keys; do DEFAULTS[$name]=$keys; done < <(
	sed -n -E "s/^ *_delta_keybind +([a-z_]+) +('([^']+)'|([^ ]+)) .*/\1|\3\4/p" "$PLUGIN")
(( ${#DEFAULTS} > 20 )) && ok "read ${#DEFAULTS} preset keys from tmux-delta.tmux" \
	|| bad "read the preset keys from tmux-delta.tmux" "got ${#DEFAULTS}"

print "\ndefaults"
out=$(help)
for name keys in ${(kv)DEFAULTS}; do
	want=${keys// /|}
	[[ $out == *"$want"* ]] && ok "$name: $want" || bad "$name: $want" "not in the help"
done

print "\nwhat is in force"
setopt_ @tmux_delta_key_session_delete 'M-z'
setopt_ @tmux_delta_key_split_left ''
out=$(help)
[[ $out == *"M-z "* && $out != *"M-x  "* ]] && ok "an override replaces the default" \
	|| bad "an override replaces the default" "$(grep -n 'delete the session' <<<"$out")"
[[ $out == *"unbound"* ]] && ok "an empty override shows as unbound" || bad "an empty override shows as unbound" "no 'unbound'"
setopt_ @tmux_delta_picker_key 'C-p'
[[ $(help) == *"Picker  (C-p)"* ]] && ok "the picker key is read from tmux" || bad "the picker key is read from tmux" "no C-p"

print "\nthe preset"
[[ $(help) == *"preset is OFF"* ]] && ok "off by default: says how to turn it on" || bad "off by default: says how to turn it on" "no hint"
setopt_ @tmux_delta_keys on
[[ $(help) == *"preset is on"* ]] && ok "on: says so" || bad "on: says so" "no note"

print "\napex"
out=$(help)
for s in "tmux-apex.sh init" "tmux-apex.sh spawn --issue" "tmux-apex.sh status" "tmux-apex.sh reap --yes" "/delta-apex" "turn on apex mode"; do
	[[ $out == *"$s"* ]] && ok "mentions: $s" || bad "mentions: $s" "missing"
done

print ""
print "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
