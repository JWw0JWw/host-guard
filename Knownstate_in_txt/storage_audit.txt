#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Storage Audit Module
# File: modules/storage/storage_audit.sh
# Version: 0.7.0
# Read-only disk usage, large files, and duplicate summary
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

LARGE_FILE_SIZE="${LARGE_FILE_SIZE:-+500M}"
OLD_DOWNLOAD_DAYS="${OLD_DOWNLOAD_DAYS:-180}"
# Additional colon-separated glob patterns excluded from the large-file scan.
LARGE_FILE_EXCLUDE_PATHS="${LARGE_FILE_EXCLUDE_PATHS:-}"

# ------------------------------------------------------------
# Mounted filesystems overview
# ------------------------------------------------------------

check_filesystems() {
    section "Mounted Filesystem Overview"
    df -hT -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -h
}

# ------------------------------------------------------------
# Top space consumers in $HOME
# ------------------------------------------------------------

check_home_top_dirs() {
    section "Top Directories in $HOME"
    du -xhd 1 "$HOME" 2>/dev/null | sort -hr | head -n 15 || true
}

# ------------------------------------------------------------
# Large files in $HOME
# ------------------------------------------------------------

# Built-in $HOME/.cache/* plus the configured LARGE_FILE_EXCLUDE_PATHS.
large_file_exclusions() {
    printf '%s\n' "$HOME/.cache/*"

    if [[ -z "$LARGE_FILE_EXCLUDE_PATHS" ]]; then
        return 0
    fi

    printf '%s\n' "$LARGE_FILE_EXCLUDE_PATHS" | tr ':' '\n' | sed '/^$/d'
}

check_large_files() {
    section "Large Files in $HOME (${LARGE_FILE_SIZE})"

    local -a find_excludes=()
    local pattern
    while IFS= read -r pattern; do
        if [[ -n "$pattern" ]]; then
            find_excludes+=(-not -path "$pattern")
        fi
    done < <(large_file_exclusions)

    local -a large_files=()
    mapfile -t large_files < <(
        find "$HOME" -xdev -type f -size "$LARGE_FILE_SIZE" \
            "${find_excludes[@]}" \
            -printf '%s\t%p\n' 2>/dev/null | sort -nr | head -n 20 || true
    )

    if (( ${#large_files[@]} == 0 )); then
        success "No files larger than ${LARGE_FILE_SIZE} found in $HOME."
        record_finding "PASS" "KNOWNSTATE_LARGE_FILES_NONE" \
            "No files larger than ${LARGE_FILE_SIZE} found in $HOME" "" ""
        return
    fi

    notice "Found ${#large_files[@]} file(s) larger than ${LARGE_FILE_SIZE}:"
    local entry size_bytes file_path size_hr
    for entry in "${large_files[@]}"; do
        size_bytes="${entry%%$'\t'*}"
        file_path="${entry#*$'\t'}"
        size_hr=$(numfmt --to=iec-i --suffix=B "$size_bytes" 2>/dev/null || printf '%s B' "$size_bytes")
        printf '  %-10s  %s\n' "$size_hr" "$file_path"
    done

    record_finding "NOTICE" "KNOWNSTATE_LARGE_FILES_FOUND" \
        "Found ${#large_files[@]} large file(s) exceeding ${LARGE_FILE_SIZE} in $HOME" \
        "Top consumer: ${large_files[0]#*$'\t'}" ""
}

# ------------------------------------------------------------
# Stale files in ~/Downloads
# ------------------------------------------------------------

check_old_downloads() {
    section "Old Files in Downloads (> ${OLD_DOWNLOAD_DAYS} days)"

    if [[ ! -d "$HOME/Downloads" ]]; then
        info "$HOME/Downloads does not exist."
        return
    fi

    local old_count
    old_count=$(find "$HOME/Downloads" -type f -mtime "+${OLD_DOWNLOAD_DAYS}" 2>/dev/null | wc -l)

    if (( old_count == 0 )); then
        success "No files older than ${OLD_DOWNLOAD_DAYS} days in Downloads."
        record_finding "PASS" "KNOWNSTATE_OLD_DOWNLOADS_NONE" \
            "No stale files older than ${OLD_DOWNLOAD_DAYS} days in Downloads" "" ""
    else
        notice "Found ${old_count} file(s) in Downloads older than ${OLD_DOWNLOAD_DAYS} days."
        find "$HOME/Downloads" -type f -mtime "+${OLD_DOWNLOAD_DAYS}" \
            -printf '  %TY-%Tm-%Td  %p\n' 2>/dev/null | sort | head -n 15 || true
        record_finding "NOTICE" "KNOWNSTATE_OLD_DOWNLOADS_FOUND" \
            "Found ${old_count} file(s) in Downloads older than ${OLD_DOWNLOAD_DAYS} days" \
            "Directory: $HOME/Downloads" ""
    fi
}

# ------------------------------------------------------------
# Latest duplicate scan summary
# ------------------------------------------------------------

check_duplicate_summary() {
    section "Duplicate File Scan Summary"

    local report_dir="$KNOWNSTATE_ROOT/reports"
    local latest_dup=""

    if [[ -d "$report_dir" ]]; then
        latest_dup=$(ls -1t "$report_dir"/duplicates_*.csv 2>/dev/null | head -n 1 || true)
    fi

    if [[ -z "$latest_dup" || ! -f "$latest_dup" ]]; then
        info "No duplicate scan report found yet. Run 'knownstate duplicates' to scan."
        record_finding "INFO" "KNOWNSTATE_DUPLICATE_NO_SCAN" \
            "No prior duplicate file scan report exists" "" ""
        return
    fi

    local dup_rows
    dup_rows=$(tail -n +2 "$latest_dup" 2>/dev/null | wc -l)
    info "Latest duplicate report: $(basename "$latest_dup")"

    local tier1=0 tier2=0 tier3=0
    local tier_counts=""

    if command_exists python3; then
        tier_counts=$(python3 - "$latest_dup" 2>/dev/null <<'PY'
import csv
import sys

counts = {1: 0, 2: 0, 3: 0}

with open(sys.argv[1], newline="", encoding="utf-8") as handle:
    reader = csv.DictReader(handle)

    # Older reports predate tier classification.
    if "Tier" not in (reader.fieldnames or []):
        raise SystemExit(2)

    for row in reader:
        try:
            tier = int(row.get("Tier", ""))
        except (TypeError, ValueError):
            continue

        if tier in counts:
            counts[tier] += 1

print(counts[1], counts[2], counts[3])
PY
) || true
        read -r tier1 tier2 tier3 <<< "${tier_counts:-0 0 0}"
    fi

    if (( dup_rows == 0 )); then
        success "Zero duplicate files recorded in latest scan."
        record_finding "PASS" "KNOWNSTATE_DUPLICATE_NONE" \
            "Latest duplicate scan found zero duplicate files" "" ""
    elif [[ -n "$tier_counts" ]]; then
        notice "Latest scan lists ${dup_rows} duplicate file entries (Tier 1: ${tier1}, Tier 2: ${tier2}, Tier 3: ${tier3})."
        record_finding "NOTICE" "KNOWNSTATE_DUPLICATE_FILES" \
            "Latest duplicate scan lists ${dup_rows} duplicate file entries" \
            "Report: $(basename "$latest_dup"); Tier 1: ${tier1}; Tier 2: ${tier2}; Tier 3 (hidden/sensitive): ${tier3}" ""

        if (( tier3 > 0 )); then
            notice "Tier 3 duplicates touch hidden or system paths; review them manually before cleanup."
        fi
    else
        notice "Latest scan lists ${dup_rows} duplicate file entries."
        record_finding "NOTICE" "KNOWNSTATE_DUPLICATE_FILES" \
            "Latest duplicate scan lists ${dup_rows} duplicate file entries" \
            "Report: $(basename "$latest_dup") (pre-tier format; rescan for tiers)" ""
    fi
}

# ------------------------------------------------------------
# Filesystem integrity & mount analysis (read-only)
# ------------------------------------------------------------

check_mount_integrity() {
    section "Filesystem Mount Integrity"

    local ro_mounts=""
    if command_exists findmnt; then
        ro_mounts=$(findmnt -rn -t ext4,ext3,ext2,xfs,btrfs,vfat,ntfs3 \
            -o SOURCE,TARGET,FSTYPE,OPTIONS 2>/dev/null \
            | awk '$4 ~ /(^|,)ro(,|$)/ {print $0}')
    fi

    local missing_mounts=""
    if [[ -r /etc/fstab ]] && command_exists findmnt; then
        while read -r fs_spec fs_file fs_vfstype fs_mntops _ _; do
            [[ -z "$fs_spec" || "$fs_spec" == \#* ]] && continue
            [[ "$fs_vfstype" == "swap" || "$fs_file" == "none" ]] && continue
            [[ ",${fs_mntops}," == *",noauto,"* ]] && continue

            if ! findmnt -rn --target "$fs_file" >/dev/null 2>&1; then
                missing_mounts+="${fs_file} (${fs_spec})\n"
            fi
        done < /etc/fstab
    fi

    local mount_issues=0

    if [[ -n "$ro_mounts" ]]; then
        critical "Read-only block filesystem mount(s) detected:"
        printf '  %s\n' "$ro_mounts"
        record_finding "CRITICAL" "KNOWNSTATE_RO_MOUNT_DETECTED" \
            "One or more block filesystems are mounted read-only" \
            "$ro_mounts" ""
        mount_issues=1
    fi

    if [[ -n "$missing_mounts" ]]; then
        warning "Configured /etc/fstab mount(s) are not currently mounted:"
        printf '%b' "$missing_mounts" | sed 's/^/  /'
        record_finding "WARN" "KNOWNSTATE_FSTAB_MISSING_MOUNT" \
            "One or more /etc/fstab entries are not mounted" \
            "$(printf '%b' "$missing_mounts" | tr '\n' '; ')" ""
        mount_issues=1
    fi

    if (( mount_issues == 0 )); then
        success "All /etc/fstab block filesystems are mounted read-write cleanly."
        record_finding "PASS" "KNOWNSTATE_MOUNTS_OK" \
            "All configured filesystems are mounted read-write cleanly" "" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_STORAGE_AUDIT_NO_AUTORUN:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi

while (( $# > 0 )); do
    case "$1" in
        --full)
            KNOWNSTATE_TERMINAL_DETAIL="full"
            ;;
        --quiet)
            KNOWNSTATE_TERMINAL_DETAIL="quiet"
            ;;
        --notify)
            KNOWNSTATE_NOTIFY_REQUESTED=1
            ;;
        help|-h|--help)
            info "Usage: knownstate storage [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected storage arguments: $*"
            info "Usage: knownstate storage [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "storage"

run_storage_audit() {
    banner
    check_filesystems
    check_mount_integrity
    check_home_top_dirs
    check_large_files
    check_old_downloads
    check_duplicate_summary
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_storage_audit
    finalize_findings
else
    knownstate_report_module "storage" "KNOWNSTATE STORAGE AUDIT" \
        run_storage_audit "knownstate storage --full"
fi
