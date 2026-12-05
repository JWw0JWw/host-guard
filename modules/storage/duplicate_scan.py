#!/usr/bin/env python3

# ============================================================
# SYSMAINT - Duplicate File Scanner
# File: modules/storage/duplicate_scan.py
# Version: 0.5.0
#
# Read-only duplicate detection using file size and SHA-256.
# No files are moved, renamed, or deleted.
# ============================================================

import argparse
import csv
import hashlib
import os
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path


# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

SYSMAINT_ROOT = Path.home() / "SystemMaintenance"
REPORT_DIR = SYSMAINT_ROOT / "reports"

DEFAULT_MIN_SIZE_MIB = 1
HASH_CHUNK_SIZE = 4 * 1024 * 1024  # 4 MiB

EXCLUDED_DIR_NAMES = {
    ".cache",
    ".thumbnails",
    ".mozilla",
    ".vscode",
    "snap",
}

EXCLUDED_RELATIVE_PATHS = {
    Path(".local/share/Trash"),
}


# ------------------------------------------------------------
# File discovery
# ------------------------------------------------------------

def discover_files(root, minimum_size):
    """Find eligible regular files without following symlinks."""

    files_by_size = defaultdict(list)
    scanned_count = 0
    skipped_count = 0

    def handle_walk_error(error):
        nonlocal skipped_count
        skipped_count += 1

    for current_root, directories, filenames in os.walk(
        root,
        topdown=True,
        followlinks=False,
        onerror=handle_walk_error,
    ):
        current_path = Path(current_root)

        # Prevent scanning excluded directories.
        directories[:] = [
            name for name in directories
            if name not in EXCLUDED_DIR_NAMES
            and not (current_path / name).is_symlink()
            and (current_path / name).relative_to(root)
            not in EXCLUDED_RELATIVE_PATHS
        ]

        for filename in filenames:
            filepath = current_path / filename

            try:
                file_stat = filepath.stat(follow_symlinks=False)

                # Ignore symbolic links and non-regular files.
                if not filepath.is_file() or filepath.is_symlink():
                    continue

                if file_stat.st_size < minimum_size:
                    continue

                # Record device and inode to identify hard links.
                identity = (file_stat.st_dev, file_stat.st_ino)

                files_by_size[file_stat.st_size].append(
                    (filepath, identity)
                )

                scanned_count += 1

            except (PermissionError, OSError):
                skipped_count += 1

    return files_by_size, scanned_count, skipped_count


# ------------------------------------------------------------
# SHA-256 calculation
# ------------------------------------------------------------

def calculate_sha256(filepath):
    """Calculate a file's SHA-256 hash using bounded memory."""

    digest = hashlib.sha256()

    with filepath.open("rb") as file_handle:
        while True:
            chunk = file_handle.read(HASH_CHUNK_SIZE)

            if not chunk:
                break

            digest.update(chunk)

    return digest.hexdigest()


# ------------------------------------------------------------
# Duplicate verification
# ------------------------------------------------------------

def identify_duplicates(files_by_size):
    """Hash only files that have at least one same-size candidate."""

    duplicate_groups = []
    candidate_count = sum(
        len(files)
        for files in files_by_size.values()
        if len(files) > 1
    )

    hashed_count = 0
    skipped_count = 0

    for size, files in files_by_size.items():
        if len(files) < 2:
            continue

        groups_by_hash = defaultdict(list)
        identities_seen = set()

        for filepath, identity in files:
            # Hard links are the same underlying file, not duplicate data.
            if identity in identities_seen:
                continue

            identities_seen.add(identity)

            try:
                file_hash = calculate_sha256(filepath)
                hashed_count += 1
                groups_by_hash[file_hash].append(filepath)

            except (PermissionError, OSError):
                skipped_count += 1

        for file_hash, matching_files in groups_by_hash.items():
            if len(matching_files) > 1:
                duplicate_groups.append({
                    "size": size,
                    "sha256": file_hash,
                    "files": sorted(
                        matching_files,
                        key=lambda path: str(path).casefold(),
                    ),
                })

    return duplicate_groups, candidate_count, hashed_count, skipped_count


# ------------------------------------------------------------
# Report generation
# ------------------------------------------------------------

def write_reports(duplicate_groups):
    """Write human-readable and CSV reports."""

    REPORT_DIR.mkdir(parents=True, exist_ok=True)

    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")

    text_report = REPORT_DIR / f"duplicates_{timestamp}.txt"
    csv_report = REPORT_DIR / f"duplicates_{timestamp}.csv"

    total_duplicate_files = 0
    recoverable_bytes = 0

    for group in duplicate_groups:
        file_count = len(group["files"])
        total_duplicate_files += file_count
        recoverable_bytes += group["size"] * (file_count - 1)

    # Human-readable report.
    with text_report.open("w", encoding="utf-8") as report:
        report.write("SYSMAINT - DUPLICATE FILE REPORT\n")
        report.write("=" * 60 + "\n")
        report.write(f"Generated: {datetime.now().isoformat(timespec='seconds')}\n")
        report.write(f"Duplicate groups: {len(duplicate_groups)}\n")
        report.write(f"Files in duplicate groups: {total_duplicate_files}\n")
        report.write(
            f"Potentially recoverable space: "
            f"{format_bytes(recoverable_bytes)}\n"
        )
        report.write("\n")

        if not duplicate_groups:
            report.write("No duplicate files were found.\n")

        for number, group in enumerate(duplicate_groups, start=1):
            report.write("-" * 60 + "\n")
            report.write(f"GROUP {number}\n")
            report.write(f"File size: {format_bytes(group['size'])}\n")
            report.write(f"SHA-256: {group['sha256']}\n")

            for filepath in group["files"]:
                report.write(f"  {filepath}\n")

            report.write("\n")

        report.write("=" * 60 + "\n")
        report.write("No files were modified, moved, or deleted.\n")

    # Machine-readable CSV report.
    with csv_report.open("w", newline="", encoding="utf-8") as report:
        writer = csv.writer(report)
        writer.writerow([
            "Group",
            "File Size (bytes)",
            "SHA-256",
            "File Path",
        ])

        for number, group in enumerate(duplicate_groups, start=1):
            for filepath in group["files"]:
                writer.writerow([
                    number,
                    group["size"],
                    group["sha256"],
                    str(filepath),
                ])

    return text_report, csv_report, total_duplicate_files, recoverable_bytes


# ------------------------------------------------------------
# Formatting
# ------------------------------------------------------------

def format_bytes(value):
    """Convert bytes to a readable storage measurement."""

    units = ["B", "KiB", "MiB", "GiB", "TiB"]
    amount = float(value)

    for unit in units:
        if amount < 1024 or unit == units[-1]:
            return f"{amount:.2f} {unit}"

        amount /= 1024

    return f"{amount:.2f} TiB"


# ------------------------------------------------------------
# Main
# ------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(
        description="Read-only duplicate file detection for Sysmaint."
    )

    parser.add_argument(
        "--scan-dir",
        default=os.environ.get("DUPLICATE_SCAN_DIR", str(Path.home())),
        help="Directory to scan (default: $DUPLICATE_SCAN_DIR or $HOME).",
    )

    parser.add_argument(
        "--min-size-mib",
        type=float,
        default=None,
        help="Minimum file size to examine in MiB (default: $DUPLICATE_MIN_SIZE_MIB or 1).",
    )

    args = parser.parse_args()

    minimum_mib = args.min_size_mib

    if minimum_mib is None:
        try:
            minimum_mib = float(
                os.environ.get("DUPLICATE_MIN_SIZE_MIB", DEFAULT_MIN_SIZE_MIB)
            )
        except ValueError:
            parser.error("DUPLICATE_MIN_SIZE_MIB must be numeric.")

    if minimum_mib < 0:
        parser.error("Minimum file size cannot be negative.")

    minimum_size = int(minimum_mib * 1024 * 1024)

    scan_root = Path(args.scan_dir).expanduser()

    if not scan_root.is_dir():
        print(f"\nERROR: Scan directory does not exist: {scan_root}", file=sys.stderr)
        sys.exit(1)

    scan_root = scan_root.resolve()

    print("\nSYSMAINT - DUPLICATE FILE SCAN")
    print("=" * 60)
    print(f"Scan location: {scan_root}")
    print(f"Minimum file size: {format_bytes(minimum_size)}")
    print("Excluded: cache directories and user Trash")
    print("Operation: READ ONLY")
    print()

    print("[1/3] Discovering eligible files...")

    files_by_size, scanned_count, discovery_skips = discover_files(
        scan_root,
        minimum_size,
    )

    candidate_count = sum(
        len(files)
        for files in files_by_size.values()
        if len(files) > 1
    )

    print(f"Eligible files found: {scanned_count:,}")
    print(f"Files in same-size candidate groups: {candidate_count:,}")
    print(f"Files skipped due to access errors: {discovery_skips:,}")

    print("\n[2/3] Comparing SHA-256 hashes...")

    groups, candidates, hashed, hash_skips = identify_duplicates(
        files_by_size
    )

    print(f"Candidate files: {candidates:,}")
    print(f"Files hashed: {hashed:,}")
    print(f"Hashing errors: {hash_skips:,}")
    print(f"Duplicate groups confirmed: {len(groups):,}")

    print("\n[3/3] Generating reports...")

    text_report, csv_report, duplicate_files, recoverable = write_reports(
        groups
    )

    print("\n" + "=" * 60)
    print("DUPLICATE SCAN SUMMARY")
    print("=" * 60)
    print(f"Duplicate groups: {len(groups):,}")
    print(f"Files in duplicate groups: {duplicate_files:,}")
    print(f"Potentially recoverable space: {format_bytes(recoverable)}")
    print(f"Text report: {text_report}")
    print(f"CSV report:  {csv_report}")
    print("\nNo files were modified, moved, or deleted.")

    if discovery_skips or hash_skips:
        print(
            "\nWARNING: Some files could not be examined. "
            "The results may be incomplete."
        )


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nScan interrupted by user.", file=sys.stderr)
        sys.exit(130)
    except OSError as error:
        print(f"\nERROR: {error}", file=sys.stderr)
        sys.exit(1)
