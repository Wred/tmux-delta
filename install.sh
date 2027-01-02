#!/usr/bin/env bash
# Bootstrap a clean Ubuntu, Arch or macOS account; run as yourself, not with sudo.
set -euo pipefail

if [[ ${1:-} == --help ]]; then
    echo 'Usage: bash install.sh'
    echo 'Installs dependencies, plugins and JetBrains Mono Nerd Font on Ubuntu 22.04+, Arch Linux or macOS,'
    echo 'creates ~/.tmux.conf, bootstraps Homebrew on macOS if needed,'
    echo 'and appends shell setup to ~/.zshrc. Refuses an existing tmux config.'
    echo 'At the end it offers to set the font in your terminals, asking before each change.'
    exit 0
fi
[[ $# == 0 ]] || { echo 'Usage: bash install.sh' >&2; exit 1; }
fail() { echo "tmux-delta: $*" >&2; exit 1; }

# Only major/minor matter for our minimums; tmux releases can have a letter suffix.
version_at_least() {
    [[ $1 =~ ^([0-9]+)\.([0-9]+) ]] &&
        (( 10#${BASH_REMATCH[1]} > $2 ||
           (10#${BASH_REMATCH[1]} == $2 && 10#${BASH_REMATCH[2]} >= $3) ))
}

case $(uname -s) in
    Darwin) platform=macos ;;
    Linux)
        [[ -r /etc/os-release ]] || fail 'Cannot identify this Linux distribution.'
        source /etc/os-release
        case ${ID:-} in
            ubuntu)
                version_at_least "${VERSION_ID:-}" 22 4 || fail 'Ubuntu 22.04 or newer is required.'
                platform=ubuntu ;;
            arch) platform=arch ;;
            *) fail 'Supported systems: Ubuntu 22.04+, Arch Linux and macOS.' ;;
        esac ;;
    *) fail 'Supported systems: Ubuntu 22.04+, Arch Linux and macOS.' ;;
esac

marker='# Installed by tmux-delta install.sh'
config="$HOME/.tmux.conf"
for other in "$HOME/.config/tmux/tmux.conf" "${XDG_CONFIG_HOME:-$HOME/.config}/tmux/tmux.conf"; do
    [[ ! -e $other && ! -L $other ]] || fail "Existing config: $other. Use the README's manual installation instead."
done
if [[ -e $config || -L $config ]]; then
    [[ -f $config && ! -L $config ]] && grep -qxF "$marker" "$config" \
        || fail "Existing config: $config. It has not been changed."
fi

sudo_cmd=()
if [[ $platform != macos ]] && (( EUID != 0 )); then
    command -v sudo >/dev/null || fail 'sudo is required to install system packages.'
    sudo_cmd=(sudo)
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case $platform in
    ubuntu)
        tool_path=/usr/local/bin
        "${sudo_cmd[@]}" apt-get update
        "${sudo_cmd[@]}" apt-get install -y ca-certificates curl git tmux fzf zsh jq gh direnv neovim fontconfig xz-utils ;;
    arch)
        tool_path=/usr/bin
        echo "Arch requires a full system upgrade; review pacman's confirmation prompt."
        "${sudo_cmd[@]}" pacman -Syu --needed ca-certificates curl git tmux fzf zsh jq github-cli direnv neovim fontconfig ttf-jetbrains-mono-nerd ;;
    macos)
        (( EUID != 0 )) || fail 'Run as your normal user; Homebrew must not run as root.'
        # An existing Homebrew may not yet be on PATH (especially on Apple Silicon).
        if ! command -v brew >/dev/null; then
            export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
        fi
        if ! command -v brew >/dev/null; then
            curl -fL --retry 3 https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh \
                -o "$tmp/homebrew-install.sh"
            /bin/bash "$tmp/homebrew-install.sh"
        fi
        brew_prefix=$(brew --prefix)
        tool_path="$brew_prefix/bin:$brew_prefix/sbin"
        export PATH="$tool_path:$PATH"
        brew install tmux fzf git zsh jq gh direnv neovim
        brew install --cask font-jetbrains-mono-nerd-font ;;
esac
export PATH="$tool_path:$PATH"
hash -r
# Verify pinned upstream archives before extracting or installing anything.
download() {
    curl -fL --retry 3 "$1" -o "$tmp/archive.tar"
    printf '%s  %s\n' "$2" "$tmp/archive.tar" | sha256sum -c -
}

if [[ $platform == ubuntu ]] && ! version_at_least "$(tmux -V | awk '{print $2}')" 3 6; then
    "${sudo_cmd[@]}" apt-get install -y build-essential pkg-config libevent-dev libncurses-dev bison
    download 'https://github.com/tmux/tmux/releases/download/3.6a/tmux-3.6a.tar.gz' \
        b6d8d9c76585db8ef5fa00d4931902fa4b8cbe8166f528f44fc403961a3f3759
    tar -xzf "$tmp/archive.tar" -C "$tmp"
    (
        cd "$tmp/tmux-3.6a"
        ./configure --prefix=/usr/local
        make -j"$(nproc)"
        "${sudo_cmd[@]}" make install
    )
    hash -r
fi

# Ubuntu 24.04's fzf 0.44 lacks the picker's `transform` action (added in 0.45).
if [[ $platform == ubuntu ]] && ! version_at_least "$(fzf --version | awk '{print $1}')" 0 45; then
    arch=$(dpkg --print-architecture)
    case $arch in
        amd64) checksum=20d43040c0e5f188a0c7b24590dd77b7a8ad511dadd37407312ecbdeb7a28831 ;;
        arm64) checksum=9411e9793b2f01e355b01ff20e9ebf31eed485b8ff85c9fd9ce0e8ef22f52c3e ;;
        *) fail "No bundled fzf upgrade for $arch; install fzf >= 0.45 and re-run." ;;
    esac
    download "https://github.com/junegunn/fzf/releases/download/v0.77.0/fzf-0.77.0-linux_${arch}.tar.gz" "$checksum"
    mkdir "$tmp/fzf"
    tar -xzf "$tmp/archive.tar" -C "$tmp/fzf"
    "${sudo_cmd[@]}" install -m 755 "$tmp/fzf/fzf" /usr/local/bin/fzf
    hash -r
fi

version_at_least "$(tmux -V | awk '{print $2}')" 3 6 || fail 'tmux >= 3.6 is required; check your packages and PATH.'
version_at_least "$(fzf --version | awk '{print $1}')" 0 45 || fail 'fzf >= 0.45 is required; check your packages and PATH.'

# Ubuntu has no Nerd Font package on all supported releases; keep it user-local.
if [[ $platform == ubuntu ]] && ! fc-match -f '%{family}\n' 'JetBrainsMono Nerd Font Mono' \
    | grep -qF 'JetBrainsMono Nerd Font Mono'; then
    download 'https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/JetBrainsMono.tar.xz' \
        04d5e8f903693f9dd13e16f867e994834e681eb3c72c0d337a770dcda09010cf
    mkdir "$tmp/nerdfont"
    tar -xJf "$tmp/archive.tar" -C "$tmp/nerdfont"
    font_dir="${XDG_DATA_HOME:-$HOME/.local/share}/fonts/JetBrainsMonoNerdFont"
    mkdir -p "$font_dir"
    cp "$tmp/nerdfont"/JetBrainsMonoNerdFontMono-*.ttf "$tmp/nerdfont/OFL.txt" "$font_dir/"
    fc-cache -f "$font_dir"
fi

plugins="$HOME/.tmux/plugins"
mkdir -p "$plugins"
clone() {
    local url=$1 dest=$2
    shift 2
    if [[ -e $dest || -L $dest ]]; then
        [[ -d $dest/.git ]] && [[ $(git -C "$dest" remote get-url origin) == "$url" ]] \
            || fail "Not the expected clone: $dest (left untouched)."
    else
        git clone --depth 1 "$@" "$url" "$dest"
    fi
}
clone https://github.com/tmux-plugins/tpm "$plugins/tpm"
clone https://github.com/Wred/tmux-delta.git "$plugins/tmux-delta"
clone https://github.com/catppuccin/tmux.git "$plugins/tmux" --branch v2.1.3

# Leave even installer-owned files alone on a re-run: the user may have edited them.
if [[ ! -e $config ]]; then
    {
        printf '%s\n' "$marker"
        printf 'set -g default-shell "%s"\n' "$(command -v zsh)"
        cat "$plugins/tmux-delta/examples/tmux.conf"
    } > "$tmp/tmux.conf"
    cp -n "$tmp/tmux.conf" "$config"
fi

zshrc="${ZDOTDIR:-$HOME}/.zshrc"
mkdir -p "$(dirname "$zshrc")" "$HOME/work"
if ! grep -qxF "$marker" "$zshrc" 2>/dev/null; then
    {
        printf '\n%s\n' "$marker"
        printf 'export PATH="$HOME/.tmux/plugins/tmux-delta/scripts:%s:$PATH"\n' "$tool_path"
        cat <<'EOF'
source "$HOME/.tmux/plugins/tmux-delta/scripts/gwt.zsh"
export TMUX_SESSIONIZER_SEARCH_DIRS="${TMUX_SESSIONIZER_SEARCH_DIRS:-$HOME/work}"
EOF
    } >> "$zshrc"
fi

cat <<'EOF'

tmux-delta installed. Start a fresh terminal, then run: tmux new -s delta
Press Ctrl-g for the picker. Put projects in ~/work (or change
TMUX_SESSIONIZER_SEARCH_DIRS in ~/.zshrc).

For GitHub features, run: gh auth login
Coding agents are not installed; hooks are wired when tmux-delta loads.
Your login shell and any running tmux server have not been changed.

JetBrains Mono Nerd Font is installed. Your terminal has to use it for the
status-bar icons.
EOF

# A clone from an earlier run may predate the script. The installation is done
# by now, so a failure here is not the installer's.
font_script="$plugins/tmux-delta/scripts/configure-terminal-font.sh"
if [[ -f $font_script ]]; then
    bash "$font_script" || echo "To set the font later, run: bash $font_script" >&2
else
    echo 'In your terminal preferences, select "JetBrainsMono Nerd Font Mono" as the font.'
fi
