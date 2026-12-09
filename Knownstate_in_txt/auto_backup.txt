#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Automated External SSD Backup Runner
# File: modules/backup/auto_backup.sh
# Version: 0.8.0
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"
KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

MOUNT="${BACKUP_MOUNT_DIR:-}"
if [[ -z "$MOUNT" ]]; then
    info "Automatic external backup is disabled; set BACKUP_MOUNT_DIR in config/local.conf."
    exit 0
fi

if ! mountpoint -q "$MOUNT"; then
    exit 0
fi

# A. Back up the Knownstate repository (keeps 5 newest)
SYS_DEST="$MOUNT/KnownstateBackups"
mkdir -p "$SYS_DEST"
if ! find "$SYS_DEST" -maxdepth 1 -type f -name "knownstate-project-*.tar.gz" -mtime -7 | grep -q .; then
    if "$KNOWNSTATE_ROOT/knownstate" backup create "$SYS_DEST" project --yes; then
        ls -1t "$SYS_DEST"/knownstate-project-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r -I{} rm -f -- "{}" "{}.sha256" || true
    fi
fi

# B. Back up ~/Desktop/Dev (verified tar.gz + sha256, keeps 5 newest)
DEV_SRC="$HOME/Desktop/Dev"
DEV_DEST="$MOUNT/DevBackups"
if [[ -d "$DEV_SRC" ]]; then
    mkdir -p "$DEV_DEST"
    if ! find "$DEV_DEST" -maxdepth 1 -type f -name "dev-backup-*.tar.gz" -mtime -7 | grep -q .; then
        TS=$(date "+%Y%m%d_%H%M%S")
        ARCHIVE="$DEV_DEST/dev-backup-${TS}.tar.gz"
        TMP=$(mktemp --tmpdir="$DEV_DEST" ".dev-backup.XXXXXX")
        if tar -czf "$TMP" -C "$HOME/Desktop" "Dev" && gzip -t "$TMP"; then
            mv -- "$TMP" "$ARCHIVE"
            (cd "$DEV_DEST" && sha256sum "$(basename "$ARCHIVE")" > "${ARCHIVE}.sha256")
            ls -1t "$DEV_DEST"/dev-backup-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r -I{} rm -f -- "{}" "{}.sha256" || true
        else
            rm -f -- "$TMP"
        fi
    fi
fi
