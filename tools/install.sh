#!/usr/bin/env bash
# Install Romacs for the current user on x86_64 or aarch64 Linux or experimental Apple Silicon macOS.
#
#   curl -fsSL https://romacs.org/install.sh | bash
#
# Arguments, after `bash -s --' when piped:
#
#   --with-cef    install the CEF browser runtime if missing
#   --with-mpv    Install libmpv for media playback via Homebrew (macOS)
#   --no-mpv      Skip Homebrew media setup
#   --no-cef      skip CEF browser runtime setup
#   --yes, -y     accept prompts non-interactively (includes CEF and, on macOS, mpv unless skipped)
#   --no-compile  accepted for compatibility (nothing compiles at install)
#   --uninstall   remove the installation; your init and data stay
#   --help, -h    show this usage summary
#
# Environment overrides (useful for offline or CI testing):
#
#   ROMACS_RELEASES         base URL for Romacs release downloads
#   ROMACS_OS_RELEASE       colon-separated os-release files, the first readable
#                           one read (default: /etc/os-release:/usr/lib/os-release)
#   ROMACS_CEF_URL          override CEF minimal tarball URL
#   ROMACS_CEF_SHA256       expected SHA-256 hex digest for the CEF archive
#   ROMACS_CEF_SEARCH_PATH  colon-separated CEF runtime search directories
#   ROMACS_LDCONFIG         override ldconfig binary for library checks
#   ROMACS_VULKAN_ICD_DIR   override Vulkan ICD directory check
#   ROMACS_TTY              readable input file for scripted prompt testing
#   NO_COLOR                non-empty disables ANSI colors
#
# It verifies the release against its SHA256SUMS and installs under
# ~/.local. Romacs's first start prepares its startup image, which its
# window shows as it goes, and its Lisp compiles in the background while
# it is idle (lisp/session/romacs-precompile.el). It asks before using
# sudo, and only to install missing system libraries or Arch's cef
# package. The whole script runs inside `main', so a truncated download
# executes nothing.
set -euo pipefail

releases=${ROMACS_RELEASES:-https://github.com/romacs-org/romacs/releases}
platform=''
arch=''
framework='Chromium Embedded Framework.framework'
name=''
opt=$HOME/.local/opt
prefix=''
bin=$HOME/.local/bin
# XDG: a relative XDG_DATA_HOME is invalid and ignored.
case ${XDG_DATA_HOME:-} in
    /*) data_home=$XDG_DATA_HOME ;;
    *)  data_home=$HOME/.local/share ;;
esac
cef_dir=$data_home/romacs/cef
cef_marker=.romacs-installer-managed
launcher=$bin/romacs
mac_app=$HOME/Applications/Romacs.app
companions=(romacs-mcp romacs-relay)
install_lock=$HOME/.local/.romacs-install.lock
desktop_path=applications/romacs.desktop
icon_path=icons/hicolor/scalable/apps/romacs.svg
desktop_file=$data_home/$desktop_path
icon_file=$data_home/$icon_path
# The files outside $prefix a release writes; a rollback puts each back.
integration=("$launcher")
legacy_desktop=()
staging=''
icon_tmp=''
desktop_tmp=''
placing=0
release_committed=0
cef_staging=''
cef_old=''
work=''
min_glibc=2.39

# Every target pins the same CEF release, each by its own archive's checksum.
default_cef_version='158.0.7+g8900448+chromium-158.0.8127.108'
default_cef_url=''
default_cef_sha256=''

libraries=(libfontconfig.so.1 libfreetype.so.6 libz.so.1 libwayland-client.so.0
           libxkbcommon.so.0 libvulkan.so.1 libX11.so.6 libX11-xcb.so.1
           libxcb.so.1 libXi.so.6 libxkbcommon-x11.so.0)

cef_libraries=(libnss3.so libnspr4.so libatk-1.0.so.0 libatk-bridge-2.0.so.0
               libcups.so.2 libdrm.so.2 libgbm.so.1 libasound.so.2
               libdbus-1.so.3 libXcomposite.so.1 libXdamage.so.1 libXfixes.so.3
               libXrandr.so.2 libpango-1.0.so.0 libcairo.so.2 libatspi.so.0)

# Style tokens initialized by `init_style' inside `main'.
c_reset='' c_bold='' c_dim='' c_cyan='' c_green='' c_yellow=''
e_reset='' e_yellow='' e_red=''

# Runtime state initialized inside `main'.
auto_yes=0
detected_glibc=''
distro_family='unknown'
distro_name='Linux'
prompt_answer=''

init_style() {
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
        c_reset=$'\033[0m'
        c_bold=$'\033[1m'
        c_dim=$'\033[2m'
        c_cyan=$'\033[36m'
        c_green=$'\033[32m'
        c_yellow=$'\033[33m'
    fi
    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
        e_reset=$'\033[0m'
        e_yellow=$'\033[33m'
        e_red=$'\033[31m'
    fi
}

say()  { printf '%s•%s %s\n' "${c_cyan}${c_bold}" "$c_reset" "$*"; }
ok()   { printf '%s✓%s %s\n' "${c_green}${c_bold}" "$c_reset" "$*"; }
warn() { printf '%s!%s %s\n' "$e_yellow" "$e_reset" "$*" >&2; }
die()  { printf '%s✗%s %s\n' "$e_red" "$e_reset" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Install Romacs for the current user on x86_64 or aarch64 Linux or experimental Apple Silicon macOS.

Options:
  --with-cef    Install the CEF browser runtime if missing
  --with-mpv    Install libmpv for media playback via Homebrew (macOS)
  --no-mpv      Skip Homebrew media setup
  --no-cef      Skip CEF browser runtime setup
  --yes, -y     Accept prompts non-interactively (includes CEF and, on macOS, mpv unless skipped)
  --no-compile  Accepted for compatibility (no-op)
  --uninstall   Remove the installation (keeps your init and data)
  --help, -h    Show this help message
EOF
}

print_banner() {
    printf '%s' "${c_cyan}${c_bold}"
    cat <<'EOF'
  ____
 |  _ \ ___  _ __ ___   __ _  ___ ___
 | |_) / _ \| '_ ` _ \ / _` |/ __/ __|
 |  _ < (_) | | | | | | (_| | (__\__ \
 |_| \_\___/|_| |_| |_|\__,_|\___|___/
EOF
    printf '%s  %sLisp machine · GPU GUI · first-class agents%s\n\n' \
        "$c_reset" "$c_dim" "$c_reset"
}

# The latest stable release download URL.
release_url() {
    printf '%s/latest/download\n' "$releases"
}

# True when dotted version $1 is at least $2.
version_at_least() {
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

# The os-release file: /etc's, else the vendor one os-release(5) falls back to.
os_release_file() {
    local file
    local -a files=()
    IFS=: read -r -a files <<<"${ROMACS_OS_RELEASE:-/etc/os-release:/usr/lib/os-release}"
    for file in "${files[@]}"; do
        if [ -r "$file" ]; then
            printf '%s' "$file"
            return
        fi
    done
}

# Read a KEY=VALUE field from os-release without sourcing untrusted code.
read_os_release_field() {
    local file key=$1 line val=''
    file=$(os_release_file)
    [ -r "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            "$key="*)
                val=${line#*=}
                val=${val#\"}; val=${val%\"}
                val=${val#\'}; val=${val%\'}
                ;;
        esac
    done <"$file"
    printf '%s' "$val"
}

detect_distro() {
    local id id_like pretty tokens
    id=$(read_os_release_field ID)
    id_like=$(read_os_release_field ID_LIKE)
    pretty=$(read_os_release_field PRETTY_NAME)
    distro_name=${pretty:-${id:-Linux}}
    tokens=" ${id,,} ${id_like,,} "
    case $tokens in
        *' arch '*) distro_family=arch ;;
        *' debian '* | *' ubuntu '*) distro_family=debian ;;
        *' fedora '* | *' rhel '* | *' centos '* | *' rocky '* | *' almalinux '*) distro_family=fedora ;;
        *' opensuse'* | *' suse '*) distro_family=opensuse ;;
        *' void '*) distro_family=void ;;
        *) distro_family=unknown ;;
    esac
    # A derivative that names no parent still has its parent's package manager.
    if [ "$distro_family" = unknown ]; then
        if command -v pacman >/dev/null 2>&1; then
            distro_family=arch
        elif command -v apt-get >/dev/null 2>&1; then
            distro_family=debian
        fi
    fi
}

init_platform() {
    local machine system cef_target
    machine=$(uname -m)
    system=$(uname -s)
    # A translated shell can still remove a native Mac installation.
    if [ "$system" = Darwin ] && [ "${1:-}" = 1 ]; then machine=arm64; fi
    case "$system/$machine" in
        Linux/x86_64 | Linux/aarch64)
            platform=linux
            arch=$machine
            integration+=("$desktop_file" "$icon_file")
            if [ "$arch" = x86_64 ]; then
                cef_target=linux64
                default_cef_sha256=c3000d1c405d083ecc8607908a1c211a1ea069c208a129de32d1fdf462381085
            else
                cef_target=linuxarm64
                default_cef_sha256=db98ffce22dc76d5cadc4a5ca3df0b861a17515d597d05112c7966511352e405
            fi ;;
        Darwin/arm64)
            platform=macos
            arch=aarch64
            cef_target=macosarm64
            default_cef_sha256=45a375d112040bd5b1aa38df1dedb6152b5bc44fd5cf5ee5fca85a3050aa7647 ;;
        Darwin/*) die "Romacs requires Apple Silicon. On an M-series Mac, open Terminal without Rosetta and run the installer again." ;;
        Linux/*) die "releases are x86_64 and aarch64 only; this is $machine. See README.md to build from source." ;;
        *) die "no release for $system on $machine." ;;
    esac
    name=romacs-$arch-$platform
    prefix=$opt/$name
    default_cef_url="https://cef-builds.spotifycdn.com/cef_binary_${default_cef_version//+/%2B}_${cef_target}_minimal.tar.bz2"
}

check_platform() {
    if [ "$platform" = macos ]; then
        local tool
        for tool in curl tar gzip mktemp shasum perl; do
            command -v "$tool" >/dev/null || die "the installer needs $tool."
        done
        return 0
    fi
    detect_distro
    detected_glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}') || true
    [ -n "$detected_glibc" ] || die "releases need glibc; this system has another C library. See README.md to build from source."
    version_at_least "$detected_glibc" "$min_glibc" ||
        die "releases need glibc $min_glibc or newer; this system has $detected_glibc (Ubuntu 24.04, Debian 13 or newer work)."
}

# Space-separated distro packages for KIND (core or cef).
distro_packages() {
    local family=$1 kind=$2
    case "$family:$kind" in
        arch:core)
            printf '%s\n' 'fontconfig freetype2 zlib wayland libxkbcommon libxkbcommon-x11 libx11 libxcb libxi vulkan-icd-loader vulkan-swrast ttf-dejavu' ;;
        debian:core)
            printf '%s\n' 'libfontconfig1 libfreetype6 zlib1g libwayland-client0 libxkbcommon0 libxkbcommon-x11-0 libx11-6 libx11-xcb1 libxcb1 libxi6 libvulkan1 mesa-vulkan-drivers fonts-dejavu-core' ;;
        fedora:core)
            printf '%s\n' 'fontconfig freetype zlib libwayland-client libxkbcommon libxkbcommon-x11 libX11 libX11-xcb libxcb libXi vulkan-loader mesa-vulkan-drivers dejavu-sans-fonts' ;;
        opensuse:core)
            printf '%s\n' 'fontconfig libfreetype6 libz1 libwayland-client0 libxkbcommon0 libxkbcommon-x11-0 libX11-6 libX11-xcb1 libxcb1 libXi6 libvulkan1 dejavu-fonts' ;;
        void:core)
            printf '%s\n' 'fontconfig freetype zlib wayland libxkbcommon libxkbcommon-x11 libX11 libxcb libXi vulkan-loader dejavu-fonts-ttf' ;;
        arch:cef)
            printf '%s\n' 'nss nspr at-spi2-core libcups libdrm mesa alsa-lib dbus libxcomposite libxdamage libxfixes libxrandr pango cairo' ;;
        # The t64 names are right on every apt system glibc $min_glibc admits
        # (Ubuntu 24.04+, Debian 13+); the plain names are virtual there.
        debian:cef)
            printf '%s\n' 'libnss3 libnspr4 libatk1.0-0t64 libatk-bridge2.0-0t64 libcups2t64 libdrm2 libgbm1 libasound2t64 libdbus-1-3 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libpango-1.0-0 libcairo2 libatspi2.0-0t64' ;;
        fedora:cef)
            printf '%s\n' 'nss nspr atk at-spi2-atk at-spi2-core cups-libs libdrm mesa-libgbm alsa-lib dbus-libs libXcomposite libXdamage libXfixes libXrandr pango cairo' ;;
        opensuse:cef)
            printf '%s\n' 'mozilla-nss mozilla-nspr libatk-1_0-0 libatk-bridge-2_0-0 libcups2 libdrm2 libgbm1 libasound2 libdbus-1-3 libXcomposite1 libXdamage1 libXfixes3 libXrandr2 libpango-1_0-0 libcairo2 libatspi0' ;;
        void:cef)
            printf '%s\n' 'nss nspr atk at-spi2-atk at-spi2-core libcups libdrm mesa alsa-lib dbus-libs libXcomposite libXdamage libXfixes libXrandr pango cairo' ;;
    esac
}

is_root() {
    [ "$(id -u)" -eq 0 ]
}

# True when this script can run a command as root: it is root, or has sudo.
# Stock Debian with a root password has no sudo.
can_run_as_root() {
    is_root || command -v sudo >/dev/null 2>&1
}

# The command a person runs to install FAMILY's space-separated PKGS: plain
# as root, through sudo where there is one, else through su.
install_command() {
    local family=$1 pkgs=$2 sudo='' command
    [ -n "$pkgs" ] || return 0
    if ! is_root && command -v sudo >/dev/null 2>&1; then
        sudo='sudo '
    fi
    case $family in
        arch)     command="${sudo}pacman -S --needed $pkgs" ;;
        debian)   command="${sudo}apt-get update && ${sudo}apt-get install -y $pkgs" ;;
        fedora)   command="${sudo}dnf install -y $pkgs" ;;
        opensuse) command="${sudo}zypper --non-interactive install $pkgs" ;;
        void)     command="${sudo}xbps-install -Sy $pkgs" ;;
        *)        return 0 ;;
    esac
    if is_root || [ -n "$sudo" ]; then
        printf '%s\n' "$command"
    else
        printf 'su -c "%s"\n' "$command"
    fi
}

# The install command for FAMILY and KIND (core or cef).
package_command() {
    install_command "$1" "$(distro_packages "$1" "$2")"
}

# True when the controlling terminal can be opened, whatever stdout is.
have_tty() {
    { : </dev/tty; } 2>/dev/null
}

# Run "$@" as root, its input the terminal when there is one (stdin may be
# the piped script).
# A command ended by Ctrl-C (130) ends the install as one.
run_sudo() {
    local status=0
    local -a elevate=()
    is_root || elevate=(sudo)
    if [ -z "${ROMACS_TTY:-}" ] && have_tty; then
        "${elevate[@]}" "$@" </dev/tty || status=$?
    else
        "${elevate[@]}" "$@" || status=$?
    fi
    [ "$status" -ne 130 ] || interrupted
    return "$status"
}

# Install pacman packages "$@", unattended under --yes.
pacman_install() {
    local -a flags=(-S --needed)
    if [ "$auto_yes" -eq 1 ]; then
        flags+=(--noconfirm)
    fi
    run_sudo pacman "${flags[@]}" "$@"
}

# One broken third-party repository fails `apt-get update' (apt's error
# status, 100); the lists it did fetch still serve the install.  Any other
# failure (sudo refused, Ctrl-C at its prompt) stops.
apt_update() {
    local status=0
    run_sudo apt-get update || status=$?
    [ "$status" -ne 100 ] && return "$status"
    warn "apt-get update failed; installing from the package lists apt has."
}

run_install_packages() {
    local family=$1 pkgs=$2
    local -a pkg_list=()
    [ -n "$pkgs" ] || return 1
    read -r -a pkg_list <<<"$pkgs"
    case $family in
        arch)     pacman_install "${pkg_list[@]}" ;;
        debian)
            apt_update || return
            run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg_list[@]}"
            ;;
        fedora)   run_sudo dnf install -y "${pkg_list[@]}" ;;
        opensuse) run_sudo zypper --non-interactive install "${pkg_list[@]}" ;;
        void)     run_sudo xbps-install -Sy "${pkg_list[@]}" ;;
        *)        return 1 ;;
    esac
}

# Ask to run COMMAND, which installs FAMILY's PKGS, and run it on yes.  False
# when declined, impossible (no sudo, no terminal) or failed.
offer_install() {
    local family=$1 pkgs=$2 command=$3
    can_run_as_root || return 1
    confirm_no "Run '$command'?" || return 1
    run_install_packages "$family" "$pkgs" && return 0
    if [ "$family" = arch ]; then
        warn "pacman failed; if a mirror returned 404, run 'sudo pacman -Syu' first."
    fi
    return 1
}

is_interactive() {
    if [ -n "${ROMACS_TTY:-}" ]; then
        [ -r "$ROMACS_TTY" ]
        return
    fi
    have_tty
}

read_prompt() {
    prompt_answer=''
    if [ -n "${ROMACS_TTY:-}" ]; then
        printf '%s ' "$1" >&2
        read -r prompt_answer <&9 || prompt_answer=''
    else
        printf '%s ' "$1" >/dev/tty
        read -r prompt_answer </dev/tty || prompt_answer=''
    fi
}

confirm_no() {
    [ "$auto_yes" -eq 1 ] && return 0
    is_interactive || return 1
    read_prompt "$1 [y/N]"
    case $prompt_answer in [yY]*) return 0 ;; *) return 1 ;; esac
}

confirm_yes() {
    [ "$auto_yes" -eq 1 ] && return 0
    is_interactive || return 1
    read_prompt "$1 [Y/n]"
    case $prompt_answer in '' | [yY]*) return 0 ;; *) return 1 ;; esac
}

ldconfig_cache() {
    if [ -n "${ROMACS_LDCONFIG:-}" ]; then
        "$ROMACS_LDCONFIG" -p 2>/dev/null || true
    else
        PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH ldconfig -p 2>/dev/null || true
    fi
}

# Libraries from "$@" that the dynamic linker cache does not list.
missing_from_list() {
    local known library
    known=$(ldconfig_cache)
    for library in "$@"; do
        grep -qF "$library" <<<"$known" || printf '%s\n' "$library"
    done
}

# Install Homebrew formulae "$@". A shell without Homebrew's PATH still has
# the arm64 prefix, and an Intel brew on PATH would install the wrong libraries.
brew_install() {
    local brew=/opt/homebrew/bin/brew
    [ -x "$brew" ] || brew=$(command -v brew) || return 1
    "$brew" install "$@" </dev/null
}

mac_library_native() {
    [ -f "$1" ] && lipo "$1" -verify_arch arm64 >/dev/null 2>&1
}

# Keep the search order in sync with romacs-media's library_name.
mac_mpv_present() {
    local library
    for library in /opt/homebrew/lib/libmpv.2.dylib /usr/local/lib/libmpv.2.dylib; do
        if [ -f "$library" ]; then
            mac_library_native "$library"
            return
        fi
    done
    return 1
}

# The two Homebrew libraries the release links (tools/ci/smoke-release).
mac_fonts_present() {
    mac_library_native /opt/homebrew/opt/fontconfig/lib/libfontconfig.1.dylib &&
        mac_library_native /opt/homebrew/opt/freetype/lib/libfreetype.6.dylib
}

install_mac_fonts() {
    local command='brew install fontconfig freetype'
    mac_fonts_present && return 0
    if [ ! -x /opt/homebrew/bin/brew ] && ! command -v brew >/dev/null; then
        die "Install Homebrew from https://brew.sh first. Then open a new Terminal window and run the Romacs installer again."
    fi
    warn "Romacs needs Homebrew's font libraries to start."
    confirm_yes "Run '$command'?" || die "run '$command', then run this again."
    if ! brew_install fontconfig freetype || ! mac_fonts_present; then
        die "Homebrew did not provide the arm64 font libraries. Install Homebrew from https://brew.sh, run '$command', then run this again."
    fi
    ok "Font libraries installed"
}

setup_mpv() {
    local mode=$1
    [ "$platform" = macos ] && [ "$mode" != skip ] || return 0
    mac_mpv_present && return 0
    if [ "$mode" = auto ] && ! confirm_yes "Run 'brew install mpv' for audio and video playback?"; then
        say "Skipping media setup (pass --with-mpv to install libmpv)"
        return 0
    fi
    if brew_install mpv && mac_mpv_present; then
        ok "Media runtime installed"
        return 0
    fi
    warn "Media playback needs libmpv. Check Homebrew and run 'brew install mpv'."
    [ "$mode" != install ] || die "Homebrew did not provide libmpv.2.dylib for arm64. Romacs itself is installed."
}

install_libraries() {
    local missing command
    missing=$(missing_from_list "${libraries[@]}")
    [ -n "$missing" ] || return 0
    warn "missing system libraries: $(tr '\n' ' ' <<<"$missing")"
    command=$(package_command "$distro_family" core)
    [ -n "$command" ] || die "install them with your package manager, then run this again."
    offer_install "$distro_family" "$(distro_packages "$distro_family" core)" "$command" ||
        die "run '$command', then run this again."
    ok "System libraries installed"
}

# Refuse early, naming the package, when a tool the install runs is missing
# (a minimal container, or `wget | bash').
check_tools() {
    local tool command
    local -a missing=() pkgs=()
    for tool in curl tar gzip sha256sum mktemp flock cmp; do
        command -v "$tool" >/dev/null 2>&1 && continue
        missing+=("$tool")
        case $tool in
            sha256sum | mktemp) pkgs+=(coreutils) ;;
            flock)     pkgs+=(util-linux) ;;
            cmp)       pkgs+=(diffutils) ;;
            *)         pkgs+=("$tool") ;;
        esac
    done
    [ ${#missing[@]} -eq 0 ] && return 0
    warn "the installer needs ${missing[*]}, which this system lacks."
    command=$(install_command "$distro_family" "${pkgs[*]}")
    [ -n "$command" ] || die "install ${missing[*]} with your package manager, then run this again."
    offer_install "$distro_family" "${pkgs[*]}" "$command" ||
        die "run '$command', then run this again."
}

# Keep the accepted layouts in sync with browser-proto's Runtime::at.
cef_framework() {
    local candidate
    for candidate in "$1" "$1/$framework" "$1/Release/$framework"; do
        if [ -f "$candidate/Chromium Embedded Framework" ] && [ -f "$candidate/Resources/icudtl.dat" ] &&
            [ -f "$candidate/Libraries/libcef_sandbox.dylib" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

cef_dir_valid() {
    if [ "$platform" = macos ]; then
        cef_framework "$1" >/dev/null
        return
    fi
    local dir=$1
    if [ -f "$dir/libcef.so" ] && [ -f "$dir/icudtl.dat" ]; then
        return 0
    fi
    [ -f "$dir/Release/libcef.so" ] && [ -f "$dir/Resources/icudtl.dat" ]
}

cef_search_paths() {
    if [ -n "${ROMACS_CEF_SEARCH_PATH:-}" ]; then
        local dir
        local -a dirs=()
        IFS=':' read -r -a dirs <<<"$ROMACS_CEF_SEARCH_PATH"
        [ "${#dirs[@]}" -gt 0 ] || return 0
        for dir in "${dirs[@]}"; do
            [ -n "$dir" ] && printf '%s\n' "$dir"
        done
        return
    fi
    printf '%s\n' /usr/lib/cef /usr/lib64/cef /usr/local/lib/cef "$cef_dir"
}

find_cef_runtime() {
    local dir
    while IFS= read -r dir; do
        if cef_dir_valid "$dir"; then
            printf '%s\n' "$dir"
            return 0
        fi
    done < <(cef_search_paths)
    return 1
}

cef_target_sha256() {
    printf '%s\n' "${ROMACS_CEF_SHA256:-$default_cef_sha256}"
}

# The marker belongs to this directory, never to a symlink target.
managed_cef() {
    [ ! -L "$cef_dir" ] && [ ! -L "$cef_dir/$cef_marker" ] && [ -f "$cef_dir/$cef_marker" ]
}

# True when DIR is this installer's managed CEF and its recorded SHA-256
# differs from the target archive's (including empty markers from earlier
# releases).  System and hand-installed runtimes are never touched.
cef_needs_update() {
    local dir=$1 marker current target
    [ "$dir" = "$cef_dir" ] || return 1
    marker=$dir/$cef_marker
    managed_cef || return 1
    current=$(tr -d '[:space:]' <"$marker" 2>/dev/null || true)
    target=$(cef_target_sha256)
    [ "$current" != "$target" ]
}

curl_download() {
    if [ -t 2 ]; then
        curl -fL --progress-bar -o "$1" "$2"
    else
        curl -fsSL -o "$1" "$2"
    fi
}

# FILE with $HOME shown as ~, for messages.
tilde() {
    case $1 in
        "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
        *) printf '%s' "$1" ;;
    esac
}

verify_sha256() {
    local actual
    if [ "$platform" = macos ]; then
        actual=$(shasum -a 256 <"$1") || return 1
    else
        actual=$(sha256sum <"$1") || return 1
    fi
    [ "${actual%% *}" = "$(printf '%s' "$2" | tr 'A-F' 'a-f')" ]
}

# Verify FILE in DIR against its single entry in DIR/SHA256SUMS.
verify_release_checksum() {
    local dir=$1 file=$2 entry
    entry=$(awk -v f="$file" 'NF == 2 && ($2 == f || $2 == "*" f) { print $1; n++ } END { exit (n == 1 ? 0 : 1) }' "$dir/SHA256SUMS") || return 1
    verify_sha256 "$dir/$file" "$entry"
}

# Download the latest release to directory $1 and verify it.
fetch_release() {
    local url size
    url=$(release_url)
    say "Downloading Romacs"
    if ! curl_download "$1/$name.tar.gz" "$url/$name.tar.gz"; then
        if [ "$platform" = macos ]; then
            die "couldn't download $url/$name.tar.gz. Check that the latest release includes experimental Apple Silicon binaries."
        fi
        die "couldn't download $url/$name.tar.gz; check your connection and run this again."
    fi
    curl -fsSL -o "$1/SHA256SUMS" "$url/SHA256SUMS" ||
        die "couldn't download $url/SHA256SUMS; check your connection and run this again."
    verify_release_checksum "$1" "$name.tar.gz" ||
        die "the download doesn't match its SHA256SUMS; nothing was installed."
    if [ "$platform" = linux ]; then
        size=$(du -h --apparent-size "$1/$name.tar.gz" | cut -f1)
    else
        size=$(du -h "$1/$name.tar.gz" | cut -f1)
    fi
    ok "Verified $name.tar.gz ($size) against SHA256SUMS"
}

link_is_ours() {
    [ -L "$bin/$1" ] && [ "$(readlink "$bin/$1")" = "$prefix/bin/$1" ]
}

check_link() {
    local path=$bin/$1
    [ ! -e "$path" ] && [ ! -L "$path" ] && return 0
    link_is_ours "$1" || die "$(tilde "$path") already exists and isn't this installer's; move it and run this again."
}

# LAUNCHER as one Exec argument of a desktop entry (Desktop Entry spec, "The
# Exec key"): quoted, with " ` $ \ escaped inside the quotes and % doubled,
# then every backslash doubled again and newline, return and tab escaped for
# the string value.
desktop_exec_arg() {
    local arg=$1
    arg=${arg//\\/\\\\}
    arg=${arg//\"/\\\"}
    arg=${arg//\`/\\\`}
    arg=${arg//\$/\\\$}
    arg=${arg//%/%%}
    arg=${arg//\\/\\\\}
    arg=${arg//$'\n'/\\n}
    arg=${arg//$'\r'/\\r}
    arg=${arg//$'\t'/\\t}
    printf '"%s"' "$arg"
}

# The release's desktop entry, its Exec running the launcher by path (a
# desktop session's PATH often lacks ~/.local/bin).
write_desktop_entry() {
    local line exec
    exec=$(desktop_exec_arg "$launcher")
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            'Exec=romacs' | 'Exec=romacs '*) line="Exec=$exec${line#Exec=romacs}" ;;
        esac
        printf '%s\n' "$line"
    done <"$prefix/share/$desktop_path"
}

# An older installer always wrote both files in ~/.local/share. Compare
# them to the installed release before moving or removing them.
desktop_asset_is_ours() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ -f "$prefix/share/$2" ] || return 1
    command -v cmp >/dev/null 2>&1 || die 'comparing desktop files requires cmp (diffutils).'
    case $2 in
        *.desktop) write_desktop_entry | cmp -s - "$1" ;;
        *) cmp -s "$prefix/share/$2" "$1" ;;
    esac && return 0
    [ "$?" -eq 1 ] || die "cmp failed while checking $(tilde "$1")."
    return 1
}

# GNOME watches the theme root in whole seconds. A second touch in the
# same second would leave its cache valid.
refresh_icon_themes() {
    local file theme
    for file in "$@"; do
        [[ $file == */"$icon_path" ]] || continue
        theme=${file%/scalable/apps/*}
        if [[ $(stat -Lc %Y -- "$theme") == "$(date +%s)" ]]; then sleep 1; fi
        touch -cm -- "$theme" || warn "could not refresh the icon theme for $(tilde "$file")."
    done
}

remove_desktop_assets() {
    rm -f -- "$@"
    refresh_icon_themes "$@"
}

prepare_desktop_move() {
    local path old new
    [ "$data_home" != "$HOME/.local/share" ] || return 0
    for path in "$desktop_path" "$icon_path"; do
        new=$data_home/$path
        old=$HOME/.local/share/$path
        if [ -e "$new" ] || [ -L "$new" ]; then
            desktop_asset_is_ours "$new" "$path" ||
                die "$(tilde "$new") already exists and isn't this installer's; move it and run this again."
        fi
        if [[ ! "${old%/*}" -ef "${new%/*}" ]] && desktop_asset_is_ours "$old" "$path"; then
            legacy_desktop+=("$old")
        fi
    done
    integration+=("${legacy_desktop[@]}")
}

# BSD mv can nest the source under an existing directory. Use rename(2)
# for the same-filesystem staging moves on macOS, including rollback.
move_exact() {
    if [ "$platform" = macos ]; then
        perl -e 'rename $ARGV[0], $ARGV[1] or die "rename: $!"' -- "$1" "$2"
    else
        mv -T -- "$1" "$2"
    fi
}

# The shell retains the locked open file description after the helper exits.
lock_fd() {
    if [ "$platform" = macos ]; then
        perl -MFcntl=:flock -e '
            exit if flock(STDIN, LOCK_EX | LOCK_NB);
            warn "Waiting for another Romacs install to finish\n";
            alarm 600;
            flock(STDIN, LOCK_EX) or die "flock: $!";
        ' <&"$1"
    else
        flock -w 600 "$1"
    fi
}

# Hold the install lock until this installer exits, so that two installs,
# or an install and an uninstall, never look at or change a release at once.
lock_install() {
    mkdir -p -- "${install_lock%/*}"
    exec 7>>"$install_lock"
    if [ "$platform" = linux ]; then
        flock -n 7 && return 0
        say "Waiting for another Romacs install to finish"
    fi
    lock_fd 7 || die "another Romacs install held $(tilde "$install_lock") for 10 minutes; nothing was changed."
}

# Replace the installation with the tree in archive $1, so no file of an
# older release remains.  Nothing counts until `release_committed': a
# failure or Ctrl-C before it rolls back (`rollback_release').
place_release() {
    local i helper
    lock_install
    check_link romacs
    if [ "$platform" = linux ]; then
        prepare_desktop_move
        mkdir -p -- "${desktop_file%/*}" "${icon_file%/*}"
    fi
    mkdir -p -- "$opt" "$bin"
    staging=$(mktemp -d "$opt/.romacs-new.XXXXXX")
    tar -xzf "$1" -C "$staging" || die "couldn't unpack the release; nothing was installed."
    [ -x "$staging/$name/bin/romacs" ] || die "the archive holds no bin/romacs; nothing was installed."
    for helper in "${companions[@]}"; do
        if [ -x "$staging/$name/bin/$helper" ] || link_is_ours "$helper"; then
            check_link "$helper"
            integration+=("$bin/$helper")
        fi
    done
    if [ "$platform" = macos ]; then stage_mac_app "$staging/$name"; fi
    for i in "${!integration[@]}"; do
        if [ -e "${integration[i]}" ] || [ -L "${integration[i]}" ]; then
            cp -P -- "${integration[i]}" "$staging/saved.$i"
        fi
    done
    if [ -e "$prefix" ]; then move_exact "$prefix" "$staging/old"; fi
    placing=1
    move_exact "$staging/$name" "$prefix" || die "couldn't place the new release."
    ln -sfn -- "$prefix/bin/romacs" "$launcher"
    for helper in "${companions[@]}"; do
        if [ -x "$prefix/bin/$helper" ]; then
            ln -sfn -- "$prefix/bin/$helper" "$bin/$helper"
        elif link_is_ours "$helper"; then
            rm -f -- "$bin/$helper"
        fi
    done
    if [ "$platform" = linux ]; then install_desktop; fi
    release_committed=1
    if [ "$platform" = macos ]; then install_mac_app; fi
    ok "Installed to $(tilde "$prefix")"
}

# Keep the bundle with the release so upgrades and rollback switch both
# together. Finder starts with a minimal PATH and no project directory.
stage_mac_app() {
    local contents=$1/Romacs.app/Contents
    mkdir "$1/Romacs.app" "$contents" "$contents/MacOS"
    cat >"$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Romacs</string>
  <key>CFBundleIdentifier</key><string>org.romacs.Romacs</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>Romacs</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
    printf '%s' "$data_home" >"$contents/data-home"
    cat >"$contents/MacOS/Romacs" <<'LAUNCH'
#!/bin/sh
set -e
here=$(dirname "$(realpath "$0")")
case ${XDG_DATA_HOME:-} in
    /*) ;;
    *) XDG_DATA_HOME=$(cat "$here/../data-home"); export XDG_DATA_HOME ;;
esac
cd "$HOME"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
# Finder gives no locale, and the shells and tools Romacs starts need UTF-8.
[ -n "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" ] || export LANG=en_US.UTF-8
exec "$here/../../../bin/romacs" "$@"
LAUNCH
    chmod 0755 "$contents/MacOS/Romacs"
}

mac_app_is_ours() {
    [ -L "$mac_app" ] && [ "$(readlink "$mac_app")" = "$prefix/Romacs.app" ]
}

install_mac_app() {
    mac_app_is_ours && return 0
    if [ -e "$mac_app" ] || [ -L "$mac_app" ]; then
        warn "~/Applications/Romacs.app already exists. The installer left it alone."
    elif ! mkdir -p "$HOME/Applications" ||
         ! perl -e 'symlink $ARGV[0], $ARGV[1] or die "$!\n"' "$prefix/Romacs.app" "$mac_app"; then
        warn "Could not create the Finder shortcut. You can still start Romacs from Terminal."
    fi
}

install_desktop() {
    # Each is written beside its destination and renamed into place: one
    # that is a symlink is replaced, never written through.
    icon_tmp=$(mktemp "${icon_file%/*}/.romacs-install.XXXXXX")
    cp -- "$prefix/share/$icon_path" "$icon_tmp"
    chmod 0644 -- "$icon_tmp"
    move_exact "$icon_tmp" "$icon_file"
    icon_tmp=''
    refresh_icon_themes "$icon_file"
    desktop_tmp=$(mktemp "${desktop_file%/*}/.romacs-install.XXXXXX")
    write_desktop_entry >"$desktop_tmp"
    chmod 0644 -- "$desktop_tmp"
    move_exact "$desktop_tmp" "$desktop_file"
    desktop_tmp=''
    if [ "${#legacy_desktop[@]}" -gt 0 ]; then remove_desktop_assets "${legacy_desktop[@]}"; fi
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database -q "${desktop_file%/*}" || true
    fi
}

# Undo an uncommitted `place_release': its release out, and the release
# and launcher and desktop files it moved aside or replaced back.  Every step
# is checked; when one fails, what it saved stays in $staging, each path
# printed, and this is false so that the caller keeps $staging.
rollback_release() {
    local i ok=1 restored=0
    [ -n "$staging" ] && [ "$release_committed" -eq 0 ] || return 0
    if [ -n "$icon_tmp" ]; then rm -f -- "$icon_tmp" || ok=0; fi
    if [ -n "$desktop_tmp" ]; then rm -f -- "$desktop_tmp" || ok=0; fi
    if [ "$placing" -eq 1 ] && [ -e "$prefix" ]; then
        move_exact "$prefix" "$staging/failed" || ok=0
    fi
    if [ -e "$staging/old" ] && [ ! -e "$prefix" ]; then
        if move_exact "$staging/old" "$prefix"; then restored=1; else ok=0; fi
    fi
    if [ "$placing" -eq 1 ]; then
        for i in "${!integration[@]}"; do
            if [ -e "$staging/saved.$i" ] || [ -L "$staging/saved.$i" ]; then
                move_exact "$staging/saved.$i" "${integration[i]}" || ok=0
            else
                rm -f -- "${integration[i]}" || ok=0
            fi
        done
        if [ "$platform" = linux ]; then refresh_icon_themes "${integration[@]}"; fi
    fi
    if [ "$ok" -eq 0 ]; then
        warn "couldn't roll the install back fully."
        [ ! -e "$staging/old" ] || warn "the earlier installation is at $staging/old"
        for i in "${!integration[@]}"; do
            if [ -e "$staging/saved.$i" ] || [ -L "$staging/saved.$i" ]; then
                warn "the earlier ${integration[i]} is at $staging/saved.$i"
            fi
        done
        return 1
    fi
    [ "$placing" -eq 1 ] || return 0
    if [ "$restored" -eq 1 ]; then
        warn "rolled back; the earlier installation is as it was."
    else
        warn "rolled back; nothing was installed."
    fi
}

check_cef_libraries() {
    [ "$platform" = linux ] || return 0
    local missing command
    missing=$(missing_from_list "${cef_libraries[@]}")
    [ -n "$missing" ] || return 0
    warn "CEF browser runtime needs missing system libraries: $(tr '\n' ' ' <<<"$missing")"
    command=$(package_command "$distro_family" cef)
    if [ -z "$command" ]; then
        warn "install those libraries with your package manager to use the built-in browser."
        return 0
    fi
    if offer_install "$distro_family" "$(distro_packages "$distro_family" cef)" "$command"; then
        ok "CEF runtime libraries installed"
    else
        warn "the built-in browser needs those libraries; install them later with: $command"
    fi
}

# Keep the entire Mac bundle (including internal links), or Linux's
# Release and Resources pair. Flat archives are already runtime-only.
stage_cef() {
    local root=$1 ready=$2 bundle
    if [ "$platform" = macos ]; then
        bundle=$(cef_framework "$root") || return 1
        mkdir -- "$ready" && move_exact "$bundle" "$ready/$framework" || return 1
    elif [ -f "$root/Release/libcef.so" ] && [ -f "$root/Resources/icudtl.dat" ]; then
        mkdir -- "$ready" && mv -- "$root/Release" "$root/Resources" "$ready/" || return 1
    else
        move_exact "$root" "$ready"
        return
    fi
    if [ -f "$root/LICENSE.txt" ]; then
        mv -- "$root/LICENSE.txt" "$ready/" || return 1
    fi
}

# Publish the CEF runtime of archive $1 at $cef_dir, recording SHA-256 $2 in
# $cef_marker.  Every step is checked: the caller's `||' turns off `set -e'
# here.  A failure leaves any earlier $cef_dir in place.
place_cef() {
    local archive=$1 sha256=$2 parent=${cef_dir%/*} unpack root='' candidate
    mkdir -p -- "$parent" || return 1
    # One installer at a time places CEF; the lock goes with the process.
    if ! { exec 8<"$parent" && lock_fd 8; }; then
        warn "couldn't lock $parent for the CEF runtime"
        return 1
    fi
    if { [ -e "$cef_dir" ] || [ -L "$cef_dir" ]; } && ! managed_cef; then
        warn "leaving unmanaged directory $cef_dir untouched"
        return 1
    fi
    cef_staging=$(mktemp -d "$parent/.cef-new.XXXXXX") || return 1
    unpack=$cef_staging/unpack
    mkdir -- "$unpack" || return 1
    tar -xf "$archive" -C "$unpack" || { warn "couldn't unpack the CEF archive"; return 1; }
    if cef_dir_valid "$unpack"; then
        root=$unpack
    else
        for candidate in "$unpack"/*; do
            if [ -d "$candidate" ] && cef_dir_valid "$candidate"; then
                root=$candidate
                break
            fi
        done
    fi
    [ -n "$root" ] || { warn "the CEF archive holds no valid runtime for $platform"; return 1; }
    stage_cef "$root" "$cef_staging/ready" || return 1
    printf '%s\n' "$sha256" >"$cef_staging/ready/$cef_marker" || return 1
    if [ -e "$cef_dir" ] || [ -L "$cef_dir" ]; then
        cef_old=$parent/.cef-old.${cef_staging##*.}
        move_exact "$cef_dir" "$cef_old" || { cef_old=''; return 1; }
    fi
    move_exact "$cef_staging/ready" "$cef_dir" || { restore_cef; return 1; }
    if [ -n "$cef_old" ]; then
        rm -rf -- "$cef_old"
        cef_old=''
    fi
    exec 8<&-
}

# Put the CEF runtime moved aside by `place_cef' back, if none replaced it.
restore_cef() {
    if [ -n "$cef_old" ] && [ ! -e "$cef_dir" ] && [ ! -L "$cef_dir" ]; then
        move_exact "$cef_old" "$cef_dir" && cef_old=''
    fi
}

ensure_bzip2() {
    local command
    command -v bzip2 >/dev/null 2>&1 && return 0
    warn "bzip2 is required to unpack the CEF archive."
    command=$(install_command "$distro_family" bzip2)
    if [ -z "$command" ]; then
        warn "install bzip2 with your package manager and run again."
        return 1
    fi
    if offer_install "$distro_family" bzip2 "$command" && command -v bzip2 >/dev/null 2>&1; then
        ok "bzip2 installed"
        return 0
    fi
    warn "install bzip2 and run again: $command"
    return 1
}

# Download, verify and place the pinned (or overridden) CEF runtime.
install_cef_tarball() {
    local work_dir=$1 url sha256 archive
    url=${ROMACS_CEF_URL:-$default_cef_url}
    sha256=$(cef_target_sha256)
    case $url in
        *.bz2)
            ensure_bzip2 || return 1
            ;;
    esac
    archive=$work_dir/cef-runtime.tar
    if [ -n "${ROMACS_CEF_URL:-}" ]; then
        say "Downloading CEF browser runtime"
    else
        say "Downloading CEF browser runtime (${default_cef_version})"
    fi
    curl_download "$archive" "$url" || { warn "couldn't download the CEF runtime"; return 1; }
    verify_sha256 "$archive" "$sha256" ||
        { warn "the CEF download doesn't match its SHA-256"; return 1; }
    place_cef "$archive" "$sha256" || return 1
    ok "CEF runtime installed at $(tilde "$cef_dir")"
}

setup_cef() {
    local work_dir=$1 mode=$2 found='' want_cef=0
    if found=$(find_cef_runtime); then
        if ! cef_needs_update "$found"; then
            ok "CEF runtime found at $found"
            [ "$mode" = skip ] || check_cef_libraries
            return 0
        fi
        case $mode in
            skip)
                ok "CEF runtime found at $found"
                return 0
                ;;
            install)
                want_cef=1
                ;;
            auto)
                if [ "$auto_yes" -eq 1 ]; then
                    want_cef=1
                elif is_interactive; then
                    if confirm_yes "Update CEF runtime at $found?"; then
                        want_cef=1
                    fi
                else
                    ok "CEF runtime found at $found (pass --with-cef to update)"
                    check_cef_libraries
                    return 0
                fi
                ;;
        esac
        if [ "$want_cef" -eq 0 ]; then
            ok "CEF runtime found at $found"
            check_cef_libraries
            return 0
        fi
        if ! install_cef_tarball "$work_dir"; then
            warn "CEF was not updated; keeping existing runtime at $found."
        fi
        check_cef_libraries
        return 0
    fi
    case $mode in
        skip)
            say "Skipping CEF browser runtime (--no-cef)"
            return 0
            ;;
        install)
            want_cef=1
            ;;
        auto)
            if [ "$auto_yes" -eq 1 ]; then
                want_cef=1
            elif is_interactive; then
                if confirm_yes "Install CEF runtime for the built-in browser (C-x w)?"; then
                    want_cef=1
                fi
            else
                say "Skipping CEF browser runtime (non-interactive; pass --with-cef to install)"
                return 0
            fi
            ;;
    esac
    [ "$want_cef" -eq 1 ] || { say "Skipping CEF browser runtime"; return 0; }
    if [ -z "${ROMACS_CEF_URL:-}" ] && [ "$distro_family" = arch ] &&
       command -v pacman >/dev/null 2>&1 && pacman -Si cef >/dev/null 2>&1; then
        if can_run_as_root && confirm_no "Run '$(install_command arch cef)'?"; then
            if pacman_install cef; then
                ok "CEF runtime installed via pacman"
                check_cef_libraries
                return 0
            fi
            warn "pacman could not install cef; falling back to user-local CEF runtime."
        fi
    fi
    if ! install_cef_tarball "$work_dir"; then
        warn "CEF was not installed; the built-in browser needs it."
        return 0
    fi
    check_cef_libraries
}

# True when a Vulkan driver other than Mesa's CPU one (lavapipe) is installed.
# Installed, not usable: an X220's Sandy Bridge has intel_icd.json and no
# Vulkan device but llvmpipe.
gpu_vulkan_driver() {
    local icd
    if [ -n "${ROMACS_VULKAN_ICD_DIR:-}" ]; then
        for icd in "$ROMACS_VULKAN_ICD_DIR"/*.json; do
            [ -e "$icd" ] || continue
            case ${icd##*/} in lvp_icd.*) ;; *) return 0 ;; esac
        done
        return 1
    fi
    for icd in /usr/share/vulkan/icd.d/*.json /etc/vulkan/icd.d/*.json; do
        [ -e "$icd" ] || continue
        case ${icd##*/} in lvp_icd.*) ;; *) return 0 ;; esac
    done
    return 1
}

gpu_vulkan_advice() {
    case $1 in
        arch)     printf '%s\n' 'Arch: sudo pacman -S vulkan-radeon (AMD), vulkan-intel (Intel) or nvidia-utils (NVIDIA)' ;;
        debian)   printf '%s\n' 'Debian/Ubuntu: sudo apt-get install mesa-vulkan-drivers (AMD/Intel) or your NVIDIA driver package' ;;
        fedora)   printf '%s\n' 'Fedora/RHEL: sudo dnf install mesa-vulkan-drivers (AMD/Intel) or your NVIDIA driver package' ;;
        opensuse) printf '%s\n' 'openSUSE: sudo zypper install libvulkan_radeon (AMD), libvulkan_intel (Intel) or your NVIDIA driver package' ;;
        void)     printf '%s\n' 'Void: sudo xbps-install -S mesa-vulkan-radeon (AMD), mesa-vulkan-intel (Intel) or nvidia' ;;
        *)        printf '%s\n' 'install your GPU Vulkan driver (AMD: RADV, Intel: ANV, NVIDIA: proprietary driver)' ;;
    esac
}

linux_summary() {
    printf '    %sPlatform:%s %s Linux (glibc %s)\n' "$c_bold" "$c_reset" "$arch" "$detected_glibc"
    printf '    %sDistro:%s   %s\n' "$c_bold" "$c_reset" "$distro_name"
    if gpu_vulkan_driver; then
        printf '    %sGPU:%s      %s✓%s Vulkan GPU driver installed\n' "$c_bold" "$c_reset" "$c_green" "$c_reset"
    else
        printf '    %sGPU:%s      %s!%s no hardware Vulkan ICD found\n' "$c_bold" "$c_reset" "$c_yellow" "$c_reset"
    fi
}

print_summary() {
    local cef_found=''
    say "System summary"
    if [ "$platform" = macos ]; then
        printf '    Platform: Apple Silicon macOS (experimental), Metal\n'
    else
        linux_summary
    fi
    if cef_found=$(find_cef_runtime); then
        if cef_needs_update "$cef_found"; then
            printf '    %sBrowser:%s  %s•%s CEF runtime at %s (update available)\n' \
                "$c_bold" "$c_reset" "$c_cyan" "$c_reset" "$cef_found"
        else
            printf '    %sBrowser:%s  %s✓%s CEF runtime at %s\n' \
                "$c_bold" "$c_reset" "$c_green" "$c_reset" "$cef_found"
        fi
    else
        printf '    %sBrowser:%s  %s•%s CEF runtime not installed yet\n' "$c_bold" "$c_reset" "$c_cyan" "$c_reset"
    fi
    printf '\n'
}

bin_on_path() {
    case :$PATH: in *":$bin:"*) return 0 ;; *) return 1 ;; esac
}

# The line that puts ~/.local/bin on PATH for the user's login shell.
path_advice() {
    case ${SHELL##*/} in
        fish) printf '%s' "fish_add_path ~/.local/bin" ;;
        zsh)  printf '%s' "echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc" ;;
        *)    printf '%s' "echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc" ;;
    esac
}

report_session() {
    if [ "$platform" = macos ] && mac_app_is_ours; then return 0; fi
    bin_on_path || warn "$(tilde "$bin") isn't on your PATH; add it with: $(path_advice)"
    [ "$platform" = linux ] || return 0
    [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ] || warn "set WAYLAND_DISPLAY or DISPLAY to open a Romacs window."
    if ! gpu_vulkan_driver; then
        warn "no Vulkan driver for your GPU found; Romacs draws with OpenGL, or on the CPU, slowly. Install your GPU's ($(gpu_vulkan_advice "$distro_family"))."
    fi
}

print_cheatsheet() {
    local run=romacs
    bin_on_path || run=$(tilde "$launcher")
    printf '\n'
    if [ "$platform" = linux ]; then
        ok "Romacs is ready. Start it from your app launcher, or run:"
    else
        if mac_app_is_ours; then
            ok "In Finder, press Shift-Command-G, enter ~/Applications and press Return. Double-click Romacs."
            say "You can also start Romacs from Terminal:"
        else
            ok "Start Romacs from Terminal:"
        fi
    fi
    printf '\n    %s%s%s\n\n' "$c_bold" "$run" "$c_reset"
    printf '  %sThe first start prepares its startup image.%s\n' "$c_dim" "$c_reset"
    if [ "$platform" = macos ]; then
        say "Press Command-O to open a file, Command-S to save and Command-Q to quit."
        if find_cef_runtime >/dev/null; then
            say "For the browser, press Control-X, then W, then O."
        fi
        say "For an agent, press Control-X, then Control-A."
        return 0
    fi
    printf '  %sC-x w o%s   open a URL in the built-in browser\n' "$c_bold" "$c_reset"
    printf '  %sC-x C-a%s   open the Romacs agent\n' "$c_bold" "$c_reset"
}

# True when another architecture's Romacs installation exists in $opt.
other_arch_installed() {
    local candidate
    for candidate in "$opt"/romacs-*-linux "$opt"/romacs-*-macos; do
        [ -e "$candidate" ] || continue
        [ "$candidate" = "$prefix" ] && continue
        return 0
    done
    return 1
}

remove_desktop_files() {
    local dir path
    local -a dirs=("$data_home") files=()
    if [ "$data_home" != "$HOME/.local/share" ]; then dirs+=("$HOME/.local/share"); fi
    # Finish all comparisons before removing anything, so a failed read is retryable.
    for dir in "${dirs[@]}"; do
        for path in "$desktop_path" "$icon_path"; do
            if desktop_asset_is_ours "$dir/$path" "$path"; then files+=("$dir/$path"); fi
        done
    done
    if [ "${#files[@]}" -gt 0 ]; then remove_desktop_assets "${files[@]}"; fi
    if command -v update-desktop-database >/dev/null 2>&1; then
        for dir in "${dirs[@]}"; do
            update-desktop-database -q "$dir/applications" 2>/dev/null || true
        done
    fi
}

uninstall() {
    lock_install
    local helper
    if [ "$platform" = macos ] && mac_app_is_ours; then rm -f -- "$mac_app"; fi
    if ! link_is_ours romacs && [ ! -e "$prefix" ]; then
        if other_arch_installed || ! managed_cef; then
            ok "Romacs isn't installed in $(tilde "$opt"); nothing to remove."
            return 0
        fi
    fi
    if ! other_arch_installed; then
        if [ "$platform" = linux ]; then remove_desktop_files; fi
        # Only a CEF runtime this installer placed; never a hand-installed one.
        if managed_cef; then
            rm -rf -- "$cef_dir"
        fi
    fi
    for helper in romacs "${companions[@]}"; do
        if link_is_ours "$helper"; then rm -f -- "$bin/$helper"; fi
    done
    rm -rf -- "$prefix"
    ok 'Removed Romacs; your init and data stay where they were.'
}

cleanup() {
    restore_cef
    if rollback_release; then
        rm -rf -- "$staging"
    fi
    rm -rf -- "$work" "$cef_staging"
}

interrupted() {
    printf '\n' >&2
    warn "interrupted."
    exit 130
}

main() {
    local cef_mode=auto mpv_mode=auto do_uninstall=0
    trap cleanup EXIT
    trap interrupted INT TERM HUP
    while [ $# -gt 0 ]; do
        case $1 in
            --with-mpv)   mpv_mode=install ;;
            --no-mpv)     mpv_mode=skip ;;
            --with-cef)   cef_mode=install ;;
            --no-cef)     cef_mode=skip ;;
            --yes | -y)   auto_yes=1 ;;
            --no-compile) ;;
            --uninstall)  do_uninstall=1 ;;
            --help | -h)  usage; return 0 ;;
            *)            init_style; die "unknown argument: $1" ;;
        esac
        shift
    done
    init_style
    init_platform "$do_uninstall"
    if [ "$do_uninstall" -eq 1 ]; then
        uninstall
        return 0
    fi
    if [ -n "${ROMACS_TTY:-}" ] && [ -r "$ROMACS_TTY" ]; then
        exec 9<"$ROMACS_TTY"
    fi
    if [ "$mpv_mode" = install ] && [ "$platform" != macos ]; then
        die "--with-mpv is for macOS. Install libmpv.so.2 with your distribution's package manager."
    fi
    check_platform
    local program
    for program in romacs "${companions[@]}"; do check_link "$program"; done
    print_banner
    print_summary
    if [ "$platform" = linux ]; then
        check_tools
        install_libraries
    else
        install_mac_fonts
    fi
    work=$(mktemp -d)
    fetch_release "$work"
    place_release "$work/$name.tar.gz"
    setup_cef "$work" "$cef_mode"
    setup_mpv "$mpv_mode"
    report_session
    print_cheatsheet
}

main "$@"
