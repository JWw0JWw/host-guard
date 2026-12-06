#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Unprivileged User Installer
# File: scripts/install.sh
# Version: 0.7.0
# Installs a ~/.local/bin/sysmaint symlink and an optional
# bash-completion symlink without changing shell profiles.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

BIN_DIR="${HOME}/.local/bin"
SYSMAINT_LINK="${BIN_DIR}/sysmaint"
COMPLETION_SOURCE="${SYSMAINT_ROOT}/scripts/sysmaint-completion.bash"
COMPLETION_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/bash-completion/completions"
COMPLETION_LINK="${COMPLETION_DIR}/sysmaint"

show_help() {
    cat <<'HELP'
SYSMAINT UNPRIVILEGED INSTALLER

Usage:
    scripts/install.sh
    scripts/install.sh --uninstall
    scripts/install.sh --help

Installs a symlink at ~/.local/bin/sysmaint pointing at this
checkout. When ~/.local/bin is on PATH, run `sysmaint help`.
No root access or shell-profile edits are performed.
A bash-completion symlink is added on a best-effort basis.
HELP
}

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    exit 1
}

has_command() {
    command -v "$1" >/dev/null 2>&1
}

check_required_tools() {
    local missing=()

    for tool in python3 readlink mkdir ln rm; do
        has_command "$tool" || missing+=("$tool")
    done

    if (( ${#missing[@]} > 0 )); then
        fail "Required tools are missing: ${missing[*]}"
    fi
}

report_optional_tools() {
    local missing=()
    local tool

    for tool in systemctl journalctl ss ip sensors smartctl notify-send \
        tar gzip sha256sum findmnt dpkg-query apt-get; do
        has_command "$tool" || missing+=("$tool")
    done

    if (( ${#missing[@]} > 0 )); then
        printf '[INFO] Optional tools not found: %s\n' "${missing[*]}"
        printf '[INFO] Audits that need them will skip cleanly or report INFO.\n'
    fi
}

install_completion() {
    local target

    [[ -f "$COMPLETION_SOURCE" ]] || return 0

    if ! mkdir -p "$COMPLETION_DIR" 2>/dev/null; then
        warning "Unable to create completion directory: $COMPLETION_DIR"
        return 0
    fi

    if [[ -L "$COMPLETION_LINK" ]]; then
        target=$(readlink -f -- "$COMPLETION_LINK" 2>/dev/null || true)
        if [[ "$target" == "$COMPLETION_SOURCE" ]]; then
            return 0
        fi
        warning "Leaving unrelated completion symlink in place: $COMPLETION_LINK"
        return 0
    fi

    if [[ -e "$COMPLETION_LINK" ]]; then
        warning "Leaving unrelated completion file in place: $COMPLETION_LINK"
        return 0
    fi

    if ln -s "$COMPLETION_SOURCE" "$COMPLETION_LINK" 2>/dev/null; then
        success "Installed bash completion: $COMPLETION_LINK"
    else
        warning "Unable to install bash completion: $COMPLETION_LINK"
    fi
}

install_sysmaint() {
    local target

    [[ -x "$SYSMAINT_ROOT/sysmaint" ]] \
        || fail "Entrypoint is not executable: $SYSMAINT_ROOT/sysmaint"

    if [[ -L "$SYSMAINT_LINK" ]]; then
        target=$(readlink -f -- "$SYSMAINT_LINK" 2>/dev/null || true)
        if [[ "$target" == "$SYSMAINT_ROOT/sysmaint" ]]; then
            success "Already installed: $SYSMAINT_LINK"
            install_completion
            return 0
        fi
        fail "Refusing to replace unrelated symlink: $SYSMAINT_LINK"
    fi

    if [[ -e "$SYSMAINT_LINK" ]]; then
        fail "Refusing to replace existing file: $SYSMAINT_LINK"
    fi

    mkdir -p "$BIN_DIR" || fail "Unable to create $BIN_DIR"
    ln -s "$SYSMAINT_ROOT/sysmaint" "$SYSMAINT_LINK" \
        || fail "Unable to create $SYSMAINT_LINK"

    success "Installed $SYSMAINT_LINK"
    install_completion
    return 0
}

remove_completion() {
    local target

    if [[ -L "$COMPLETION_LINK" ]]; then
        target=$(readlink -f -- "$COMPLETION_LINK" 2>/dev/null || true)
        if [[ "$target" == "$COMPLETION_SOURCE" ]]; then
            rm -f -- "$COMPLETION_LINK"
            success "Removed bash completion: $COMPLETION_LINK"
        else
            warning "Leaving unrelated completion symlink in place: $COMPLETION_LINK"
        fi
    elif [[ -e "$COMPLETION_LINK" ]]; then
        warning "Leaving unrelated completion file in place: $COMPLETION_LINK"
    fi
}

uninstall_sysmaint() {
    local target

    remove_completion

    if [[ -L "$SYSMAINT_LINK" ]]; then
        target=$(readlink -f -- "$SYSMAINT_LINK" 2>/dev/null || true)
        if [[ "$target" != "$SYSMAINT_ROOT/sysmaint" ]]; then
            fail "Refusing to remove unrelated symlink: $SYSMAINT_LINK"
        fi
        rm -f -- "$SYSMAINT_LINK"
        success "Removed $SYSMAINT_LINK"
        return 0
    fi

    if [[ -e "$SYSMAINT_LINK" ]]; then
        fail "Refusing to remove regular file: $SYSMAINT_LINK"
    fi

    notice "No sysmaint symlink is installed at $SYSMAINT_LINK"
    return 0
}

if (( $# > 1 )); then
    printf '[FAIL] Unexpected installer arguments: %s\n' "${*:2}" >&2
    show_help >&2
    exit 2
fi

action="${1:-install}"

case "$action" in
    --help|-h)
        show_help
        exit 0
        ;;
    --uninstall)
        if [[ ! -f "$SYSMAINT_ROOT/lib/common.sh" ]]; then
            fail "Shared library not found: $SYSMAINT_ROOT/lib/common.sh"
        fi
        # shellcheck disable=SC1090
        source "$SYSMAINT_ROOT/lib/common.sh"
        uninstall_sysmaint
        exit $?
        ;;
    install)
        ;;
    *)
        printf '[FAIL] Unknown installer option: %s\n' "$action" >&2
        show_help >&2
        exit 2
        ;;
esac

check_required_tools
report_optional_tools

if [[ ! -f "$SYSMAINT_ROOT/lib/common.sh" ]]; then
    fail "Shared library not found: $SYSMAINT_ROOT/lib/common.sh"
fi

# shellcheck disable=SC1090
source "$SYSMAINT_ROOT/lib/common.sh"
SYSMAINT_ROOT="$SYSMAINT_ROOT"

install_sysmaint

case ":${PATH}:" in
    *":${BIN_DIR}:"*)
        ;;
    *)
        warning "${BIN_DIR} is not on PATH. Add this to your shell profile:"
        printf '  export PATH="%s:$PATH"\n' "$BIN_DIR"
        ;;
esac

sysmaint_init
success "Run 'sysmaint help' to get started."
