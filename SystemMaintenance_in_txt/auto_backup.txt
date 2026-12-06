#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Automated External SSD Backup Runner
# File: modules/backup/auto_backup.sh
# Version: 0.7.0
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
MOUNT="/run/media/jw/034e4a7c-2f08-4919-a698-63815ff4880c"

if ! mountpoint -q "$MOUNT"; then
    exit 0
fi

# A. Back up ~/SystemMaintenance (keeps 5 newest)
SYS_DEST="$MOUNT/SysMaintBackups"
mkdir -p "$SYS_DEST"
if ! find "$SYS_DEST" -maxdepth 1 -type f -name "sysmaint-project-*.tar.gz" -mtime -7 | grep -q .; then
    if "$SYSMAINT_ROOT/sysmaint" backup create "$SYS_DEST" project --yes; then
        ls -1t "$SYS_DEST"/sysmaint-project-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r -I{} rm -f -- "{}" "{}.sha256" || true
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
