#!/usr/bin/env zsh
# scripts/configure-terminal-font.sh against sample configs in a throwaway HOME.
#
# PATH holds only stubs and the few tools the script needs, so the real
# gsettings, osascript and tmux cannot be reached: gsettings talks to the
# caller's desktop session whatever HOME is.
#
# Run: tests/configure-terminal-font.test.sh
source "${0:A:h}/lib/hermetic.zsh"

set -eu
REPO=${0:A:h:h}
TMPROOT=$(mktemp -d "$TMPDIR/font-test.XXXXXX")
TMPROOT=${TMPROOT:A}
trap 'rm -rf "${TMPROOT:?}"' EXIT
export FIXTURE="$TMPROOT"
mkdir -p "$TMPROOT/bin" "$TMPROOT/tools"
for tool in awk bash cat chmod cmp cp date diff dirname grep head ln ls mkdir mktemp readlink rm sed tail touch tr; do
    ln -s "$(command -v $tool)" "$TMPROOT/tools/$tool"
done

cat > "$TMPROOT/bin/uname" <<'EOF'
#!/usr/bin/env bash
echo "${KERNEL:-Linux}"
EOF
cat > "$TMPROOT/bin/fc-list" <<'EOF'
#!/usr/bin/env bash
echo 'DejaVu Sans Mono'
[[ ${FONT_MISSING:-0} == 1 ]] || echo 'JetBrainsMono Nerd Font Mono,JetBrainsMono NFM'
EOF
# One file per key under $FIXTURE/gs/<schema>/.
cat > "$TMPROOT/bin/gsettings" <<'EOF'
#!/usr/bin/env bash
printf 'gsettings %s\n' "$*" >> "$FIXTURE/calls"
dir=$FIXTURE/gs/$(printf '%s' "$2" | tr '/' '_')
[[ -f $dir/$3 ]] || { echo "No such schema or key" >&2; exit 1; }
case $1 in
    get) cat "$dir/$3" ;;
    set)
        # An administrator can lock a single key.
        [[ $3 != "${GS_LOCKED:-}" ]] || { echo 'The key is not writable' >&2; exit 1; }
        [[ ${GS_FORGETS:-0} == 1 ]] || printf '%s\n' "$4" > "$dir/$3" ;;
    *) exit 99 ;;
esac
EOF
cat > "$TMPROOT/bin/osascript" <<'EOF'
#!/usr/bin/env bash
printf 'osascript %s\n' "$*" >> "$FIXTURE/calls"
[[ $1 == -e ]] || exit 99
case $2 in
    *'get name of default settings') echo Basic ;;
    *'get font name of default settings') cat "$FIXTURE/terminal-font" ;;
    *'set font name of default settings to "'*)
        value=${2#*to \"}
        value=${value%\"}
        [[ ${TERMINAL_MANGLES:-0} == 0 || $value == SFMono-Regular ]] || value=Courier
        printf '%s\n' "$value" > "$FIXTURE/terminal-font" ;;
    *) exit 99 ;;
esac
EOF
cat > "$TMPROOT/bin/tmux" <<'EOF'
#!/usr/bin/env bash
[[ $* == 'show-environment SSH_CONNECTION' ]] || exit 99
echo 'SSH_CONNECTION=192.0.2.1 50000 192.0.2.2 22'
EOF
chmod +x "$TMPROOT/bin/"*

# The script asks only on a terminal. This copy takes answers from a pipe, and
# looks for apps and system fonts inside the fixture.
source_text=$(<"$REPO/scripts/configure-terminal-font.sh")
# Patterns in variables: zsh ends a pattern at a slash, quoted or not.
swap() { source_text=${source_text//"$1"/$2} }
swap 'can_ask() { [[ -t 0 && -t 1 ]]; }' 'can_ask() { true; }'
swap '"/Applications/' "\"$TMPROOT/Applications/"
swap ' /Library/Fonts;' " \"$TMPROOT/Library/Fonts\";"
print -r -- "$source_text" > "$TMPROOT/configure.sh"
grep -q 'can_ask() { true; }' "$TMPROOT/configure.sh"
grep -qF "\"$TMPROOT/Library/Fonts\"" "$TMPROOT/configure.sh"

export PATH="$TMPROOT/bin:$TMPROOT/tools"
unset SSH_CONNECTION SSH_CLIENT SSH_TTY TERM_PROGRAM XDG_CONFIG_HOME XDG_DATA_HOME \
    KITTY_CONFIG_DIRECTORY WEZTERM_CONFIG_FILE DBUS_SESSION_BUS_ADDRESS

FONT='JetBrainsMono Nerd Font Mono'
fresh() {
    export HOME="$TMPROOT/home"
    rm -rf "${TMPROOT:?}/home" "${TMPROOT:?}/gs" "${TMPROOT:?}/Applications" "${TMPROOT:?}/Library"
    rm -f "${TMPROOT:?}"/bin/{gnome-terminal,ptyxis,konsole,kitty,code}
    mkdir -p "$HOME"
    : > "$TMPROOT/calls"
    export KERNEL=Linux
    unset FONT_MISSING GS_FORGETS GS_LOCKED TERMINAL_MANGLES TERM_PROGRAM
}
# Answers are the arguments, one line each. /bin/bash is 3.2 on macOS.
run() {
    local code=0
    if (( $# )); then print -rl -- "$@"; fi |
        /bin/bash "$TMPROOT/configure.sh" > "$TMPROOT/output" 2>&1 || code=$?
    return $code
}
ok() { print -- "  ok   $1" }
die() { print -u2 -- "  FAIL $1"; print -ru2 -- "$(<"$TMPROOT/output")"; exit 1 }
said() { grep -qF -- "$1" "$TMPROOT/output" || die "output lacks: $1" }
silent() { ! grep -qF -- "$1" "$TMPROOT/output" || die "output has: $1" }
holds() { [[ $(<"$1") == "$2" ]] || die "$1 holds: $(<"$1")" }
count() { [[ $(grep -c -- "$2" "$1") == $3 ]] || die "$1: expected $3 of $2" }
backups() { print -r -- $HOME/**/*.bak(ND) $TMPROOT/outside/**/*.bak(ND) }
no_backup() { [[ -z $(backups) ]] || die "unexpected backup: $(backups)" }
# Run the printed undo command.
undo() {
    local line
    line=$(sed -n 's/^.*Changed\. To undo: //p; s/^.*Created\. To undo: //p' "$TMPROOT/output" | head -n 1)
    [[ -n $line ]] || die 'no undo command'
    PATH=/usr/bin:/bin /bin/bash -c "$line"
}
mode() { ls -l "$1" | awk '{print substr($1, 1, 10)}' }

# Numbers in the Linux and macOS lists.
GNOME=1 PTYXIS=2 KONSOLE=3 GHOSTTY=4 WEZTERM=5 KITTY=6 ALACRITTY=7 VSCODE=8 OTHER=9
ITERM=1 TERMINAL=2

# ── When nothing may change ──────────────────────────────────────────
fresh
mkdir -p "$HOME/.config/kitty"
print 'font_family Hack' > "$HOME/.config/kitty/kitty.conf"
/bin/bash "$REPO/scripts/configure-terminal-font.sh" < /dev/null > "$TMPROOT/output" 2>&1
said 'No terminal to ask on'
said "select \"$FONT\""
holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
[[ ! -s $TMPROOT/calls ]]
ok 'without a terminal to ask on it prints the instructions and changes nothing'

for var in SSH_CONNECTION SSH_CLIENT SSH_TTY; do
    export $var=x
    run $KITTY y
    said 'This is an SSH session'
    said 'run this script there'
    holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
    unset $var
done
TMUX=sock run $KITTY y
said 'This is an SSH session'
holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
ok 'over SSH, also inside an older tmux pane, it says where to run it and changes nothing'

export FONT_MISSING=1
if run $KITTY y; then die 'succeeded without the font'; fi
said 'is not installed on this computer'
holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
export KERNEL=Darwin
mkdir -p "$HOME/Library/Fonts"
touch "$HOME/Library/Fonts/JetBrainsMonoNerdFontMono-Regular.ttf"
run 0
silent 'is not installed'
unset FONT_MISSING
ok 'it checks that the font is installed, on macOS also by its files'

for answer in n '' no-thanks; do
    fresh
    mkdir -p "$HOME/.config/kitty"
    print 'font_family Hack' > "$HOME/.config/kitty/kitty.conf"
    run "$KITTY $ALACRITTY" "$answer" "$answer"
    holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
    [[ ! -e $HOME/.config/alacritty ]] || die 'created a file that was declined'
    no_backup
done
run $KITTY    # input ends at the question
holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
no_backup
ok 'declining, or no answer, changes nothing'

fresh
run 0
said "select \"$FONT\""
run $OTHER
said "select \"$FONT\""
run ''
silent 'Change it?'
run "99" "abc" 0
said 'Not one of the numbers: 99'
said 'Not one of the numbers: abc'
[[ -z $(print -r -- $HOME/*(ND)) ]] || die 'wrote something'
ok 'none and other print the instructions; a wrong number is asked again'

fresh
touch "$TMPROOT/bin/kitty" "$TMPROOT/bin/code"
chmod +x "$TMPROOT/bin/kitty" "$TMPROOT/bin/code"
mkdir -p "$HOME/.config/Code/User"
run '' y y
said "$KITTY) [x] kitty"
said "$VSCODE) [x] VS Code"
said "$ALACRITTY) [ ] Alacritty"
[[ -f $HOME/.config/kitty/kitty.conf && -f $HOME/.config/Code/User/settings.json ]]
[[ ! -e $HOME/.config/alacritty ]]
ok 'detected terminals are marked and Enter takes them'

# ── Two at once, and a second run ────────────────────────────────────
fresh
run "$KITTY, $ALACRITTY" y y
count "$TMPROOT/output" 'Change it?' 2
said "File: $HOME/.config/kitty/kitty.conf"
said "New: font_family $FONT"
said "File: $HOME/.config/alacritty/alacritty.toml"
holds "$HOME/.config/kitty/kitty.conf" "font_family $FONT"
holds "$HOME/.config/alacritty/alacritty.toml" "[font.normal]
family = \"$FONT\""
run "$KITTY $ALACRITTY"
silent 'Change it?'
count "$TMPROOT/output" 'Nothing to change' 2
no_backup
ok 'two terminals are each shown and confirmed; a second run changes nothing'

# ── A failing tool ───────────────────────────────────────────────────
# A step that fails must not leave a config empty, cut off or half written.
broken() { # <tool> <script>
    real_tool=$(readlink "$TMPROOT/tools/$1")
    rm "$TMPROOT/tools/$1"
    print -r -- "#!/usr/bin/env bash
$2" > "$TMPROOT/tools/$1"
    chmod +x "$TMPROOT/tools/$1"
}
mend() { rm "$TMPROOT/tools/$1"; ln -s "$real_tool" "$TMPROOT/tools/$1" }
for tool in awk cat tail; do
    # cat writes a little before it fails, as on a full disk.
    if [[ $tool == cat ]]; then broken cat 'printf xy; exit 1'
    else broken $tool 'exit 2'; fi
    for number file content in $KITTY .config/kitty/kitty.conf $'font_family Hack\n' \
        $KITTY .config/kitty/kitty.conf 'font_size 12' \
        $GHOSTTY .config/ghostty/config $'font-family = Hack\n' \
        $ALACRITTY .config/alacritty/alacritty.toml $'[font.normal]\nfamily = "Hack"' \
        $ALACRITTY .config/alacritty/alacritty.toml $'[window]'; do
        # With a final newline, only adding a line needs cat, and awk to replace.
        [[ $tool == cat && $content == *Hack$'\n' ]] && continue
        fresh
        mkdir -p "$HOME/${file:h}"
        print -rn -- "$content" > "$HOME/$file"
        cp "$HOME/$file" "$TMPROOT/before"
        run $number y
        cmp -s "$HOME/$file" "$TMPROOT/before" || die "$tool: $file holds: $(<"$HOME/$file")"
        silent 'Changed'
        no_backup
    done
    mend $tool
done
ok 'when awk, cat or tail fails, configs are left as they were'

# The last write itself breaks off: say so, and how to put the file back.
fresh
mkdir -p "$HOME/.config/kitty"
print 'font_family Hack' > "$HOME/.config/kitty/kitty.conf"
broken cat "case \$1 in */new) printf xy; exit 1 ;; esac; exec $(command -v cat) \"\$@\""
run $KITTY y
mend cat
said 'the file may be incomplete'
silent 'Changed. To undo'
line=$(sed -n 's/^.*Put it back with: //p' "$TMPROOT/output")
PATH=/usr/bin:/bin /bin/bash -c "$line"
holds "$HOME/.config/kitty/kitty.conf" 'font_family Hack'
ok 'a write that breaks off says so and prints the command that restores the file'

# ── Sample configs: existing setting, symlink, permissions, undo ─────
# check <number> <path under HOME> <content> <expected content>
check() {
    local number=$1 file=$HOME/$2 target=$TMPROOT/outside/${2:t} before=$3 after=$4
    rm -rf "${TMPROOT:?}/outside"
    mkdir -p "$TMPROOT/outside" "${file:h}"
    print -rn -- "$before" > "$target"
    chmod 600 "$target"
    ln -s "$target" "$file"
    cp "$target" "$TMPROOT/before"
    print -rn -- "$after" > "$TMPROOT/after"

    run $number y
    said "It is a symlink; the file that changes is $target"
    said 'Old: '
    said 'New: '
    [[ -L $file && $(readlink "$file") == "$target" ]] || die "$file is no longer the symlink"
    cmp -s "$target" "$TMPROOT/after" || die "$target holds: $(<"$target")"
    [[ $(mode "$target") == -rw------- ]] || die "permissions of $target changed"
    local kept=($(backups))
    [[ ${#kept} == 1 ]] || die "backups: $kept"
    cmp -s "$kept" "$TMPROOT/before" || die 'backup differs from the original'

    cp "$TMPROOT/output" "$TMPROOT/first"
    run $number
    silent 'Change it?'
    said 'Nothing to change'
    cmp -s "$target" "$TMPROOT/after" || die 'second run changed the file'
    cp "$TMPROOT/first" "$TMPROOT/output"
    undo
    cmp -s "$target" "$TMPROOT/before" || die 'undo did not restore the file'
    [[ -L $file ]] || die 'undo replaced the symlink'
    rm "$file" $kept
}

fresh
check $KITTY .config/kitty/kitty.conf \
"# my kitty
font_size 13.0
font_family      Fira Code
bold_font auto
# font_family Commented
background #000000
" \
"# my kitty
font_size 13.0
font_family $FONT
bold_font auto
# font_family Commented
background #000000
"
check $KITTY .config/kitty/kitty.conf $'font_size 12' $'font_size 12\nfont_family '"$FONT"$'\n'
ok 'kitty: the setting is replaced or added; everything else stays'

fresh
mkdir -p "$HOME/.config/kitty"
print 'include fonts.conf' > "$HOME/.config/kitty/kitty.conf"
print 'font_family Hack' > "$HOME/.config/kitty/fonts.conf"
run $KITTY y
said "File: $HOME/.config/kitty/fonts.conf"
holds "$HOME/.config/kitty/fonts.conf" "font_family $FONT"
holds "$HOME/.config/kitty/kitty.conf" 'include fonts.conf'
print 'globinclude kitty.d/*.conf' > "$HOME/.config/kitty/kitty.conf"
run $KITTY
silent 'Change it?'
said "font_family $FONT"
said 'does not follow'
ok 'kitty: a font set in an included file is changed there; unknown includes are left to you'

for config in .config/kitty/kitty.conf xdg-dirs/kitty/kitty.conf; do
    fresh
    export XDG_CONFIG_HOME="$HOME/xdg" XDG_CONFIG_DIRS="$HOME/xdg-dirs"
    mkdir -p "$HOME/${config:h}" "$XDG_CONFIG_HOME"
    print 'font_family Hack' > "$HOME/$config"
    run $KITTY y
    said "File: $HOME/$config"
    holds "$HOME/$config" "font_family $FONT"
    [[ ! -e $XDG_CONFIG_HOME/kitty ]] || die 'a new kitty.conf hides the real one'
    unset XDG_CONFIG_HOME XDG_CONFIG_DIRS
done
ok 'kitty: the config it loads is changed, not hidden by a new one'

for number file content in $KITTY .config/kitty/kitty.conf $'font_family Hack' \
    $GHOSTTY .config/ghostty/config $'font-family = Hack' \
    $GHOSTTY .config/ghostty/config $'font-family = '"$FONT" \
    $ALACRITTY .config/alacritty/alacritty.toml $'[font.normal]\nfamily = "Hack"' \
    $ALACRITTY .config/alacritty/alacritty.toml $'[font]\nnormal = { family = "Hack" }'; do
    fresh
    mkdir -p "$HOME/${file:h}"
    print -r -- $'\xef\xbb\xbf'"$content" > "$HOME/$file"
    cp "$HOME/$file" "$TMPROOT/before"
    run $number y
    silent 'Change it?'
    said 'byte order mark'
    cmp -s "$HOME/$file" "$TMPROOT/before" || die "$file changed"
done
ok 'a config that starts with a byte order mark is left alone and the line is printed'

fresh
check $GHOSTTY .config/ghostty/config \
"# ghostty
theme = Nord
font-family = \"Iosevka\"
font-family = Symbols
font-size = 14
" \
"# ghostty
theme = Nord
font-family = \"$FONT\"
font-family = Symbols
font-size = 14
"
check $GHOSTTY .config/ghostty/config.ghostty \
$'font-family = A\nfont-family = ""\nfont-family = B\n' \
$'font-family = A\nfont-family = ""\nfont-family = "'"$FONT"$'"\n'
check $GHOSTTY .config/ghostty/config $'theme = Nord\r\n' $'theme = Nord\r\nfont-family = "'"$FONT"$'"\r\n'
ok 'ghostty: the primary family is replaced or added, keeping fallbacks and line endings'

# ghostty_left <line of output>: nothing changes, the lines to add are printed.
ghostty_left() {
    cp -R "$HOME" "$TMPROOT/home.before"
    run $number
    silent 'Change it?'
    said "Not edited: $1"
    said "font-family = \"$FONT\""
    diff -r "$HOME" "$TMPROOT/home.before" > /dev/null || die 'something changed'
    rm -rf "${TMPROOT:?}/home.before"
}
number=$GHOSTTY
fresh
mkdir -p "$HOME/.config/ghostty"
print 'font-family = FromConfig' > "$HOME/.config/ghostty/config"
print 'font-family = FromConfigGhostty' > "$HOME/.config/ghostty/config.ghostty"
ghostty_left 'more than one file sets font-family.'
said "at the end of $HOME/.config/ghostty/config.ghostty"
print 'theme = Nord' > "$HOME/.config/ghostty/config.ghostty"
run $GHOSTTY y    # only one of the two sets it, and it loads first
holds "$HOME/.config/ghostty/config" "font-family = \"$FONT\""
print 'config-file = fonts' > "$HOME/.config/ghostty/config.ghostty"
ghostty_left "$HOME/.config/ghostty/config.ghostty reads other files"
number=3
fresh
export KERNEL=Darwin
mkdir -p "$HOME/Library/Application Support/com.mitchellh.ghostty" "$HOME/.config/ghostty"
print 'font-family = Menlo' > "$HOME/.config/ghostty/config"
print 'font-family = Monaco' > "$HOME/Library/Application Support/com.mitchellh.ghostty/config"
ghostty_left 'more than one file sets font-family.'
print 'theme = Nord' > "$HOME/Library/Application Support/com.mitchellh.ghostty/config"
run 3 y
holds "$HOME/.config/ghostty/config" "font-family = \"$FONT\""
ok 'ghostty: with includes, or two files that set the font, it prints the lines instead'

fresh
check $ALACRITTY .config/alacritty/alacritty.toml \
"# alacritty
[font]
size = 12.5

[font.normal]
family = \"Fira Code\" # mine
style = \"Regular\"

[font.bold]
family = \"Fira Code\"
" \
"# alacritty
[font]
size = 12.5

[font.normal]
family = \"$FONT\" # mine
style = \"Regular\"

[font.bold]
family = \"Fira Code\"
"
check $ALACRITTY .config/alacritty/alacritty.toml \
$'[font.normal]\nstyle = "Medium"\n[window]\n' \
$'[font.normal]\nfamily = "'"$FONT"$'"\nstyle = "Medium"\n[window]\n'
check $ALACRITTY .config/alacritty/alacritty.toml \
$'[general]\nimport = [\n  "a.toml",\n]\n[font]\nsize = 11\n' \
$'[general]\nimport = [\n  "a.toml",\n]\n[font]\nsize = 11\n[font.normal]\nfamily = "'"$FONT"$'"\n'
ok 'alacritty: a [font.normal] table is edited in place, or added'

for content in 'font = { size = 12 }' 'font.normal.style = "Bold"' $'[font]\nnormal = { style = "Bold" }' \
    $'[font]\nnormal = { family = "Hack", style = "Regular" }' 'font.normal.family = "Hack"' \
    $'[font]\nnormal.family = "Hack"' $'[font.normal]\nfamily = 3' $'x = """\n[font.normal]\n"""'; do
    fresh
    mkdir -p "$HOME/.config/alacritty"
    print -r -- "$content" > "$HOME/.config/alacritty/alacritty.toml"
    run $ALACRITTY
    silent 'Change it?'
    said "family = \"$FONT\""
    holds "$HOME/.config/alacritty/alacritty.toml" "$content"
done
fresh
mkdir -p "$HOME/.config/alacritty"
print 'font: {}' > "$HOME/.config/alacritty/alacritty.yml"
run $ALACRITTY
said 'alacritty migrate'
[[ ! -e $HOME/.config/alacritty/alacritty.toml ]]
ok 'alacritty: inline and dotted settings and old YAML configs are left alone'

fresh
run $WEZTERM
silent 'Change it?'
said 'built in as a fallback'
said "create $HOME/.wezterm.lua"
said "config.font = wezterm.font '$FONT'"
[[ -z $(print -r -- $HOME/*(ND)) ]] || die 'wrote something'
lua="local wezterm = require 'wezterm'
return { font = wezterm.font '$FONT' }"
for config in .wezterm.lua .config/wezterm/wezterm.lua; do
    fresh
    mkdir -p "$HOME/${config:h}"
    print -r -- "$lua" > "$HOME/$config"
    run $WEZTERM
    said "add this line to $HOME/$config"
    holds "$HOME/$config" "$lua"
done
print -r -- "$lua" > "$HOME/.wezterm.lua"
run $WEZTERM
said "add this line to $HOME/.wezterm.lua"
ok 'wezterm: only the line is printed, for the file WezTerm loads'

fresh
check $VSCODE .config/Code/User/settings.json \
'// settings
{
  /* terminal */
  "terminal.integrated.fontFamily": "Fira Code, monospace", // old
  "files.exclude": { "**/{a,b}": true, "x//y": false, },
  "terminal.integrated.fontSize": 13,
}
' \
"// settings
{
  /* terminal */
  \"terminal.integrated.fontFamily\": \"$FONT\", // old
  \"files.exclude\": { \"**/{a,b}\": true, \"x//y\": false, },
  \"terminal.integrated.fontSize\": 13,
}
"
check $VSCODE .config/Code/User/settings.json \
$'{\n\t"a": "}",\n\t"[python]": { "terminal.integrated.fontFamily": "x" }\n}' \
$'{\n\t"terminal.integrated.fontFamily": "'"$FONT"$'",\n\t"a": "}",\n\t"[python]": { "terminal.integrated.fontFamily": "x" }\n}'
check $VSCODE .config/Code/User/settings.json $'{}\n' \
$'{\n    "terminal.integrated.fontFamily": "'"$FONT"$'"\n}\n'
check $VSCODE .config/Code/User/settings.json $'{ // nothing yet\r\n}\r\n' \
$'{\r\n    "terminal.integrated.fontFamily": "'"$FONT"$'"\r\n // nothing yet\r\n}\r\n'
ok 'VS Code: the key is replaced or added, with comments and order kept'

for content in '' '[1]' '{ "a": 1' '{ "a" 1 }' '{ /* open }' '{} {}' \
    '{ "terminal.integrated.fontFamily": 3 }' \
    '{ "terminal.integrated.fontFamily": "a", "terminal.integrated.fontFamily": "b" }'; do
    fresh
    mkdir -p "$HOME/.config/Code/User"
    print -rn -- "$content" > "$HOME/.config/Code/User/settings.json"
    run $VSCODE
    silent 'Change it?'
    said 'could not be edited safely'
    holds "$HOME/.config/Code/User/settings.json" "$content"
done
fresh
run $VSCODE
said 'does not exist'
[[ ! -e $HOME/.config/Code ]]
ok 'VS Code: a file it cannot follow is left alone, and none is made for an absent VS Code'

fresh
konsole() {
    mkdir -p "$HOME/.config"
    print -r -- $'[Desktop Entry]\nDefaultProfile=Mine.profile\n\n[Other]\nDefaultProfile=No' > "$HOME/.config/konsolerc"
}
konsole
check $KONSOLE .local/share/konsole/Mine.profile \
$'[Appearance]\nColorScheme=Breeze\nFont=Hack,11,-1,5,50,0,0,0,0,0\n\n[General]\nName=Mine\n' \
$'[Appearance]\nColorScheme=Breeze\nFont='"$FONT"$',11,-1,5,50,0,0,0,0,0\n\n[General]\nName=Mine\n'
print -r -- $'[Appearance]\nColorScheme=Breeze' > "$HOME/.local/share/konsole/Mine.profile"
run $KONSOLE
silent 'Change it?'
said 'no profile of your own'
holds "$HOME/.local/share/konsole/Mine.profile" $'[Appearance]\nColorScheme=Breeze'
rm "$HOME/.config/konsolerc"
run $KONSOLE
silent 'Change it?'
said 'no profile of your own'
ok 'Konsole: only the family in the default profile changes; without a profile it explains'

gs_put() {
    local dir=$TMPROOT/gs/${1//\//_}
    mkdir -p "$dir"
    print -r -- "$3" > "$dir/$2"
}
gs() { cat "$TMPROOT/gs/${1//\//_}/$2" }
profile='org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:abc-123/'
for number schema key in $GNOME "$profile" font $PTYXIS org.gnome.Ptyxis font-name; do
    for use_system in true false; do
        fresh
        gs_put org.gnome.Terminal.ProfilesList default "'abc-123'"
        gs_put org.gnome.desktop.interface monospace-font-name "'Ubuntu Sans Mono 13'"
        gs_put "$schema" use-system-font $use_system
        gs_put "$schema" $key "'Source Code Pro Bold 11'"
        # The size in use: the system's while use-system-font is on.
        size=11; [[ $use_system == false ]] || size=13
        run $number n
        [[ $(gs "$schema" $key) == "'Source Code Pro Bold 11'" && $(gs "$schema" use-system-font) == $use_system ]]
        run $number y
        said "Old: use-system-font $use_system, $key 'Source Code Pro Bold 11'"
        said "New: use-system-font false, $key '$FONT $size'"
        [[ $(gs "$schema" $key) == "'$FONT $size'" && $(gs "$schema" use-system-font) == false ]]
        sed -n 's/^    gsettings /gsettings /p' "$TMPROOT/output" > "$TMPROOT/undo"
        run $number
        silent 'Change it?'
        said 'already set'
        /bin/bash "$TMPROOT/undo"
        [[ $(gs "$schema" $key) == "'Source Code Pro Bold 11'" && $(gs "$schema" use-system-font) == $use_system ]]
    done
    export GS_FORGETS=1
    run $number y
    said 'did not keep both values'
    silent 'Changed. To undo'
    unset GS_FORGETS
    # The second key is locked: the first has changed by then.
    gs_put "$schema" use-system-font true
    gs_put "$schema" $key "'Hack 11'"
    export GS_LOCKED=use-system-font
    run $number y
    unset GS_LOCKED
    said 'did not keep both values'
    [[ $(gs "$schema" $key) == "'$FONT 13'" ]]
    sed -n 's/^    gsettings /gsettings /p' "$TMPROOT/output" > "$TMPROOT/undo"
    /bin/bash "$TMPROOT/undo"
    [[ $(gs "$schema" $key) == "'Hack 11'" && $(gs "$schema" use-system-font) == true ]]
    for variation in "'Hack 11 @wght=500'" "'Hack 11 #tnum=1'"; do
        gs_put "$schema" use-system-font false
        gs_put "$schema" $key "$variation"
        run $number y
        silent 'Change it?'
        said 'has settings after its size'
        [[ $(gs "$schema" $key) == "$variation" ]]
    done
    fresh
    run $number
    silent 'Change it?'
    said 'settings were not found'
done
ok 'GNOME Terminal and Ptyxis: both keys change, the size is kept, the printed undo works'

# ── macOS terminals ──────────────────────────────────────────────────
fresh
export KERNEL=Darwin
print 'SFMono-Regular' > "$TMPROOT/terminal-font"
mkdir -p "$TMPROOT/Applications/iTerm.app"
run 0
said "$ITERM) [x] iTerm2"
said "$TERMINAL) [ ] Terminal (macOS)"
export TERM_PROGRAM=Apple_Terminal
run 0
said "$TERMINAL) [x] Terminal (macOS)"
unset TERM_PROGRAM
run $TERMINAL n
holds "$TMPROOT/terminal-font" SFMono-Regular
run $TERMINAL y
said 'Old: SFMono-Regular'
said 'New: JetBrainsMonoNFM-Regular'
holds "$TMPROOT/terminal-font" JetBrainsMonoNFM-Regular
undo_line=$(sed -n 's/^    osascript /osascript /p' "$TMPROOT/output")
run $TERMINAL
silent 'Change it?'
said 'already has the font'
/bin/bash -c "$undo_line"
holds "$TMPROOT/terminal-font" SFMono-Regular
export TERMINAL_MANGLES=1
run $TERMINAL y
unset TERMINAL_MANGLES
said 'Terminal did not take the font'
undo_line=$(sed -n 's/^    osascript /osascript /p' "$TMPROOT/output")
/bin/bash -c "$undo_line"
holds "$TMPROOT/terminal-font" SFMono-Regular
ok 'Terminal.app: the default profile changes through AppleScript and can be undone' 

: > "$TMPROOT/calls"
run $ITERM
silent 'Change it?'
said 'Python API'
said 'Profiles > your profile'
[[ ! -s $TMPROOT/calls ]]
ok 'iTerm2: the steps are printed and nothing is changed'

fresh
export KERNEL=Darwin
mkdir -p "$HOME/Library/Application Support/Code/User"
run 7 y
holds "$HOME/Library/Application Support/Code/User/settings.json" "{
    \"terminal.integrated.fontFamily\": \"$FONT\"
}"
undo
[[ ! -e "$HOME/Library/Application Support/Code/User/settings.json" ]]
ok 'VS Code on macOS: its settings are under Application Support, and a new file can be removed'

print 'Terminal font tests passed.'
