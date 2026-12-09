#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Duplicate File Scanner
# File: modules/storage/duplicate_scan.py
# Version: 0.8.0
#
# Duplicate detection using file size and SHA-256, classified into
# cleanup tiers. Scanning stays read-only; --clean adds an explicit,
# per-group interactive review that always keeps one verified copy.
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

KNOWNSTATE_ROOT = Path(
    os.environ.get("KNOWNSTATE_ROOT") or Path(__file__).resolve().parents[2]
)
REPORT_DIR = Path(
    os.environ.get("KNOWNSTATE_REPORTS_DIR", str(KNOWNSTATE_ROOT / "reports"))
)
SETTINGS_PATH = Path(
    os.environ.get(
        "KNOWNSTATE_SETTINGS_FILE",
        str(KNOWNSTATE_ROOT / "config/settings.conf"),
    )
)

LIB_DIR = KNOWNSTATE_ROOT / "lib"
if str(LIB_DIR) not in sys.path:
    sys.path.insert(0, str(LIB_DIR))

try:
    import report_retention
except ImportError:
    report_retention = None

try:
    import notify_engine
except ImportError:
    notify_engine = None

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

TIER_LABELS = {
    1: "same folder or download copy",
    2: "cross-directory duplicate",
    3: "hidden or system path",
}

TIER1_DIR_NAMES = {"downloads", "download", "staging"}


# ------------------------------------------------------------
# Cleanup tier classification
# ------------------------------------------------------------

def is_hidden(path):
    """Return True when the file or one of its parents is hidden."""

    for part in path.parts:
        if part.startswith(".") and part not in {".", ".."}:
            return True

    return False


def in_download_folder(path):
    """Return True when a parent is a Downloads or staging folder."""

    return any(
        parent.name.casefold() in TIER1_DIR_NAMES
        for parent in path.parents
    )


def classify_tier(paths):
    """Classify a duplicate group into cleanup tiers 1, 2, or 3."""

    # Hidden and system paths are the most sensitive: extra caution.
    if any(is_hidden(path) for path in paths):
        return 3

    # Same filename, same folder, or Download/staging copies.
    names = {path.name for path in paths}
    parents = {path.parent for path in paths}

    if len(names) == 1 or len(parents) == 1:
        return 1

    if any(in_download_folder(path) for path in paths):
        return 1

    return 2


def deletion_plan(paths):
    """Choose one verified keeper and the copies that may be deleted.

    The returned deletions never include the keeper, so a reviewed group
    always keeps at least one verified copy. Fewer than two files means
    there is nothing to delete.
    """

    if len(paths) < 2:
        return None, []

    keeper = paths[0]

    return keeper, [path for path in paths[1:] if path != keeper]


# ------------------------------------------------------------
# File discovery
# ------------------------------------------------------------

def is_excluded_relative(path, root):
    """Return True when path is one of the excluded relative locations."""

    try:
        return path.relative_to(root) in EXCLUDED_RELATIVE_PATHS
    except ValueError:
        return False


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

        # Prevent scanning excluded directories. A path outside the scan
        # root (bind mounts, resolved-root mismatches) is treated as
        # excluded instead of aborting the walk.
        kept_directories = []
        for name in directories:
            candidate = current_path / name
            if name in EXCLUDED_DIR_NAMES or candidate.is_symlink():
                continue
            if is_excluded_relative(candidate, root):
                continue
            kept_directories.append(name)
        directories[:] = kept_directories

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
                ordered_files = sorted(
                    matching_files,
                    key=lambda path: str(path).casefold(),
                )
                duplicate_groups.append({
                    "size": size,
                    "sha256": file_hash,
                    "tier": classify_tier(ordered_files),
                    "files": ordered_files,
                })

    return duplicate_groups, candidate_count, hashed_count, skipped_count


# ------------------------------------------------------------
# Report generation
# ------------------------------------------------------------

def write_reports(duplicate_groups):
    """Write human-readable and CSV reports."""

    REPORT_DIR.mkdir(parents=True, exist_ok=True)

    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")

    text_report = REPORT_DIR / f"duplicates_{timestamp}.txt"
    csv_report = REPORT_DIR / f"duplicates_{timestamp}.csv"

    total_duplicate_files = 0
    recoverable_bytes = 0
    tier_groups = defaultdict(int)
    tier_bytes = defaultdict(int)

    for group in duplicate_groups:
        file_count = len(group["files"])
        total_duplicate_files += file_count
        group_recoverable = group["size"] * (file_count - 1)
        recoverable_bytes += group_recoverable
        tier_groups[group["tier"]] += 1
        tier_bytes[group["tier"]] += group_recoverable

    # Human-readable report.
    with text_report.open("w", encoding="utf-8") as report:
        report.write("KNOWNSTATE - DUPLICATE FILE REPORT\n")
        report.write("=" * 60 + "\n")
        report.write(f"Generated: {datetime.now().isoformat(timespec='seconds')}\n")
        report.write(f"Duplicate groups: {len(duplicate_groups)}\n")
        report.write(f"Files in duplicate groups: {total_duplicate_files}\n")
        report.write(
            f"Potentially recoverable space: "
            f"{format_bytes(recoverable_bytes)}\n"
        )

        for tier in sorted(TIER_LABELS):
            report.write(
                f"Tier {tier} ({TIER_LABELS[tier]}): "
                f"{tier_groups[tier]} groups, "
                f"{format_bytes(tier_bytes[tier])} recoverable\n"
            )

        report.write("\n")

        if not duplicate_groups:
            report.write("No duplicate files were found.\n")

        for number, group in enumerate(duplicate_groups, start=1):
            report.write("-" * 60 + "\n")
            report.write(f"GROUP {number}\n")
            report.write(
                f"Tier: {group['tier']} ({TIER_LABELS[group['tier']]})\n"
            )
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
            "Tier",
            "File Path",
        ])

        for number, group in enumerate(duplicate_groups, start=1):
            for filepath in group["files"]:
                writer.writerow([
                    number,
                    group["size"],
                    group["sha256"],
                    group["tier"],
                    str(filepath),
                ])

    return text_report, csv_report, total_duplicate_files, recoverable_bytes


# ------------------------------------------------------------
# Interactive Level 2 cleanup review
# ------------------------------------------------------------

def review_duplicates(duplicate_groups):
    """Delete confirmed duplicate copies while keeping one verified copy.

    Every group previews its keeper and candidates, needs an explicit
    'y' answer, re-verifies the content hashes, and never removes the
    last verified copy of a group.

    Returns 0 when the review finished and 1 when it needs a terminal.
    """

    if not sys.stdin.isatty():
        print(
            "\nERROR: --clean requires an interactive terminal so every "
            "deletion is explicitly confirmed.",
            file=sys.stderr,
        )
        print("No files were deleted.", file=sys.stderr)
        return 1

    deleted_count = 0
    reclaimed_bytes = 0

    print("\n" + "=" * 60)
    print("INTERACTIVE DUPLICATE REVIEW (LEVEL 2)")
    print("=" * 60)
    print("One verified copy is always preserved in every group.")
    print("No file is deleted without an explicit 'y' confirmation.")

    for number, group in enumerate(duplicate_groups, start=1):
        keeper, deletions = deletion_plan(group["files"])

        if keeper is None or not deletions:
            continue

        print("\n" + "-" * 60)
        print(
            f"GROUP {number}/{len(duplicate_groups)} - "
            f"Tier {group['tier']} ({TIER_LABELS[group['tier']]})"
        )
        print(f"File size: {format_bytes(group['size'])}")
        print(f"SHA-256: {group['sha256']}")
        print(f"Preserve: {keeper}")

        for filepath in deletions:
            print(f"Delete:   {filepath}")

        print(
            f"Delete {len(deletions)} cop(y/ies) and keep {keeper}? [y/N]: ",
            end="",
        )

        try:
            answer = sys.stdin.readline().strip().casefold()
        except KeyboardInterrupt:
            print("\nReview interrupted; stopping.")
            break

        if answer not in {"y", "yes"}:
            print("Skipped.")
            continue

        if not keeper.is_file():
            print(
                f"Skipped: the preserved copy disappeared: {keeper}",
                file=sys.stderr,
            )
            continue

        try:
            if calculate_sha256(keeper) != group["sha256"]:
                print(
                    f"Skipped: the preserved copy changed: {keeper}",
                    file=sys.stderr,
                )
                continue

        except (PermissionError, OSError) as read_error:
            print(
                f"Skipped: the preserved copy is unreadable: {read_error}",
                file=sys.stderr,
            )
            continue

        for filepath in deletions:
            # Never delete the last verified copy of a group.
            if not keeper.is_file():
                print(
                    "Stopping: the preserved copy is missing.",
                    file=sys.stderr,
                )
                break

            try:
                if (
                    not filepath.is_file()
                    or filepath.stat().st_size != group["size"]
                    or calculate_sha256(filepath) != group["sha256"]
                ):
                    print(f"Skipped: copy changed since the scan: {filepath}")
                    continue

                filepath.unlink()
                deleted_count += 1
                reclaimed_bytes += group["size"]
                print(f"Deleted: {filepath}")

            except (PermissionError, OSError) as delete_error:
                print(
                    f"Failed to delete {filepath}: {delete_error}",
                    file=sys.stderr,
                )

    print("\n" + "=" * 60)
    print(f"Deleted files: {deleted_count}")
    print(f"Reclaimed space: {format_bytes(reclaimed_bytes)}")
    print("At least one verified copy of every reviewed group was kept.")

    return 0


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
        description="Read-only duplicate file detection for Knownstate."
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

    parser.add_argument(
        "--clean",
        "--review",
        action="store_true",
        dest="clean",
        help=(
            "Interactively review duplicate groups and delete confirmed "
            "copies, always preserving one verified copy per group."
        ),
    )

    parser.add_argument(
        "--full",
        action="store_true",
        help="Stream the complete terminal output, including scan phases.",
    )

    parser.add_argument(
        "--quiet",
        action="store_true",
        help="Print only totals and the report paths.",
    )

    parser.add_argument(
        "--progress",
        action="store_true",
        help="Show the discovery/hash/report phase lines (folded by default).",
    )

    parser.add_argument(
        "--notify",
        action="store_true",
        help="Send a desktop notification after the report (requires a GUI/D-Bus session).",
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

    if args.full:
        print("\nKNOWNSTATE - DUPLICATE FILE SCAN")
        print("=" * 60)
        print(f"Scan location: {scan_root}")
        print(f"Minimum file size: {format_bytes(minimum_size)}")
        print("Excluded: cache directories and user Trash")
        if args.clean:
            print("Operation: READ ONLY SCAN + CONFIRMED CLEANUP REVIEW")
        else:
            print("Operation: READ ONLY")
        print()
    elif args.quiet:
        # Quiet prints only the totals and report paths below.
        pass
    else:
        print("\nKNOWNSTATE - DUPLICATE FILE SCAN (read only)")
        print(
            f"Location: {scan_root} · Minimum: {format_bytes(minimum_size)} "
            "· Excluded: caches, Trash"
        )
        if args.clean:
            print("Operation: READ ONLY SCAN + CONFIRMED CLEANUP REVIEW")
        else:
            print("Operation: READ ONLY")
        print("Scanning…")

    if args.full or args.progress:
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

    if args.full:
        print(f"Eligible files found: {scanned_count:,}")
        print(f"Files in same-size candidate groups: {candidate_count:,}")
        print(f"Files skipped due to access errors: {discovery_skips:,}")

    if args.full or args.progress:
        print("\n[2/3] Comparing SHA-256 hashes...")

    groups, candidates, hashed, hash_skips = identify_duplicates(
        files_by_size
    )

    if args.full:
        print(f"Candidate files: {candidates:,}")
        print(f"Files hashed: {hashed:,}")
        print(f"Hashing errors: {hash_skips:,}")
        print(f"Duplicate groups confirmed: {len(groups):,}")

    if args.full or args.progress:
        print("\n[3/3] Generating reports...")

    text_report, csv_report, duplicate_files, recoverable = write_reports(
        groups
    )

    if report_retention is not None:
        try:
            report_retention.prune_type(
                REPORT_DIR,
                "duplicates",
                settings_path=SETTINGS_PATH,
                quiet=True,
            )
        except Exception as exc:
            print(
                f"[INFO] Automatic report retention skipped: {exc}",
                file=sys.stderr,
            )

    if notify_engine is not None:
        try:
            notify_engine.notify_duplicates(
                groups,
                text_report,
                total_files=duplicate_files,
                recoverable_bytes=recoverable,
                deliver=(
                    args.notify
                    or os.environ.get("KNOWNSTATE_TIMER_NOTIFY") == "1"
                ),
                notify_send=os.environ.get(
                    "KNOWNSTATE_NOTIFY_SEND", "notify-send"
                ),
                dry_run=os.environ.get("KNOWNSTATE_NOTIFY_DRY_RUN") == "1",
            )
        except Exception as exc:
            print(
                f"[INFO] Desktop notification skipped: {exc}",
                file=sys.stderr,
            )

    if args.quiet:
        print(f"Duplicate groups: {len(groups):,}")
        print(f"Files in duplicate groups: {duplicate_files:,}")
        print(f"Potentially recoverable space: {format_bytes(recoverable)}")
        print(f"Text report: {text_report}")
        print(f"CSV report:  {csv_report}")
    else:
        print("\n" + "=" * 60)
        print("DUPLICATE SCAN SUMMARY")
        print("=" * 60)
        print(f"Duplicate groups: {len(groups):,}")
        print(f"Files in duplicate groups: {duplicate_files:,}")
        print(f"Potentially recoverable space: {format_bytes(recoverable)}")

        for tier in sorted(TIER_LABELS):
            tier_group_count = sum(
                1 for group in groups if group["tier"] == tier
            )
            print(
                f"Tier {tier} groups ({TIER_LABELS[tier]}): "
                f"{tier_group_count:,}"
            )

        print(f"Text report: {text_report}")
        print(f"CSV report:  {csv_report}")

        if not args.clean:
            print("\nNo files were modified, moved, or deleted.")

    if discovery_skips or hash_skips:
        print(
            "\nWARNING: Some files could not be examined. "
            "The results may be incomplete."
        )

    if args.clean:
        if not groups:
            print("\nNo duplicate groups to review.")
            return

        sys.exit(review_duplicates(groups))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nScan interrupted by user.", file=sys.stderr)
        sys.exit(130)
    except OSError as error:
        print(f"\nERROR: {error}", file=sys.stderr)
        sys.exit(1)
