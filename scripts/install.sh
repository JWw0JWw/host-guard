#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Unprivileged User Installer
# File: scripts/install.sh
# Version: 0.7.0
# Installs a ~/.local/bin/knownstate symlink, a sysmaint
# compatibility alias, and best-effort bash-completion links
# without changing shell profiles.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

BIN_DIR="${HOME}/.local/bin"
KNOWNSTATE_LINK="${BIN_DIR}/knownstate"
ALIAS_LINK="${BIN_DIR}/sysmaint"
COMPLETION_SOURCE="${KNOWNSTATE_ROOT}/scripts/knownstate-completion.bash"
OLD_COMPLETION_SOURCE="${KNOWNSTATE_ROOT}/scripts/sysmaint-completion.bash"
COMPLETION_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/bash-completion/completions"
COMPLETION_LINK="${COMPLETION_DIR}/knownstate"
COMPLETION_ALIAS_LINK="${COMPLETION_DIR}/sysmaint"

show_help() {
    cat <<'HELP'
KNOWNSTATE UNPRIVILEGED INSTALLER

Usage:
    scripts/install.sh
    scripts/install.sh --uninstall
    scripts/install.sh --help

Installs a symlink at ~/.local/bin/knownstate pointing at this
checkout, plus a ~/.local/bin/sysmaint compatibility alias.
When ~/.local/bin is on PATH, run `knownstate help`; the old
`sysmaint` name still works. No root access or shell-profile
edits are performed. Bash-completion symlinks are added on a
best-effort basis for both names.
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

install_completion_link() {
    local link="$1" target

    [[ -f "$COMPLETION_SOURCE" ]] || return 0

    if [[ -L "$link" ]]; then
        target=$(readlink -f -- "$link" 2>/dev/null || true)
        if [[ "$target" == "$COMPLETION_SOURCE" ]]; then
            return 0
        fi
        if [[ "$target" != "$OLD_COMPLETION_SOURCE" ]]; then
            warning "Leaving unrelated completion symlink in place: $link"
            return 0
        fi
        # A pre-rename install points at the removed sysmaint source.
        # Replace that dangling link with the renamed completion file.
        rm -f -- "$link" || {
            warning "Unable to replace outdated completion symlink: $link"
            return 0
        }
    fi

    if [[ -e "$link" ]]; then
        warning "Leaving unrelated completion file in place: $link"
        return 0
    fi

    if ln -s "$COMPLETION_SOURCE" "$link" 2>/dev/null; then
        success "Installed bash completion: $link"
    else
        warning "Unable to install bash completion: $link"
    fi
}

install_completion() {
    [[ -f "$COMPLETION_SOURCE" ]] || return 0

    if ! mkdir -p "$COMPLETION_DIR" 2>/dev/null; then
        warning "Unable to create completion directory: $COMPLETION_DIR"
        return 0
    fi

    install_completion_link "$COMPLETION_LINK"
    install_completion_link "$COMPLETION_ALIAS_LINK"
}

install_alias() {
    local target

    if [[ -L "$ALIAS_LINK" ]]; then
        target=$(readlink -- "$ALIAS_LINK" 2>/dev/null || true)
        if [[ "$target" == "$KNOWNSTATE_ROOT/knownstate" ]]; then
            success "Already installed: $ALIAS_LINK"
            return 0
        fi
        if [[ "$target" == "$KNOWNSTATE_ROOT/sysmaint" ]]; then
            rm -f -- "$ALIAS_LINK"
        else
            warning "Leaving unrelated alias link in place: $ALIAS_LINK"
            return 0
        fi
    elif [[ -e "$ALIAS_LINK" ]]; then
        warning "Leaving unrelated alias file in place: $ALIAS_LINK"
        return 0
    fi

    if ln -s "$KNOWNSTATE_ROOT/knownstate" "$ALIAS_LINK" 2>/dev/null; then
        success "Installed compatibility alias: $ALIAS_LINK"
    else
        warning "Unable to install compatibility alias: $ALIAS_LINK"
    fi
}

install_knownstate() {
    local target

    [[ -x "$KNOWNSTATE_ROOT/knownstate" ]] \
        || fail "Entrypoint is not executable: $KNOWNSTATE_ROOT/knownstate"

    if [[ -L "$KNOWNSTATE_LINK" ]]; then
        target=$(readlink -f -- "$KNOWNSTATE_LINK" 2>/dev/null || true)
        if [[ "$target" == "$KNOWNSTATE_ROOT/knownstate" ]]; then
            success "Already installed: $KNOWNSTATE_LINK"
            install_completion
            install_alias
            return 0
        fi
        fail "Refusing to replace unrelated symlink: $KNOWNSTATE_LINK"
    fi

    if [[ -e "$KNOWNSTATE_LINK" ]]; then
        fail "Refusing to replace existing file: $KNOWNSTATE_LINK"
    fi

    mkdir -p "$BIN_DIR" || fail "Unable to create $BIN_DIR"
    ln -s "$KNOWNSTATE_ROOT/knownstate" "$KNOWNSTATE_LINK" \
        || fail "Unable to create $KNOWNSTATE_LINK"

    success "Installed $KNOWNSTATE_LINK"
    install_completion
    install_alias
    return 0
}

remove_completion_link() {
    local link="$1" target

    if [[ -L "$link" ]]; then
        target=$(readlink -f -- "$link" 2>/dev/null || true)
        if [[ "$target" == "$COMPLETION_SOURCE" \
            || "$target" == "$OLD_COMPLETION_SOURCE" ]]; then
            rm -f -- "$link"
            success "Removed bash completion: $link"
        else
            warning "Leaving unrelated completion symlink in place: $link"
        fi
    elif [[ -e "$link" ]]; then
        warning "Leaving unrelated completion file in place: $link"
    fi
}

remove_completion() {
    remove_completion_link "$COMPLETION_LINK"
    remove_completion_link "$COMPLETION_ALIAS_LINK"
}

remove_alias() {
    local target

    if [[ -L "$ALIAS_LINK" ]]; then
        target=$(readlink -- "$ALIAS_LINK" 2>/dev/null || true)
        if [[ "$target" == "$KNOWNSTATE_ROOT/knownstate" \
            || "$target" == "$KNOWNSTATE_ROOT/sysmaint" ]]; then
            rm -f -- "$ALIAS_LINK"
            success "Removed $ALIAS_LINK"
        else
            warning "Leaving unrelated alias link in place: $ALIAS_LINK"
        fi
    elif [[ -e "$ALIAS_LINK" ]]; then
        warning "Leaving unrelated alias file in place: $ALIAS_LINK"
    fi
}

uninstall_knownstate() {
    local target

    remove_completion

    if [[ -L "$KNOWNSTATE_LINK" ]]; then
        target=$(readlink -f -- "$KNOWNSTATE_LINK" 2>/dev/null || true)
        if [[ "$target" != "$KNOWNSTATE_ROOT/knownstate" ]]; then
            fail "Refusing to remove unrelated symlink: $KNOWNSTATE_LINK"
        fi
        rm -f -- "$KNOWNSTATE_LINK"
        success "Removed $KNOWNSTATE_LINK"
    elif [[ -e "$KNOWNSTATE_LINK" ]]; then
        fail "Refusing to remove regular file: $KNOWNSTATE_LINK"
    else
        notice "No knownstate symlink is installed at $KNOWNSTATE_LINK"
    fi

    remove_alias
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
        if [[ ! -f "$KNOWNSTATE_ROOT/lib/common.sh" ]]; then
            fail "Shared library not found: $KNOWNSTATE_ROOT/lib/common.sh"
        fi
        # shellcheck disable=SC1090
        source "$KNOWNSTATE_ROOT/lib/common.sh"
        uninstall_knownstate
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

if [[ ! -f "$KNOWNSTATE_ROOT/lib/common.sh" ]]; then
    fail "Shared library not found: $KNOWNSTATE_ROOT/lib/common.sh"
fi

# shellcheck disable=SC1090
source "$KNOWNSTATE_ROOT/lib/common.sh"
KNOWNSTATE_ROOT="$KNOWNSTATE_ROOT"

install_knownstate

case ":${PATH}:" in
    *":${BIN_DIR}:"*)
        ;;
    *)
        warning "${BIN_DIR} is not on PATH. Add this to your shell profile:"
        printf '  export PATH="%s:$PATH"\n' "$BIN_DIR"
        ;;
esac

knownstate_init
success "Run 'knownstate help' to get started. 'sysmaint' still works as an alias."
