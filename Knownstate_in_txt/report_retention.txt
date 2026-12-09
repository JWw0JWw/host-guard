#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Report Retention Engine
# File: lib/report_retention.py
# Version: 0.8.0
# Selects and prunes timestamped reports by age and per-type
# count. Paired .txt/.csv files are always handled together.
# ============================================================

import argparse
import os
import re
import sys
import time
from pathlib import Path

REPORT_TYPES = (
    "overview",
    "health",
    "boot",
    "network",
    "storage",
    "security",
    "packages",
    "hardware",
    "diagnostics",
    "maintenance",
    "duplicates",
)

DEFAULT_MAX = {
    "overview": 12,
    "health": 30,
    "boot": 30,
    "network": 30,
    "storage": 12,
    "security": 30,
    "packages": 12,
    "hardware": 12,
    "diagnostics": 12,
    "maintenance": 30,
    "duplicates": 6,
}

DEFAULT_RETENTION_DAYS = 30

NAME_PATTERN = re.compile(
    r"^(?P<type>[a-z]+)_(?P<stamp>\d{8}_\d{6}(?:_\d{1,9})?)\.(?P<ext>txt|csv)$"
)
SETTINGS_PATTERN = re.compile(
    r"^(?P<key>REPORT_RETENTION_DAYS|MAX_REPORTS_[A-Z]+)\s*=\s*(?P<value>.*)$"
)


# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

def default_root():
    return Path(
        os.environ.get(
            "KNOWNSTATE_ROOT",
            str(Path(__file__).resolve().parent.parent),
        )
    )


def default_reports_dir():
    return Path(
        os.environ.get(
            "KNOWNSTATE_REPORTS_DIR",
            str(default_root() / "reports"),
        )
    )


def default_settings_path():
    return Path(
        os.environ.get(
            "KNOWNSTATE_SETTINGS_FILE",
            str(default_root() / "config/settings.conf"),
        )
    )


def load_settings(settings_path):
    """Read numeric retention keys, then host overrides in local.conf."""

    values = {}
    warnings = []

    base = Path(settings_path)
    candidates = [base]
    local = base.with_name("local.conf")
    if local != base:
        candidates.append(local)

    for path in candidates:
        if not path.is_file():
            continue

        try:
            lines = path.read_text(encoding="utf-8").splitlines()
        except OSError as exc:
            warnings.append(f"cannot read settings file {path}: {exc}")
            continue

        for raw_line in lines:
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue

            match = SETTINGS_PATTERN.match(line)
            if not match:
                continue

            key = match.group("key")
            value = match.group("value").strip().strip('"').strip("'")

            # Empty values intentionally fall back to the built-in default.
            if not value:
                continue

            if value.isdigit():
                values[key] = int(value)
            else:
                warnings.append(
                    f"ignoring non-numeric {key} value in {path}; using the built-in default"
                )

    return values, warnings


def resolve_days(cli_days, settings_values):
    if cli_days is not None:
        return cli_days
    return settings_values.get("REPORT_RETENTION_DAYS", DEFAULT_RETENTION_DAYS)


def resolve_max(report_type, settings_values, max_overrides):
    if report_type in max_overrides:
        return max_overrides[report_type]

    key = f"MAX_REPORTS_{report_type.upper()}"
    if key in settings_values:
        return settings_values[key]

    return DEFAULT_MAX[report_type]


# ------------------------------------------------------------
# Report discovery
# ------------------------------------------------------------

def stamp_sort_key(stamp):
    """Return a deterministic key for YYYYMMDD_HHMMSS[_subsecond]."""

    parts = stamp.split("_")
    base = "_".join(parts[:2])
    subsecond = int(parts[2]) if len(parts) > 2 else 0
    return base, subsecond


def scan_reports(reports_dir, report_types):
    directory = Path(reports_dir)
    stems = {}

    if not directory.is_dir():
        return stems

    for path in directory.iterdir():
        if not path.is_file():
            continue

        match = NAME_PATTERN.match(path.name)
        if not match:
            continue

        report_type = match.group("type")
        if report_type not in report_types:
            continue

        stem = f"{report_type}_{match.group('stamp')}"
        stems.setdefault((report_type, stem), []).append(path)

    for paths in stems.values():
        paths.sort(key=lambda item: item.name)

    return stems


def stem_mtime(paths):
    mtimes = []
    for path in paths:
        try:
            mtimes.append(path.stat().st_mtime)
        except OSError:
            continue
    return min(mtimes) if mtimes else 0.0


def stem_is_old(paths, cutoff):
    """A stem is age-eligible only when every file in it is old."""

    for path in paths:
        try:
            if path.stat().st_mtime >= cutoff:
                return False
        except OSError:
            return False
    return True


def collect_eligible(
    reports_dir,
    report_types,
    days,
    max_overrides,
    settings_values,
):
    """Return eligible paths for the requested report types."""

    stems = scan_reports(reports_dir, report_types)
    eligible = set()

    if days == 0:
        # Zero-day retention keeps everything written today. Using the start
        # of the day (instead of the current instant) keeps automatic pruning
        # from deleting the report that was just saved.
        now = time.localtime()
        cutoff = time.mktime(
            (now.tm_year, now.tm_mon, now.tm_mday, 0, 0, 0, 0, 0, -1)
        )
    else:
        cutoff = time.time() - (days * 86400)

    for report_type in report_types:
        type_stems = [
            (stem, paths)
            for (stem_type, stem), paths in stems.items()
            if stem_type == report_type
        ]

        if days >= 0:
            for _stem, paths in type_stems:
                if stem_is_old(paths, cutoff):
                    eligible.update(paths)

        cap = resolve_max(report_type, settings_values, max_overrides)
        if cap <= 0 or len(type_stems) <= cap:
            continue

        ordered = sorted(
            type_stems,
            key=lambda entry: (
                stamp_sort_key(entry[0]),
                stem_mtime(entry[1]),
            ),
        )
        for _stem, paths in ordered[: len(ordered) - cap]:
            eligible.update(paths)

    return sorted(eligible, key=lambda item: item.name)


# ------------------------------------------------------------
# Deletion
# ------------------------------------------------------------

def remove_files(paths, dry_run=False, quiet=False):
    removed = 0
    failed = 0

    for path in paths:
        if dry_run:
            if not quiet:
                print(f"would-remove {path}")
            removed += 1
            continue

        try:
            path.unlink()
        except FileNotFoundError:
            # Another run already pruned it; this is still a success.
            continue
        except OSError as exc:
            print(f"error: unable to remove {path}: {exc}", file=sys.stderr)
            failed += 1
            continue

        if not quiet:
            print(f"removed {path}")
        removed += 1

    if not quiet:
        if dry_run:
            print(f"Would remove {removed} report file(s)")
        else:
            print(f"Removed {removed} report file(s)")

    return removed, failed


def prune_type(
    reports_dir,
    report_type,
    settings_path=None,
    days=None,
    max_override=None,
    dry_run=False,
    quiet=False,
):
    """Best-effort pruning entry point used by report writers."""

    settings_values, _warnings = load_settings(
        settings_path or default_settings_path()
    )
    overrides = {}
    if max_override is not None:
        overrides[report_type] = max_override

    effective_days = resolve_days(days, settings_values)
    paths = collect_eligible(
        reports_dir,
        (report_type,),
        effective_days,
        overrides,
        settings_values,
    )
    return remove_files(paths, dry_run=dry_run, quiet=quiet)


# ------------------------------------------------------------
# CLI
# ------------------------------------------------------------

def add_common_arguments(parser):
    parser.add_argument(
        "--reports-dir",
        default=str(default_reports_dir()),
        help="Directory containing timestamped reports.",
    )
    parser.add_argument(
        "--settings",
        default=str(default_settings_path()),
        help="Path to config/settings.conf.",
    )
    parser.add_argument(
        "--days",
        type=int,
        default=None,
        help="Age retention in days (overrides REPORT_RETENTION_DAYS).",
    )
    parser.add_argument(
        "--max",
        action="append",
        default=[],
        metavar="TYPE=N",
        help="Per-type count override; repeat for multiple types.",
    )


def parse_max_overrides(raw_values):
    overrides = {}

    for raw_value in raw_values:
        report_type, separator, raw_count = raw_value.partition("=")
        if not separator or report_type not in REPORT_TYPES:
            raise argparse.ArgumentTypeError(
                f"invalid --max value '{raw_value}' (expected TYPE=N)"
            )
        if not raw_count.isdigit():
            raise argparse.ArgumentTypeError(
                f"invalid count in --max value '{raw_value}'"
            )
        overrides[report_type] = int(raw_count)

    return overrides


def build_parser():
    parser = argparse.ArgumentParser(
        description="Select or prune Knownstate reports by age and per-type count."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    select_parser = subparsers.add_parser(
        "select", help="Print report files eligible for retention."
    )
    add_common_arguments(select_parser)
    select_group = select_parser.add_mutually_exclusive_group(required=True)
    select_group.add_argument("--type", choices=REPORT_TYPES)
    select_group.add_argument("--all", action="store_true")

    count_parser = subparsers.add_parser(
        "count", help="Print the number of eligible report files."
    )
    add_common_arguments(count_parser)
    count_group = count_parser.add_mutually_exclusive_group(required=True)
    count_group.add_argument("--type", choices=REPORT_TYPES)
    count_group.add_argument("--all", action="store_true")

    prune_parser = subparsers.add_parser(
        "prune", help="Delete eligible reports for one type or all types."
    )
    add_common_arguments(prune_parser)
    prune_group = prune_parser.add_mutually_exclusive_group(required=True)
    prune_group.add_argument("--type", choices=REPORT_TYPES)
    prune_group.add_argument("--all", action="store_true")
    prune_parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print what would be removed without deleting anything.",
    )

    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()

    if args.days is not None and args.days < 0:
        parser.error("--days must be zero or positive")

    try:
        max_overrides = parse_max_overrides(args.max)
    except argparse.ArgumentTypeError as exc:
        parser.error(str(exc))

    settings_values, warnings = load_settings(args.settings)
    for warning in warnings:
        print(f"warning: {warning}", file=sys.stderr)

    if args.all:
        report_types = REPORT_TYPES
    else:
        report_types = (args.type,)

    days = resolve_days(args.days, settings_values)
    eligible = collect_eligible(
        args.reports_dir,
        report_types,
        days,
        max_overrides,
        settings_values,
    )

    if args.command == "select":
        for path in eligible:
            print(path)
        return 0

    if args.command == "count":
        print(len(eligible))
        return 0

    _removed, failed = remove_files(eligible, dry_run=args.dry_run)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
