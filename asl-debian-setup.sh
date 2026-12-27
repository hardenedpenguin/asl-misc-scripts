#!/bin/sh
#
# Copyright (C) 2026 Jory A. Pratt, W5GLE <geekypenguin@gmail.com>
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 2 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with this program; if not, write to the Free Software Foundation, Inc.,
# 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
#
# Detects Debian 12/13 on amd64/arm64, configures the AllStarLink package
# repository, and optionally installs packages from that repo. On Debian 13
# (Trixie) the repo publishes asl3, asl-web-ui, and asl3-appliance variants
# (including Arduino UNO Q); on Debian 12 (Bookworm) the repo publishes asl3
# and asl3-pi-appliance (not asl-web-ui or the Trixie appliance metapackages).
#

set -e

REPO_BASE="https://repo.allstarlink.org/public"
TMP_DIR="/tmp"
DEB_FILE=""

if [ -t 1 ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    NC=''
fi

info() { printf '%s%s%s\n' "${GREEN}" "$*" "${NC}"; }
warn() { printf '%s%s%s\n' "${YELLOW}" "$*" "${NC}"; }
err()  { printf '%s%s%s\n' "${RED}" "$*" "${NC}"; }

check_privileges() {
    if [ "$(id -u)" -ne 0 ]; then
        err "This script must be run as root."
        err "Use: curl -sSL .../asl-debian-setup.sh | sudo sh"
        exit 1
    fi
}

detect_os() {
    if [ ! -f /etc/os-release ]; then
        err "Cannot detect OS: /etc/os-release not found."
        exit 1
    fi

    # shellcheck disable=SC1091
    . /etc/os-release

    if [ "${ID}" != "debian" ]; then
        err "Unsupported OS: ${ID:-unknown}"
        err "AllStarLink repo setup currently supports Debian only."
        err "See: https://allstarlink.github.io/install/debian/install/"
        exit 1
    fi

    ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
    case "${ARCH}" in
        amd64|x86_64|arm64|aarch64) ;;
        *)
            err "Unsupported architecture: ${ARCH}"
            err "AllStarLink requires 64-bit amd64 or arm64."
            exit 1
            ;;
    esac

    VERSION_MAJOR="${VERSION_ID%%.*}"
    case "${VERSION_MAJOR}" in
        13)
            DEB_FILE="asl-apt-repos.deb13_all.deb"
            info "Detected: Debian ${VERSION_ID} (Trixie)"
            ;;
        12)
            DEB_FILE="asl-apt-repos.deb12_all.deb"
            info "Detected: Debian ${VERSION_ID} (Bookworm)"
            ;;
        *)
            err "Unsupported Debian version: ${VERSION_ID}"
            err "AllStarLink supports Debian 12 (Bookworm) and Debian 13 (Trixie)."
            exit 1
            ;;
    esac
}

setup_repo() {
    info "Downloading ${DEB_FILE}..."
    DEB_PATH="$(mktemp "${TMP_DIR}/asl-apt-repos.XXXXXX.deb")"
    trap 'rm -f "${DEB_PATH}"' EXIT INT TERM
    if command -v curl >/dev/null 2>&1; then
        if ! curl -sSLf -o "${DEB_PATH}" "${REPO_BASE}/${DEB_FILE}"; then
            err "Failed to download ${DEB_FILE}"
            exit 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget -q -O "${DEB_PATH}" "${REPO_BASE}/${DEB_FILE}"; then
            err "Failed to download ${DEB_FILE}"
            exit 1
        fi
    else
        err "Neither curl nor wget found. Please install one of them."
        exit 1
    fi

    info "Installing AllStarLink package repository..."
    if ! dpkg -i "${DEB_PATH}"; then
        err "dpkg install failed. You may need to run: apt-get install -f"
        exit 1
    fi

    info "Updating package lists..."
    if ! env DEBIAN_FRONTEND=noninteractive apt-get update; then
        err "apt-get update failed."
        exit 1
    fi

    rm -f "${DEB_PATH}"
    trap - EXIT INT TERM

    info "AllStarLink repository setup complete."
}

can_open_tty() {
    # /dev/tty can exist and look readable even when this process has no
    # controlling terminal (docker, cron, ssh without -t). Opening it is the
    # reliable check.
    (exec 3</dev/tty) 2>/dev/null
}

print_manual_install() {
    if [ "${VERSION_MAJOR}" = "12" ]; then
        info "Run manually to install (Bookworm): apt install asl3"
        info "  or Pi appliance: apt install asl3-pi-appliance"
    else
        info "Run manually to install: apt install asl3"
        info "  or with the web UI: apt install asl3 asl-web-ui"
        info "  or an appliance: asl3-appliance / asl3-appliance-pc /"
        info "                   asl3-appliance-pi / asl3-appliance-uno-q"
    fi
}

prompt_install() {
    # Piping the script (e.g. curl ... | sudo sh) leaves stdin as the pipe, not a
    # TTY, so read the menu choice from the controlling terminal when possible.
    if [ -t 0 ]; then
        READ_SOURCE=""
    elif can_open_tty; then
        READ_SOURCE="/dev/tty"
    else
        print_manual_install
        return 0
    fi

    printf '\n'
    info "What would you like to install?"
    printf '\n'

    if [ "${VERSION_MAJOR}" = "12" ]; then
        warn "Debian 12 (Bookworm): VM/PC appliance metapackages are on Debian 13 (Trixie) only."
        printf '\n'
        printf '  1) asl3              - Standard ASL3 (any platform)\n'
        printf '  2) asl3-pi-appliance - Appliance for Raspberry Pi\n'
        printf '  3) Skip              - Do not install now\n'
        printf '\n'
        printf 'Choice [1-3] (default 3): '
    else
        printf '  1) asl3                   - Standard ASL3 (any platform)\n'
        printf '  2) asl3 asl-web-ui        - Standard ASL3 plus web configuration UI\n'
        printf '  3) asl3-appliance         - Appliance for VMs/VPS/generic hardware\n'
        printf '  4) asl3-appliance-pc      - Appliance for PC hardware (mDNS, swap management)\n'
        printf '  5) asl3-appliance-pi      - Appliance for Raspberry Pi\n'
        printf '  6) asl3-appliance-uno-q   - Appliance for Arduino UNO Q\n'
        printf '  7) Skip                   - Do not install now\n'
        printf '\n'
        printf 'Choice [1-7] (default 7): '
    fi

    if [ -n "${READ_SOURCE}" ]; then
        if ! read -r choice < "${READ_SOURCE}"; then
            print_manual_install
            return 0
        fi
    elif ! read -r choice; then
        print_manual_install
        return 0
    fi
    choice="${choice:-}"

    if [ "${VERSION_MAJOR}" = "12" ]; then
        case "${choice}" in
            1) PKG="asl3" ;;
            2) PKG="asl3-pi-appliance" ;;
            3|"") return 0 ;;
            *) warn "Invalid choice. Skipping install."; return 0 ;;
        esac
    else
        case "${choice}" in
            1) PKG="asl3" ;;
            2) PKG="asl3 asl-web-ui" ;;
            3) PKG="asl3-appliance" ;;
            4) PKG="asl3-appliance-pc" ;;
            5) PKG="asl3-appliance-pi" ;;
            6) PKG="asl3-appliance-uno-q" ;;
            7|"") return 0 ;;
            *) warn "Invalid choice. Skipping install."; return 0 ;;
        esac
    fi

    info "Installing ${PKG}..."
    # Word-split PKG so "asl3 asl-web-ui" installs both packages.
    # shellcheck disable=SC2086
    if env DEBIAN_FRONTEND=noninteractive apt-get install -y ${PKG}; then
        info "Installation complete."
        info "Next: sudo asl-menu   (set node number and audio interface)"
        info "Docs: https://allstarlink.github.io/install/debian/install/"
    else
        err "Installation failed."
        exit 1
    fi

    return 0
}

main() {
    check_privileges
    detect_os
    setup_repo
    prompt_install
}

main "$@"
