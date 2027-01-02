#!/usr/bin/env bash
# Ask which terminals you use and set JetBrainsMono Nerd Font Mono in them.
#
# Run it on the computer where the terminal runs, not on a server you reach
# over SSH. It needs no other file of tmux-delta and runs in bash 3.2, so it
# can be copied there alone:
#
#   bash configure-terminal-font.sh
#
# Only the font family changes, and only after you have seen the old and the
# new value and answered yes. A changed file is backed up next to itself and
# the command that undoes the change is printed. Where a terminal has no safe,
# documented way to change the setting, the line to add is printed instead.
set -u

FONT='JetBrainsMono Nerd Font Mono'
# Terminal.app takes the PostScript name of one face, not a family.
FONT_PS='JetBrainsMonoNFM-Regular'
SCRIPT_URL='https://raw.githubusercontent.com/Wred/tmux-delta/main/scripts/configure-terminal-font.sh'

say() { printf '%s\n' "$*"; }
can_ask() { [[ -t 0 && -t 1 ]]; }

confirm() {
    local answer
    printf '  %s [y/N] ' "$1"
    IFS= read -r answer || { say; return 1; }
    case $answer in
        [yY]|[yY][eE][sS]) return 0 ;;
    esac
    say '  Not changed.'
    return 1
}

instructions() {
    say "In your terminal's preferences, select \"$FONT\" as the font."
    say 'Without it the status bar shows boxes or ? instead of icons.'
}

# Quote a value for a command the user can paste.
quoted() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

over_ssh() {
    [[ -n ${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-} ]] && return 0
    # A tmux server started at the desk keeps its old environment when it is
    # later attached over SSH; the session's environment is updated.
    [[ -n ${TMUX:-} ]] && command -v tmux >/dev/null &&
        tmux show-environment SSH_CONNECTION 2>/dev/null | grep -q '^SSH_CONNECTION='
}

font_installed() {
    local dir file
    if command -v fc-list >/dev/null; then
        fc-list : family 2>/dev/null | tr ',' '\n' | grep -qxF "$FONT" && return 0
    fi
    [[ $os == macos ]] || return 1
    for dir in "$HOME/Library/Fonts" /Library/Fonts; do
        for file in "$dir"/JetBrainsMonoNerdFontMono-*.ttf; do
            [[ -f $file ]] && return 0
        done
    done
    return 1
}

# ── Files ────────────────────────────────────────────────────────────────────

# The file a path leads to, following symlinks (macOS has no readlink -f).
real_file() {
    local path=$1 link hops=0
    while [[ -L $path ]]; do
        (( ++hops <= 40 )) || return 1
        link=$(readlink "$path") || return 1
        case $link in
            /*) path=$link ;;
            *) path=$(dirname "$path")/$link ;;
        esac
    done
    printf '%s\n' "$path"
}

# Every step that builds new content is checked: what a failed one leaves behind
# must never be written over a config.

# Status 0: $1 ends in a newline or is empty. 1: it does not. 2: cannot tell.
ends_in_newline() {
    local last
    [[ -s $1 ]] || return 0
    last=$(tail -c 1 "$1") || return 2
    [[ -z $last ]]
}

# A byte order mark hides the first line from a line-by-line reader.
has_bom() { [[ -f $1 && $(head -c 3 "$1" 2>/dev/null) == $'\xef\xbb\xbf' ]]; }

# Copy $1 to $2 with line $3 replaced by $4, keeping the line ending.
replace_line() {
    local content
    NEW_LINE=$4 LC_ALL=C awk -v n="$3" '
        NR == n { cr = sub(/\r$/, ""); $0 = ENVIRON["NEW_LINE"] (cr ? "\r" : "") }
        { print }' "$1" > "$2" || return 1
    ends_in_newline "$1"
    case $? in
        0) ;;
        1) content=$(cat "$2") || return 1
           printf '%s' "$content" > "$2" || return 1 ;;
        *) return 1 ;;
    esac
}

# Copy $1 (may be missing) to $2 with the lines in $3 added after line $4, or
# at the end without one.
add_lines() {
    local crlf=0
    if [[ -f $1 ]]; then
        grep -q $'\r$' "$1"
        case $? in
            0) crlf=1 ;;
            1) ;;
            *) return 1 ;;
        esac
    fi
    if [[ -n ${4:-} ]]; then
        NEW_LINE=$3 LC_ALL=C awk -v n="$4" -v crlf="$crlf" '
            { print }
            NR == n { printf "%s%s\n", ENVIRON["NEW_LINE"], (crlf ? "\r" : "") }' "$1" > "$2"
        return
    fi
    : > "$2" || return 1
    if [[ -f $1 ]]; then
        cat "$1" > "$2" || return 1
        ends_in_newline "$1"
        case $? in
            0) ;;
            1) if (( crlf )); then printf '\r\n' >> "$2"; else printf '\n' >> "$2"; fi || return 1 ;;
            *) return 1 ;;
        esac
    fi
    printf '%s\n' "$3" | awk -v crlf="$crlf" '{ printf "%s%s\n", $0, (crlf ? "\r" : "") }' >> "$2"
}

# The new content could not be built, so there is nothing safe to write.
unprepared() { say '  Could not prepare the change. Not changed.'; return 1; }

# Show what changes in file $1, ask, back it up and write the content of $2.
# $3 is the old value as shown to the user, $4 the new one.
apply_file() {
    local path=$1 new=$2 old=$3 shown=$4 target backup='' stamp n=0
    target=$(real_file "$path") || { say "  $path: too many symlinks, not changed."; return 1; }
    if [[ -e $target ]]; then
        [[ -f $target && -r $target && -w $target ]] || {
            say "  $target is not a file that can be written. Set the font there yourself:"
            say "    $shown"
            return 1
        }
        cmp -s "$target" "$new" && { say "  $path already has the font. Nothing to change."; return 0; }
        cp "$target" "$tmp/seen" || return 1
    fi
    say "  File: $path"
    [[ $target == "$path" ]] || say "  It is a symlink; the file that changes is $target"
    [[ -e $target ]] || say '  It does not exist yet and will be created.'
    say "  Old: $old"
    say "  New: $shown"
    confirm 'Change it?' || return 1
    if [[ -e $target ]]; then
        cmp -s "$target" "$tmp/seen" || {
            say '  The file changed while you were asked. Not changed; run this again.'
            return 1
        }
        stamp=$(date +%Y%m%d-%H%M%S)
        backup=$target.tmux-delta-$stamp.bak
        while [[ -e $backup || -L $backup ]]; do backup=$target.tmux-delta-$stamp-$((++n)).bak; done
        cp -p "$target" "$backup" || { say "  Could not write $backup. Not changed."; return 1; }
    elif ! mkdir -p "$(dirname "$target")"; then
        return 1
    fi
    # Writing into the file, not over it, keeps its permissions and its links.
    if ! cat "$new" > "$target"; then
        say "  Writing $target broke off, so the file may be incomplete."
        if [[ -n $backup ]]; then say "  Put it back with: cp $(quoted "$backup") $(quoted "$target")"
        else say "  Remove it with: rm $(quoted "$target")"; fi
        return 1
    fi
    if [[ -n $backup ]]; then
        say "  Changed. To undo: cp $(quoted "$backup") $(quoted "$target")"
    else
        say "  Created. To undo: rm $(quoted "$target")"
    fi
}

# ── Ghostty ──────────────────────────────────────────────────────────────────

# Ghostty reads "config" and then "config.ghostty" (since 1.3.0) in each folder,
# on macOS both folders, and the files named by config-file after all of them.
# The script edits only where that cannot matter: no config-file line, and the
# font set in one file at most.
setup_ghostty() {
    local dir=${XDG_CONFIG_HOME:-$HOME/.config}/ghostty file last='' files
    local setter='' unsure='' line n=0 value found=0 old=''
    files=("$dir/config" "$dir/config.ghostty")
    if [[ $os == macos ]]; then
        dir="$HOME/Library/Application Support/com.mitchellh.ghostty"
        files+=("$dir/config" "$dir/config.ghostty")
    fi
    for file in "${files[@]}"; do
        [[ -f $file ]] || continue
        last=$file
        has_bom "$file" && unsure="$file starts with a byte order mark."
        grep -q '^[[:space:]]*config-file[[:space:]]*=' "$file"
        case $? in
            0) unsure="$file reads other files (config-file)." ;;
            1) ;;
            *) unsure="$file cannot be read." ;;
        esac
        if grep -q '^[[:space:]]*font-family[[:space:]]*=' "$file"; then
            [[ -z $setter ]] || unsure="more than one file sets font-family."
            setter=$file
        fi
    done
    if [[ -n $unsure ]]; then
        say "  Not edited: $unsure"
        say "  Add these lines at the end of $last; the first drops the fonts set before:"
        say '    font-family = ""'
        say "    font-family = \"$FONT\""
        say '  If a file named by config-file sets font-family, change it there instead.'
        return 1
    fi
    # The first family after the last empty "font-family =" is the primary one.
    if [[ -n $setter ]]; then
        while IFS= read -r line || [[ -n $line ]]; do
            n=$((n + 1))
            line=${line%$'\r'}
            [[ $line =~ ^[[:space:]]*font-family[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
            value=${BASH_REMATCH[1]}
            value=${value%"${value##*[![:space:]]}"}
            [[ $value == \"*\" && ${#value} -ge 2 ]] && value=${value:1:${#value}-2}
            if [[ -z $value ]]; then found=0
            elif (( ! found )); then found=$n old=$value; fi
        done < "$setter"
    fi
    if (( found )); then
        [[ $old == "$FONT" ]] && { say "  $setter already has the font. Nothing to change."; return 0; }
        replace_line "$setter" "$tmp/new" "$found" "font-family = \"$FONT\"" || unprepared || return 1
        apply_file "$setter" "$tmp/new" "font-family = $old" "font-family = \"$FONT\"" || return 1
    else
        # "config" is read by every version.
        file=${last:-${XDG_CONFIG_HOME:-$HOME/.config}/ghostty/config}
        add_lines "$file" "$tmp/new" "font-family = \"$FONT\"" || unprepared || return 1
        apply_file "$file" "$tmp/new" '(font-family is not set)' "font-family = \"$FONT\"" || return 1
    fi
    say '  Reload Ghostty with ctrl+shift+, (cmd+shift+, on macOS) or restart it.'
}

# ── kitty ────────────────────────────────────────────────────────────────────

# Read one kitty file and what it includes, in order: the last font_family wins.
kitty_scan() {
    local file=$1 depth=$2 line n=0 word value
    [[ -f $file ]] || return 0
    (( depth <= 5 )) || { k_unsure=1; return 0; }
    has_bom "$file" && k_unsure=1
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        line=${line%$'\r'}
        # A leading backslash continues the line before.
        if [[ $line =~ ^[[:space:]]*\\ ]]; then
            [[ $k_file == "$file" && $k_line == $((n - 1)) ]] && k_unsure=1
            continue
        fi
        [[ $line =~ ^[[:space:]]*(font_family|include|globinclude|envinclude|geninclude)[[:space:]]+(.*)$ ]] || continue
        word=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        value=${value%"${value##*[![:space:]]}"}
        case $word in
            font_family) k_file=$file k_line=$n k_value=$value ;;
            include)
                case $value in
                    *'$'*) k_unsure=1; continue ;;
                    '~/'*) value=$HOME/${value#??} ;;
                    /*) ;;
                    *) value=$(dirname "$file")/$value ;;
                esac
                kitty_scan "$value" $((depth + 1)) ;;
            *) k_unsure=1 ;;
        esac
    done < "$file"
}

setup_kitty() {
    local file dir=${KITTY_CONFIG_DIRECTORY:-} candidate others system
    if [[ -z $dir ]]; then
        # kitty takes the first of these folders that has a kitty.conf. A new
        # file in an earlier one would hide the user's whole config.
        others=("${XDG_CONFIG_HOME:-$HOME/.config}/kitty" "$HOME/.config/kitty")
        [[ $os == macos ]] && others+=("$HOME/Library/Preferences/kitty")
        IFS=: read -r -a system <<< "${XDG_CONFIG_DIRS:-}"
        for candidate in ${system[@]+"${system[@]}"}; do
            [[ -n $candidate ]] && others+=("$candidate/kitty")
        done
        dir=${others[0]}
        for candidate in "${others[@]}"; do
            [[ -e $candidate/kitty.conf || -L $candidate/kitty.conf ]] && { dir=$candidate; break; }
        done
    fi
    file=$dir/kitty.conf
    k_file='' k_line=0 k_value='' k_unsure=0
    kitty_scan "$file" 0
    if [[ $k_value == "$FONT" || $k_value == "family=\"$FONT\"" || $k_value == "family='$FONT'" ]] && (( ! k_unsure )); then
        say "  $k_file already has the font. Nothing to change."
        return 0
    fi
    if (( k_unsure )); then
        say "  $file uses includes, continued lines or a byte order mark this script does not follow."
        say "  Add this line at the end of it, or change the font_family line that is in effect:"
        say "    font_family $FONT"
        return 1
    fi
    if [[ -n $k_file ]]; then
        replace_line "$k_file" "$tmp/new" "$k_line" "font_family $FONT" || unprepared || return 1
        apply_file "$k_file" "$tmp/new" "font_family $k_value" "font_family $FONT" || return 1
    else
        add_lines "$file" "$tmp/new" "font_family $FONT" || unprepared || return 1
        apply_file "$file" "$tmp/new" '(font_family is not set)' "font_family $FONT" || return 1
    fi
    say '  kitty reloads the file by itself; older versions need ctrl+shift+F5 or a restart.'
}

# ── Alacritty ────────────────────────────────────────────────────────────────

# Find where font.normal.family belongs. Only a [font.normal] table is edited.
# Prints "<what> <line>":
#   replace  the line in that table that sets the family
#   after    the table's header, when it has no family yet
#   append   no font.normal anywhere
#   same     the font is already set
#   manual   font.normal is set in any other way
alacritty_plan() {
    WANT=$FONT LC_ALL=C awk '
        BEGIN { q = "\047"; want = ENVIRON["WANT"]
                str = "(\"([^\"\\\\]|\\\\.)*\"|" q "[^" q "]*" q ")" }
        { sub(/\r$/, "") }
        /"""/ || index($0, q q q) { manual = 1 }
        /^[ \t]*(#|$)/ { next }
        /^[ \t]*\[\[?[^]=,]*\]\]?[ \t]*(#.*)?$/ {
            table = $0; sub(/#.*/, "", table); gsub("[][ \t\"" q "]", "", table)
            if (table == "font.normal") header = NR
            next
        }
        {
            key = $0; sub(/=.*/, "", key); gsub("[ \t\"" q "]", "", key)
            if (key == $0) next
            full = table == "" ? key : table "." key
            if (full != "font" && full !~ /^font\.normal(\.|$)/) next
            if (table != "font.normal") manual = 1
            else if (key == "family") {
                if (!match($0, "=[ \t]*" str)) { manual = 1; next }
                v = substr($0, RSTART, RLENGTH); sub(/^=[ \t]*/, "", v)
                line = NR; old = substr(v, 2, length(v) - 2)
            }
        }
        END {
            if (manual) print "manual 0"
            else if (line) print (old == want ? "same" : "replace"), line
            else if (header) print "after " header
            else print "append 0"
        }' "$1"
}

setup_alacritty() {
    local base=${XDG_CONFIG_HOME:-$HOME/.config} file='' candidate what line old new_line
    local setting="family = \"$FONT\""
    for candidate in "$base/alacritty/alacritty.toml" "$base/alacritty.toml" \
        "$HOME/.config/alacritty/alacritty.toml" "$HOME/.alacritty.toml"; do
        [[ -e $candidate || -L $candidate ]] && { file=$candidate; break; }
    done
    if [[ -z $file ]]; then
        # Creating a TOML file would make Alacritty stop reading an old YAML one.
        for candidate in "$base/alacritty/alacritty.yml" "$base/alacritty.yml" "$HOME/.alacritty.yml"; do
            if [[ -e $candidate ]]; then
                say "  $candidate is in the old YAML format. Run \"alacritty migrate\", then this again,"
                say "  or set font.normal.family to \"$FONT\" yourself."
                return 1
            fi
        done
        file=$base/alacritty/alacritty.toml
    fi
    what='append' line=0
    if [[ -f $file ]]; then
        read -r what line <<< "$(alacritty_plan "$file")"
        has_bom "$file" && what=manual
    fi
    case $what in
        same) say "  $file already has the font. Nothing to change."; return 0 ;;
        replace)
            old=$(sed -n "${line}p" "$file"); old=${old%$'\r'}
            new_line=$(WANT=$FONT LC_ALL=C awk -v n="$line" '
                BEGIN { q = "\047"; str = "(\"([^\"\\\\]|\\\\.)*\"|" q "[^" q "]*" q ")" }
                NR == n {
                    sub(/\r$/, "")
                    match($0, "=[ \t]*" str)
                    head = substr($0, 1, RSTART - 1); hit = substr($0, RSTART, RLENGTH)
                    tail = substr($0, RSTART + RLENGTH)
                    match(hit, /=[ \t]*/)
                    print head substr(hit, 1, RSTART + RLENGTH - 1) "\"" ENVIRON["WANT"] "\"" tail
                }' "$file") && [[ -n $new_line ]] || { unprepared; return 1; }
            replace_line "$file" "$tmp/new" "$line" "$new_line" || unprepared || return 1
            apply_file "$file" "$tmp/new" "$old" "$new_line" || return 1 ;;
        after)
            add_lines "$file" "$tmp/new" "$setting" "$line" || unprepared || return 1
            apply_file "$file" "$tmp/new" '([font.normal] has no family)' "$setting under [font.normal]" || return 1 ;;
        append)
            add_lines "$file" "$tmp/new" "[font.normal]"$'\n'"$setting" || unprepared || return 1
            apply_file "$file" "$tmp/new" '(font.normal is not set)' "[font.normal] $setting" || return 1 ;;
        *)
            say "  Not edited: $file sets the font in a way this script does not change"
            say '  (an inline or dotted setting, or a byte order mark). Make font.normal.family'
            say "  \"$FONT\" there. As a table that is:"
            say '    [font.normal]'
            say "    $setting"
            return 1 ;;
    esac
    say '  Alacritty reloads the file by itself unless live_config_reload is off.'
}

# ── WezTerm ──────────────────────────────────────────────────────────────────

# WezTerm's config is a Lua program, so the line is only printed. The icons do
# not depend on it: WezTerm falls back to Nerd Font symbols that it ships with.
setup_wezterm() {
    local file='' candidate line="config.font = wezterm.font '$FONT'"
    # The order WezTerm loads in, which is not the one its documentation draws.
    for candidate in "${WEZTERM_CONFIG_FILE:-}" "$HOME/.wezterm.lua" \
        "${XDG_CONFIG_HOME:-$HOME/.config}/wezterm/wezterm.lua" \
        "$HOME/.config/wezterm/wezterm.lua"; do
        [[ -n $candidate && ( -e $candidate || -L $candidate ) ]] && { file=$candidate; break; }
    done
    say '  WezTerm has the Nerd Font symbols built in as a fallback, so the icons show'
    say '  without a change.'
    if [[ -n $file ]]; then
        say "  To use this font all the same, add this line to $file"
        say '  before "return config", in place of any config.font line you have:'
        say "    $line"
        say '  If the file returns a table written out as "return { ... }", put this in it:'
        say "    font = require('wezterm').font '$FONT',"
    else
        say "  To use this font all the same, create $HOME/.wezterm.lua with:"
        say "    local wezterm = require 'wezterm'"
        say '    local config = {}'
        say "    $line"
        say '    return config'
    fi
    return 1
}

# ── VS Code ──────────────────────────────────────────────────────────────────

# Rewrite settings.json text with the key set, touching nothing else. Comments
# and trailing commas are allowed. Exit status: 0 written to stdout (the old
# value goes to the file in OLD), 3 already set, 4 not safe to edit.
vscode_edit() {
    KEY='terminal.integrated.fontFamily' WANT=$FONT OLD=$2 LC_ALL=C awk '
        { text = text (NR > 1 ? "\n" : "") $0 }
        function blank(    c, e) {
            for (;;) {
                c = substr(text, p, 1)
                if (c != "" && index(" \t\r\n", c)) p++
                else if (substr(text, p, 2) == "//") {
                    while (p <= len && substr(text, p, 1) != "\n") p++
                } else if (substr(text, p, 2) == "/*") {
                    e = index(substr(text, p + 2), "*/")
                    if (!e) exit 4
                    p += e + 3
                } else return
            }
        }
        function string(    c, from) {
            from = p++
            while (p <= len) {
                c = substr(text, p, 1)
                if (c == "\\") p += 2
                else if (c == "\"") { p++; return substr(text, from, p - from) }
                else if (c == "\n") exit 4
                else p++
            }
            exit 4
        }
        function value(    c, depth) {
            c = substr(text, p, 1)
            if (c == "\"") { string(); return }
            if (c == "{" || c == "[") {
                depth = 0
                do {
                    blank(); c = substr(text, p, 1)
                    if (c == "") exit 4
                    if (c == "\"") { string(); continue }
                    if (c == "{" || c == "[") depth++
                    else if (c == "}" || c == "]") depth--
                    p++
                } while (depth)
                return
            }
            if (c == "" || index(",:]}", c)) exit 4
            while (p <= len && !index(",}] \t\r\n/", substr(text, p, 1))) p++
        }
        END {
            key = ENVIRON["KEY"]; new = "\"" ENVIRON["WANT"] "\""
            len = length(text); p = 1
            if (substr(text, 1, 3) == "\357\273\277") p = 4
            blank()
            if (substr(text, p, 1) != "{") exit 4
            open = p++; members = 0
            for (;;) {
                blank()
                c = substr(text, p, 1)
                if (c == "}") break
                if (c != "\"") exit 4
                name = string(); blank()
                if (substr(text, p, 1) != ":") exit 4
                p++; blank()
                from = p; value(); members++
                if (name == "\"" key "\"") { count++; at = from; till = p }
                blank()
                c = substr(text, p, 1)
                if (c == ",") p++
                else if (c != "}") exit 4
            }
            p++; blank()
            if (p <= len || count > 1) exit 4
            if (count) {
                old = substr(text, at, till - at)
                if (substr(old, 1, 1) != "\"") exit 4
                first = substr(old, 2, length(old) - 2)
                sub(/,.*/, "", first); gsub(/^[ \t\047]+|[ \t\047]+$/, "", first)
                if (first == ENVIRON["WANT"]) exit 3
                printf "%s", old > ENVIRON["OLD"]
                printf "%s%s%s", substr(text, 1, at - 1), new, substr(text, till)
            } else {
                eol = index(text, "\r\n") ? "\r\n" : "\n"
                rest = substr(text, open + 1)
                indent = "    "
                if (match(rest, /\n[ \t]+"/)) indent = substr(rest, RSTART + 1, RLENGTH - 2)
                entry = eol indent "\"" key "\": " new (members ? "," : "")
                if (rest !~ /^[ \t]*\r?\n/) entry = entry eol
                printf "%s%s%s", substr(text, 1, open), entry, rest
            }
        }' "$1"
}

setup_vscode() {
    local dir file status old
    local line="\"terminal.integrated.fontFamily\": \"$FONT\""
    if [[ $os == macos ]]; then dir="$HOME/Library/Application Support/Code/User"
    else dir=${XDG_CONFIG_HOME:-$HOME/.config}/Code/User; fi
    file=$dir/settings.json
    if [[ ! -d $dir ]]; then
        say "  $dir does not exist (VS Code not started yet, or installed another way)."
        say '  In its user settings (command "Preferences: Open User Settings (JSON)") add:'
        say "    $line"
        return 1
    fi
    if [[ -e $file || -L $file ]]; then
        rm -f "$tmp/old"
        vscode_edit "$file" "$tmp/old" > "$tmp/new"
        status=$?
        case $status in
            0) ;;
            3) say "  $file already has the font. Nothing to change."; return 0 ;;
            *)
                say "  $file could not be edited safely. Set this in it, inside the outer braces:"
                say "    $line"
                return 1 ;;
        esac
        # awk read the file line by line: restore the newline at the end.
        ends_in_newline "$file"
        case $? in
            0) [[ ! -s $file ]] || printf '\n' >> "$tmp/new" || unprepared || return 1 ;;
            1) ;;
            *) unprepared; return 1 ;;
        esac
        old='(terminal.integrated.fontFamily is not set)'
        [[ -f $tmp/old ]] && old="\"terminal.integrated.fontFamily\": $(cat "$tmp/old")"
    else
        printf '{\n    %s\n}\n' "$line" > "$tmp/new" || unprepared || return 1
        old='(no user settings file)'
    fi
    apply_file "$file" "$tmp/new" "$old" "$line" || return 1
    say '  VS Code applies it right away. Other VS Code profiles have their own settings.'
}

# ── GNOME Terminal and Ptyxis ────────────────────────────────────────────────

# The size at the end of a font description such as 'Monospace 12'.
font_size() {
    local value=${1#\'}
    value=${value%\'}
    [[ $value =~ [[:space:]]([0-9]+(\.[0-9]+)?(px)?)$ ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# Set the two keys both terminals have: $1 is schema[:path], $2 the font key.
gsettings_font() {
    local schema=$1 key=$2 use_system font used size new
    use_system=$(gsettings get "$schema" use-system-font 2>/dev/null) &&
        font=$(gsettings get "$schema" "$key" 2>/dev/null) || return 2
    # The size in use is the system font's while use-system-font is on.
    used=$font
    [[ $use_system != true ]] ||
        used=$(gsettings get org.gnome.desktop.interface monospace-font-name 2>/dev/null)
    [[ -n $used ]] || used=$font
    # Variations and features follow the size and would be lost with it.
    if [[ $used == *' @'* || $used == *' #'* ]]; then
        say "  Not changed: the font in use, $used, has settings after its size."
        say "  Choose \"$FONT\" in the terminal's preferences, which keeps them to you."
        return 1
    fi
    size=$(font_size "$used")
    new="'$FONT${size:+ $size}'"
    [[ $use_system == false && $font == "$new" ]] && { say '  The font is already set. Nothing to change.'; return 0; }
    say "  Setting: $schema"
    say "  Old: use-system-font $use_system, $key $font"
    say "  New: use-system-font false, $key $new"
    confirm 'Change it?' || return 1
    if gsettings set "$schema" "$key" "$new" && gsettings set "$schema" use-system-font false &&
        [[ $(gsettings get "$schema" "$key") == "$new" &&
            $(gsettings get "$schema" use-system-font) == false ]]; then
        say '  Changed. To undo:'
        gsettings_undo "$schema" "$key" "$use_system" "$font"
        return 0
    fi
    say '  gsettings did not keep both values. Run this from inside your desktop session.'
    say '  One of them may have changed. To put the old ones back:'
    gsettings_undo "$schema" "$key" "$use_system" "$font"
    return 1
}

gsettings_undo() {
    say "    gsettings set $(quoted "$1") use-system-font $3"
    say "    gsettings set $(quoted "$1") $2 $(quoted "$4")"
}

setup_gnome_terminal() {
    local uuid='' status=2
    if command -v gsettings >/dev/null; then
        uuid=$(gsettings get org.gnome.Terminal.ProfilesList default 2>/dev/null)
        uuid=${uuid#\'} uuid=${uuid%\'}
        if [[ -n $uuid ]]; then
            say '  This changes the default profile. Other profiles stay as they are.'
            gsettings_font "org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:$uuid/" font
            status=$?
        fi
    fi
    (( status == 2 )) || return "$status"
    say "  GNOME Terminal's settings were not found. In it, open Preferences > your profile,"
    say "  enable \"Custom font\" and choose \"$FONT\"."
    return 1
}

setup_ptyxis() {
    local status=2
    if command -v gsettings >/dev/null; then
        gsettings_font org.gnome.Ptyxis font-name
        status=$?
    fi
    (( status == 2 )) || return "$status"
    say "  Ptyxis's settings were not found. In it, open Preferences > Appearance, turn off"
    say "  \"Use System Font\" and choose \"$FONT\"."
    return 1
}

# ── Konsole ──────────────────────────────────────────────────────────────────

# The value of key $3 in group $2 of a KDE config file, and its line number.
kde_value() {
    [[ -f $1 ]] || return 0
    GROUP="[$2]" KEY=$3 LC_ALL=C awk '
        { sub(/\r$/, "") }
        /^\[/ { inside = ($0 == ENVIRON["GROUP"]); next }
        inside && index($0, "=") {
            k = substr($0, 1, index($0, "=") - 1); gsub(/^[ \t]+|[ \t]+$/, "", k)
            if (k == ENVIRON["KEY"]) { line = NR; v = substr($0, index($0, "=") + 1) }
        }
        END { if (line) print line " " v }' "$1"
}

setup_konsole() {
    local config=${XDG_CONFIG_HOME:-$HOME/.config} data=${XDG_DATA_HOME:-$HOME/.local/share}
    local name file font found
    found=$(kde_value "$config/konsolerc" 'Desktop Entry' DefaultProfile)
    name=${found#* }
    file=$data/konsole/$name
    if [[ -n $found && -n $name && -f $file ]]; then
        found=$(kde_value "$file" Appearance Font)
        font=${found#* }
        if [[ $font == *,* ]]; then
            [[ ${font%%,*} == "$FONT" ]] && { say "  $file already has the font. Nothing to change."; return 0; }
            replace_line "$file" "$tmp/new" "${found%% *}" "Font=$FONT,${font#*,}" || unprepared || return 1
            apply_file "$file" "$tmp/new" "Font=$font" "Font=$FONT,${font#*,}" || return 1
            say '  Close all Konsole windows and start it again.'
            return 0
        fi
    fi
    say '  There is no profile of your own that sets a font. In Konsole, open'
    say '  Settings > Edit Current Profile (or Create New Profile) > Appearance, choose'
    say "  \"$FONT\" as the font, and make that profile the default."
    return 1
}

# ── macOS terminals ──────────────────────────────────────────────────────────

setup_iterm2() {
    say '  A script can change an iTerm2 profile only through its Python API, which you'
    say '  would have to enable first. By hand it is quicker: in iTerm2, open Settings >'
    say '  Profiles > your profile > Text > Font and choose'
    say "  \"$FONT\". Leave the size as it is."
    return 1
}

terminal_app() { osascript -e "tell application \"Terminal\" to $1"; }

terminal_app_undo() {
    say "    osascript -e $(quoted "tell application \"Terminal\" to set font name of default settings to \"$1\"")"
}

setup_terminal_app() {
    local profile old
    if command -v osascript >/dev/null &&
        profile=$(terminal_app 'get name of default settings') &&
        old=$(terminal_app 'get font name of default settings'); then
        [[ $old == "$FONT_PS" ]] && { say "  Profile \"$profile\" already has the font. Nothing to change."; return 0; }
        say "  Setting: font of Terminal's default profile, \"$profile\""
        say "  Old: $old"
        say "  New: $FONT_PS"
        confirm 'Change it?' || return 1
        if terminal_app "set font name of default settings to \"$FONT_PS\"" &&
            [[ $(terminal_app 'get font name of default settings') == "$FONT_PS" ]]; then
            say '  Changed. It applies to new windows. To undo:'
            terminal_app_undo "$old"
            return 0
        fi
        say '  Terminal did not take the font. In case it changed all the same, to undo:'
        terminal_app_undo "$old"
    fi
    say "  In Terminal, open Settings > Profiles > your profile > Text > Font > Change and"
    say "  choose \"$FONT\". Leave the size as it is."
    return 1
}

# ── Asking ───────────────────────────────────────────────────────────────────

label() {
    case $1 in
        gnome_terminal) echo 'GNOME Terminal' ;;
        ptyxis) echo Ptyxis ;;
        konsole) echo Konsole ;;
        iterm2) echo iTerm2 ;;
        terminal_app) echo 'Terminal (macOS)' ;;
        ghostty) echo Ghostty ;;
        wezterm) echo WezTerm ;;
        kitty) echo kitty ;;
        alacritty) echo Alacritty ;;
        vscode) echo "VS Code's terminal" ;;
        other) echo 'Other' ;;
    esac
}

has_app() { [[ $os == macos && ( -d "/Applications/$1.app" || -d "$HOME/Applications/$1.app" ) ]]; }

detected() {
    local program=${TERM_PROGRAM:-}
    case $1 in
        gnome_terminal) command -v gnome-terminal >/dev/null ;;
        ptyxis) command -v ptyxis >/dev/null ;;
        konsole) command -v konsole >/dev/null ;;
        iterm2) [[ $program == iTerm.app ]] || has_app iTerm ;;
        # Every Mac has it, so only mark it when it is the one in use.
        terminal_app) [[ $program == Apple_Terminal ]] ;;
        ghostty) [[ $program == ghostty ]] || command -v ghostty >/dev/null || has_app Ghostty ;;
        wezterm) [[ $program == WezTerm ]] || command -v wezterm >/dev/null || has_app WezTerm ;;
        kitty) command -v kitty >/dev/null || has_app kitty ;;
        alacritty) command -v alacritty >/dev/null || has_app Alacritty ;;
        vscode) [[ $program == vscode ]] || command -v code >/dev/null || has_app 'Visual Studio Code' ;;
        *) return 1 ;;
    esac
}

main() {
    local os terminals marked=() i answer words word chosen mark manual=0

    case ${1:-} in
        --help|-h)
            say 'Usage: bash configure-terminal-font.sh'
            say "Asks which terminals you use and sets \"$FONT\" in them,"
            say 'showing each change and asking first. Run it where the terminal runs.'
            return 0 ;;
        '') ;;
        *) say 'Usage: bash configure-terminal-font.sh' >&2; return 1 ;;
    esac

    if over_ssh; then
        say "This is an SSH session: the terminal runs on your own computer, so nothing here was"
        say 'changed. Install the font there and run this script there:'
        say "  curl -fsSLO $SCRIPT_URL"
        say '  bash configure-terminal-font.sh'
        say
        instructions
        return 0
    fi
    if ! can_ask; then
        say 'No terminal to ask on, so no terminal settings were changed.'
        instructions
        return 0
    fi
    case $(uname -s) in
        Darwin) os=macos terminals=(iterm2 terminal_app ghostty wezterm kitty alacritty vscode other) ;;
        *) os=linux terminals=(gnome_terminal ptyxis konsole ghostty wezterm kitty alacritty vscode other) ;;
    esac
    if ! font_installed; then
        say "\"$FONT\" is not installed on this computer, so nothing was changed."
        say 'Install it (https://www.nerdfonts.com/font-downloads, "JetBrainsMono"; on macOS:'
        say 'brew install --cask font-jetbrains-mono-nerd-font) and run this again.'
        return 1
    fi

    say
    say "Which terminals do you use? The font \"$FONT\" is set in them."
    for (( i = 0; i < ${#terminals[@]}; i++ )); do
        mark=' '
        if detected "${terminals[i]}"; then mark=x marked+=("$((i + 1))"); fi
        printf '  %2d) [%s] %s\n' $((i + 1)) "$mark" "$(label "${terminals[i]}")"
    done
    while :; do
        printf 'Numbers, separated by spaces; Enter for those marked [x]; 0 for none: '
        IFS= read -r answer || { say; answer=0; }
        answer=${answer//,/ }
        [[ -n ${answer// /} ]] || answer="${marked[*]:-0}"
        chosen=' '
        # read, not an unquoted expansion: "?" must not turn into file names.
        read -r -a words <<< "$answer"
        for word in ${words[@]+"${words[@]}"}; do
            if [[ $word == 0 || $word == none ]]; then continue; fi
            if [[ ! $word =~ ^[1-9][0-9]?$ ]] || (( word > ${#terminals[@]} )); then
                say "Not one of the numbers: $word"
                continue 2
            fi
            [[ $chosen == *" $word "* ]] || chosen+="$word "
        done
        break
    done
    [[ $chosen != ' ' ]] || { say; instructions; return 0; }

    tmp=$(mktemp -d) || return 1
    trap 'rm -rf "${tmp:?}"' EXIT
    for (( i = 0; i < ${#terminals[@]}; i++ )); do
        [[ $chosen == *" $((i + 1)) "* ]] || continue
        say
        say "$(label "${terminals[i]}"):"
        if [[ ${terminals[i]} == other ]]; then
            instructions
        else
            "setup_${terminals[i]}" || manual=1
        fi
    done
    if (( manual )); then
        say
        say 'Some settings were not changed; see above.'
    fi
    return 0
}

main "$@"
