#!/usr/bin/env zsh
# Installer smoke tests: fake packages/downloads, real files in a throwaway HOME.
# No network, root operations, or real tmux server.
source "${0:A:h}/lib/hermetic.zsh"

set -eu
REPO=${0:A:h:h}
# CI runs this suite on a Mac, and only this one: the check of every script in
# the system's bash, 3.2 there, goes with it.
[[ $OSTYPE != darwin* ]] || zsh "$REPO/tests/system-bash.test.sh"
REAL_ZSH=$(command -v zsh)   # a stub zsh shadows it on PATH below
TMPROOT=$(mktemp -d "$TMPDIR/install-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT
export FIXTURE="$TMPROOT" REPO
mkdir -p "$TMPROOT/bin"

# Redirect host-specific paths and uid in a disposable copy, not the installer.
installer=$(<"$REPO/install.sh")
installer=${installer//\/etc\/os-release/$TMPROOT\/os-release}
installer=${installer//\/usr\/local\/bin/$TMPROOT\/bin}
installer=${installer//\/opt\/homebrew/$TMPROOT\/opt\/homebrew}
installer=${installer//tool_path=\/usr\/bin/tool_path=$TMPROOT\/bin}
installer=${installer//EUID/INSTALL_TEST_EUID}
print -r -- "$installer" > "$TMPROOT/install.sh"

# Stubs run under `env bash`, which is 3.2 on macOS: there `set -e` ignores a
# failing `[[ ]]`, so any check that is not a case arm's last command needs
# an explicit `|| exit 1`.
cat > "$TMPROOT/bin/stub" <<'EOF'
#!/usr/bin/env bash
set -eu
name=${0##*/}
[[ $name == uname ]] || printf '%s %s\n' "$name" "$*" >> "$FIXTURE/calls"
case $name in
    uname) echo "${KERNEL:-Linux}" ;;
    sudo) exec "$@" ;;
    apt-get|pacman) [[ ${FAIL_PACKAGES:-0} == 0 ]] ;;
    brew)
        if [[ $1 == --prefix ]]; then
            echo "$BREW_PREFIX"
        else
            [[ $1 == install && ${FAIL_PACKAGES:-0} == 0 ]] || exit 1
            [[ $* != *--cask* || ${FAIL_FONT_PACKAGE:-0} == 0 ]]
        fi ;;
    dpkg) [[ $1 == --print-architecture ]] || exit 1; echo "${ARCH:-amd64}" ;;
    nproc) echo 2 ;;
    fc-match)
        if [[ ${FONT_PRESENT:-0} == 1 || -e $HOME/font-ready ]]; then
            echo 'JetBrainsMono Nerd Font Mono'
        else
            echo 'DejaVu Sans Mono'
        fi ;;
    fc-cache)
        [[ ${FAIL_FONT_CACHE:-0} == 0 ]] || exit 1
        [[ -f ${@: -1}/JetBrainsMonoNerdFontMono-Regular.ttf ]] || exit 1
        touch "$HOME/font-ready" ;;
    zsh) exit 0 ;;
    tmux) printf 'tmux %s\n' "$(<"$FIXTURE/tmux-version")" ;;
    fzf) printf '%s\n' "$(<"$FIXTURE/fzf-version")" ;;
    curl)
        [[ ${FAIL_DOWNLOAD:-0} == 0 ]] || exit 22
        if [[ $* == *Homebrew/install* ]]; then
            cat > "${@: -1}" <<'BOOTSTRAP'
#!/bin/bash
set -eu
[[ ${FAIL_BOOTSTRAP:-0} == 0 ]] || exit 1
mkdir -p "$BREW_PREFIX/bin"
ln -s "$FIXTURE/bin/stub" "$BREW_PREFIX/bin/brew"
BOOTSTRAP
        else
            touch "${@: -1}"
        fi ;;
    sha256sum)
        input=$(cat)
        [[ $input == *'archive.tar' && ${FAIL_CHECKSUM:-0} == 0 ]] ;;
    tar)
        [[ ${FAIL_EXTRACT:-0} == 0 ]] || exit 1
        dest=${@: -1}
        if [[ $dest == */nerdfont ]]; then
            printf 'font fixture\n' > "$dest/JetBrainsMonoNerdFontMono-Regular.ttf"
            printf 'license fixture\n' > "$dest/OFL.txt"
        elif [[ $dest == */fzf ]]; then
            touch "$dest/fzf"
        else
            mkdir -p "$dest/tmux-3.6a"
            printf '#!/bin/sh\nexit 0\n' > "$dest/tmux-3.6a/configure"
            chmod +x "$dest/tmux-3.6a/configure"
        fi ;;
    make) [[ $1 != install ]] || echo 3.6a > "$FIXTURE/tmux-version" ;;
    install) echo 0.77.0 > "$FIXTURE/fzf-version" ;;
    git)
        if [[ $1 == clone ]]; then
            dest=${@: -1}; url=${@: -2:1}
            mkdir -p "$dest/.git"
            echo "$url" > "$dest/.git/origin"
            if [[ $dest == */tmux-delta ]]; then
                mkdir -p "$dest/examples" "$dest/scripts"
                cp "$REPO/scripts/configure-terminal-font.sh" "$dest/scripts/"
                cp "$REPO/examples/tmux.conf" "$dest/examples/tmux.conf"
            fi
        else
            cat "$2/.git/origin"
        fi ;;
    *) echo "Unexpected command: $name" >&2; exit 99 ;;
esac
EOF
chmod +x "$TMPROOT/bin/stub"
for cmd in uname sudo apt-get pacman brew dpkg nproc fc-match fc-cache zsh tmux fzf curl sha256sum tar make install git; do
    ln -s stub "$TMPROOT/bin/$cmd"
done
# Keep a real Homebrew out of reach even on the macOS CI runner.
export PATH="$TMPROOT/bin:/usr/bin:/bin"
unset ZDOTDIR XDG_CONFIG_HOME XDG_DATA_HOME SSH_CONNECTION SSH_CLIENT SSH_TTY
fresh() {
    export HOME="$TMPROOT/home"
    rm -rf "$HOME"
    mkdir "$HOME"
    : > "$TMPROOT/calls"
    echo 3.6a > "$TMPROOT/tmux-version"
    echo 0.60.0 > "$TMPROOT/fzf-version"
    printf 'ID=ubuntu\nVERSION_ID=24.04\n' > "$TMPROOT/os-release"
    export INSTALL_TEST_EUID=1000 KERNEL=Linux BREW_PREFIX="$TMPROOT/homebrew"
    rm -rf "$TMPROOT/homebrew" "$TMPROOT/opt" "$TMPROOT/intel"
    [[ -e $TMPROOT/bin/brew ]] || ln -s stub "$TMPROOT/bin/brew"
    unset FAIL_PACKAGES FAIL_DOWNLOAD FAIL_CHECKSUM FAIL_BOOTSTRAP ARCH
    unset FONT_PRESENT FAIL_FONT_CACHE FAIL_FONT_PACKAGE FAIL_EXTRACT XDG_DATA_HOME
}
# Exercise the macOS system Bash (3.2), not a newer Homebrew shell, in CI.
run() { /bin/bash "$TMPROOT/install.sh" < /dev/null > "$TMPROOT/output" 2>&1 }
ok() { print -- "  ok   $1" }
no_calls() {
    if grep -qE "$1" "$TMPROOT/calls"; then
        print -u2 "unexpected command matching: $1"; exit 1
    fi
}
expect_failure() {
    if run; then print -u2 "installer unexpectedly succeeded${1:+ ($1)}"; exit 1; fi
}

fresh
run
grep -qF "set -g default-shell \"$TMPROOT/bin/zsh\"" "$HOME/.tmux.conf"
grep -qF 'TMUX_SESSIONIZER_SEARCH_DIRS' "$HOME/.zshrc"
[[ -d $HOME/work && -d $HOME/.tmux/plugins/tmux/.git ]]
[[ $(grep -c '^git clone' "$TMPROOT/calls") == 3 ]]
[[ $(grep -c '^curl ' "$TMPROOT/calls") == 1 ]]
grep -q 'nerd-fonts/releases/download/v3.5.1/JetBrainsMono.tar.xz' "$TMPROOT/calls"
[[ -f $HOME/.local/share/fonts/JetBrainsMonoNerdFont/JetBrainsMonoNerdFontMono-Regular.ttf ]]
[[ -f $HOME/.local/share/fonts/JetBrainsMonoNerdFont/OFL.txt && -f $HOME/font-ready ]]
ok 'fresh install sets up config, shell, plugins and a verified user-local Nerd Font'

grep -q '^No terminal to ask on, so no terminal settings were changed' "$TMPROOT/output"
grep -qF 'select "JetBrainsMono Nerd Font Mono"' "$TMPROOT/output"
[[ ! -e $HOME/.config && ! -e $HOME/.wezterm.lua ]]
ok 'without a terminal, the font script at the end changes nothing and says what to do'

fresh
export SSH_CONNECTION='192.0.2.1 50000 192.0.2.2 22'
run
grep -q '^This is an SSH session' "$TMPROOT/output"
unset SSH_CONNECTION
ok 'over SSH, the installer says to set the font on the computer with the terminal'

fresh
run

print '# user customization' >> "$HOME/.tmux.conf"
cp "$HOME/.tmux.conf" "$TMPROOT/expected.conf"
cp "$HOME/.zshrc" "$TMPROOT/expected.zshrc"
run
cmp "$HOME/.tmux.conf" "$TMPROOT/expected.conf"
cmp "$HOME/.zshrc" "$TMPROOT/expected.zshrc"
[[ $(grep -c '^git clone' "$TMPROOT/calls") == 3 ]]
[[ $(grep -c '^curl ' "$TMPROOT/calls") == 1 ]]
ok 're-run preserves edits and does not re-clone or re-download the installed font'

fresh
export FONT_PRESENT=1
run
no_calls '^(curl|fc-cache) '
ok 'an existing Nerd Font is reused without downloading or replacing it'

fresh
export XDG_DATA_HOME="$HOME/custom data"
mkdir -p "$XDG_DATA_HOME/fonts"
print 'keep me' > "$XDG_DATA_HOME/fonts/other.ttf"
run
[[ -f $XDG_DATA_HOME/fonts/JetBrainsMonoNerdFont/JetBrainsMonoNerdFontMono-Regular.ttf ]]
[[ $(<"$XDG_DATA_HOME/fonts/other.ttf") == 'keep me' ]]
ok 'Ubuntu respects XDG_DATA_HOME and preserves unrelated fonts'

for failure in FAIL_DOWNLOAD FAIL_CHECKSUM FAIL_EXTRACT FAIL_FONT_CACHE; do
    fresh
    export "$failure=1"
    expect_failure
    [[ ! -e $HOME/.tmux.conf ]]
    if [[ $failure == FAIL_DOWNLOAD || $failure == FAIL_CHECKSUM ]]; then
        no_calls '^(tar|fc-cache) '
        [[ ! -e $HOME/.local/share/fonts ]]
    fi
done
ok 'font download, checksum, extraction and cache failures stop installation'

for config in .tmux.conf .config/tmux/tmux.conf; do
    fresh
    mkdir -p "${HOME}/${config:h}"
    print '# user config' > "$HOME/$config"
    expect_failure
    [[ $(<"$HOME/$config") == '# user config' && ! -s $TMPROOT/calls ]]
done
fresh
ln -s "$TMPROOT/missing" "$HOME/.tmux.conf"
expect_failure
[[ -L $HOME/.tmux.conf && ! -s $TMPROOT/calls ]]
ok 'existing configs and dangling symlinks are refused before package installation'

fresh
export ZDOTDIR="$HOME/zsh" XDG_CONFIG_HOME="$HOME/xdg"
mkdir -p "$XDG_CONFIG_HOME/tmux"
touch "$XDG_CONFIG_HOME/tmux/tmux.conf"
expect_failure
[[ ! -s $TMPROOT/calls ]]
rm "$XDG_CONFIG_HOME/tmux/tmux.conf"
run
[[ -f $ZDOTDIR/.zshrc && ! -e $HOME/.zshrc ]]
unset ZDOTDIR XDG_CONFIG_HOME
ok 'respects XDG config conflicts and ZDOTDIR'

for arch in amd64 arm64; do
    fresh
    export ARCH=$arch
    echo 3.4 > "$TMPROOT/tmux-version"
    echo 0.44.1 > "$TMPROOT/fzf-version"
    run
    grep -q '^make install' "$TMPROOT/calls"
    grep -q "fzf-0.77.0-linux_${arch}.tar.gz" "$TMPROOT/calls"
    [[ $(grep -c '^sha256sum ' "$TMPROOT/calls") == 3 ]]
done
ok 'old Ubuntu tools trigger verified tmux and fzf upgrades on amd64 and arm64'

for failure in FAIL_DOWNLOAD FAIL_CHECKSUM; do
    fresh
    echo 3.4 > "$TMPROOT/tmux-version"
    export "$failure=1"
    expect_failure
    no_calls '^tar '
    [[ ! -e $HOME/.tmux.conf ]]
done
ok 'download and checksum failures stop before extraction or config changes'

fresh
export FAIL_PACKAGES=1
expect_failure
[[ ! -e $HOME/.tmux.conf ]]
ok 'package failure is fatal'

fresh
mkdir -p "$HOME/.tmux/plugins/tpm"
print 'do not overwrite' > "$HOME/.tmux/plugins/tpm/keep"
expect_failure
[[ $(<"$HOME/.tmux/plugins/tpm/keep") == 'do not overwrite' && ! -e $HOME/.tmux.conf ]]
ok 'unrelated plugin directories are preserved and rejected'

fresh
printf 'ID=arch\n' > "$TMPROOT/os-release"
run
grep -q '^pacman -Syu --needed .*github-cli' "$TMPROOT/calls"
grep -q '^pacman .*ttf-jetbrains-mono-nerd' "$TMPROOT/calls"
no_calls '^(apt-get|dpkg|brew|curl) '
[[ -f $HOME/.tmux.conf ]]
ok 'Arch uses a full pacman upgrade and the github-cli package, not Ubuntu tooling'

for prefix in "$TMPROOT/intel" "$TMPROOT/opt/homebrew"; do
    fresh
    export KERNEL=Darwin BREW_PREFIX=$prefix
    rm "$TMPROOT/os-release"
    mkdir -p "$BREW_PREFIX/bin"
    ln -s "$TMPROOT/bin/stub" "$BREW_PREFIX/bin/zsh"
    run
    grep -q '^brew install tmux fzf git zsh jq gh direnv neovim$' "$TMPROOT/calls"
    grep -q '^brew install --cask font-jetbrains-mono-nerd-font$' "$TMPROOT/calls"
    grep -qF "set -g default-shell \"$BREW_PREFIX/bin/zsh\"" "$HOME/.tmux.conf"
    grep -qF "$BREW_PREFIX/bin:$BREW_PREFIX/sbin:" "$HOME/.zshrc"
    no_calls '^(sudo|apt-get|pacman|dpkg|curl) '
done
ok 'macOS uses Homebrew without sudo, persisting its Intel or Apple Silicon paths'

fresh
export KERNEL=Darwin BREW_PREFIX="$TMPROOT/opt/homebrew"
rm "$TMPROOT/bin/brew"
run
grep -q 'Homebrew/install/HEAD/install.sh' "$TMPROOT/calls"
[[ -x $BREW_PREFIX/bin/brew && -f $HOME/.tmux.conf ]]
: > "$TMPROOT/calls"
run
no_calls '^curl '
ok 'macOS bootstraps missing Homebrew and finds it off PATH on a re-run'

for failure in FAIL_DOWNLOAD FAIL_BOOTSTRAP; do
    fresh
    export KERNEL=Darwin BREW_PREFIX="$TMPROOT/opt/homebrew" "$failure=1"
    rm "$TMPROOT/bin/brew"
    expect_failure
    [[ ! -e $HOME/.tmux.conf ]]
    no_calls '^brew '
done
ok 'Homebrew download or bootstrap failure stops installation'

for platform in arch macos; do
    fresh
    if [[ $platform == macos ]]; then export KERNEL=Darwin
    else printf 'ID=arch\n' > "$TMPROOT/os-release"; fi
    export FAIL_PACKAGES=1
    expect_failure "platform: $platform"
    [[ ! -e $HOME/.tmux.conf ]] || { print -u2 "config written (platform: $platform)"; exit 1; }
done
ok 'Homebrew and pacman failures are fatal'

fresh
export KERNEL=Darwin FAIL_FONT_PACKAGE=1
expect_failure
[[ ! -e $HOME/.tmux.conf ]]
ok 'Homebrew font installation failure is fatal'

fresh
export KERNEL=Darwin INSTALL_TEST_EUID=0
expect_failure
[[ ! -s $TMPROOT/calls ]]
ok 'macOS refuses root before running Homebrew'

for version in 3.5a unknown; do
    fresh
    printf 'ID=arch\n' > "$TMPROOT/os-release"
    echo "$version" > "$TMPROOT/tmux-version"
    expect_failure
    [[ ! -e $HOME/.tmux.conf ]]
done
fresh
export KERNEL=Darwin
echo 0.44.1 > "$TMPROOT/fzf-version"
expect_failure
[[ ! -e $HOME/.tmux.conf ]]
fresh
printf 'ID=arch\n' > "$TMPROOT/os-release"
echo 4.0 > "$TMPROOT/tmux-version"
echo 1.0 > "$TMPROOT/fzf-version"
run
ok 'portable version checks reject old or malformed versions and accept newer major versions'

for os in debian ubuntu; do
    fresh
    printf 'ID=%s\nVERSION_ID=20.04\n' "$os" > "$TMPROOT/os-release"
    expect_failure
    [[ ! -s $TMPROOT/calls ]]
done
fresh
export KERNEL=FreeBSD
expect_failure
[[ ! -s $TMPROOT/calls ]]
ok 'unsupported systems and old Ubuntu are rejected without side effects'

print 'Installer tests passed.'

# The macOS CI job runs only this file, and the font script the installer calls
# has to work there too: system Bash 3.2, BSD awk, sed and readlink.
if [[ $OSTYPE == darwin* ]]; then
    "$REAL_ZSH" "$REPO/tests/configure-terminal-font.test.sh"
fi
