#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Desktop Notification Engine
# File: lib/notify_engine.py
# Version: 0.7.0
# Builds concise notify-send payloads, diffs non-passing findings
# against the previous report of the same type, and degrades
# quietly on headless or D-Bus-less systems.
# ============================================================

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path

LIB_DIR = Path(__file__).resolve().parent
if str(LIB_DIR) not in sys.path:
    sys.path.insert(0, str(LIB_DIR))

import findings_engine as fe

NOTIFY_SEVERITIES = ("NOTICE", "WARN", "CRITICAL")

REPORT_LABELS = {
    "overview": "Overview",
    "health": "Health",
    "boot": "Boot",
    "network": "Network",
    "storage": "Storage",
    "hardware": "Hardware",
    "security": "Security",
    "packages": "Packages",
    "diagnostics": "Diagnostics",
    "maintenance": "Maintenance",
    "duplicates": "Duplicate Scan",
}


def default_root():
    return Path(
        os.environ.get(
            "KNOWNSTATE_ROOT",
            str(Path(__file__).resolve().parent.parent),
        )
    )


def default_state_dir():
    return Path(
        os.environ.get(
            "KNOWNSTATE_NOTIFY_STATE_DIR",
            str(default_root() / "snapshots/notifications"),
        )
    )


def default_catalog_path():
    return Path(
        os.environ.get(
            "KNOWNSTATE_CATALOG_FILE",
            str(default_root() / "config/diagnostic_catalog.json"),
        )
    )


def default_log_file():
    return Path(
        os.environ.get(
            "KNOWNSTATE_LOG_FILE",
            str(default_root() / "logs/knownstate.log"),
        )
    )


def log_info(message):
    path = default_log_file()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(
                f"[{datetime.now():%Y-%m-%d %H:%M:%S}] [INFO] {message}\n"
            )
    except OSError:
        pass


def format_bytes(value):
    units = ["B", "KiB", "MiB", "GiB", "TiB"]
    amount = float(value)

    for unit in units:
        if amount < 1024 or unit == units[-1]:
            return f"{amount:.2f} {unit}"
        amount /= 1024

    return f"{amount:.2f} TiB"


# ------------------------------------------------------------
# State and diffing
# ------------------------------------------------------------

def state_file(state_dir, report_type):
    return Path(state_dir) / f"{report_type}.json"


def finding_signature(finding):
    context = ";".join(
        f"{key}={finding.context[key]}" for key in sorted(finding.context)
    )
    return "|".join(
        (
            finding.module,
            finding.finding_id,
            context,
            finding.severity,
        )
    )


def load_signatures(path):
    if not path.is_file():
        return set()

    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        log_info(f"notification state unreadable at {path}; starting a new baseline")
        return set()

    signatures = data.get("signatures", [])
    if not isinstance(signatures, list):
        return set()

    return {str(item) for item in signatures}


def save_signatures(path, report_type, signatures):
    payload = {
        "version": 1,
        "type": report_type,
        "updated": datetime.now().isoformat(timespec="seconds"),
        "signatures": sorted(signatures),
    }

    temporary = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor, temporary = tempfile.mkstemp(
            prefix=f".{path.name}.",
            suffix=".tmp",
            dir=str(path.parent),
        )
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2)
            handle.write("\n")
        os.replace(temporary, path)
        temporary = None
    except OSError as exc:
        log_info(f"unable to save notification state at {path}: {exc}")
    finally:
        if temporary:
            try:
                os.unlink(temporary)
            except OSError:
                pass


# ------------------------------------------------------------
# Payload
# ------------------------------------------------------------

def short_status(status):
    if status.startswith("CRITICAL"):
        return "CRITICAL"
    if status.startswith("REVIEW"):
        return "REVIEW"
    return "HEALTHY"


def notification_urgency(counts):
    if counts.get("CRITICAL", 0) > 0:
        return "critical"
    if counts.get("WARN", 0) > 0:
        return "normal"
    return "low"


def build_report_payload(
    report_type,
    counts,
    status,
    new_findings,
    report_path,
    first_run,
):
    label = REPORT_LABELS.get(report_type, report_type.title())
    title = f"Knownstate {label} — {short_status(status)}"

    lines = [
        f"Status: {status}",
        (
            f"Pass {counts['PASS']} · Info {counts['INFO']} · "
            f"Notice {counts['NOTICE']} · WARN {counts['WARN']} · "
            f"Critical {counts['CRITICAL']} · Actionable {counts['ACTIONABLE']}"
        ),
    ]

    if first_run:
        lines.append("First report — baseline established.")

    if new_findings:
        lines.append(f"New concerns ({len(new_findings)}):")
        for finding in new_findings[:5]:
            lines.append(
                f"  [{finding.severity}] ({finding.module}) {finding.message}"
            )
        if len(new_findings) > 5:
            lines.append(f"  …and {len(new_findings) - 5} more.")
    else:
        lines.append("No new concerns.")

    lines.append(f"Report: {report_path}")
    return title, "\n".join(lines), notification_urgency(counts)


def deliver_notification(
    title,
    body,
    urgency,
    notify_send="notify-send",
    dry_run=False,
):
    if dry_run:
        print(f"TITLE={title}")
        print(f"URGENCY={urgency}")
        print(f"BODY={body}")
        return 0

    binary = notify_send or "notify-send"
    resolved = shutil.which(binary)
    if not resolved:
        log_info(f"desktop notification skipped: '{binary}' is unavailable")
        return 0

    if not any(
        os.environ.get(name)
        for name in ("DBUS_SESSION_BUS_ADDRESS", "DISPLAY", "WAYLAND_DISPLAY")
    ):
        log_info("desktop notification skipped: no graphical/D-Bus session")
        return 0

    try:
        result = subprocess.run(
            [
                resolved,
                "-a",
                "Knownstate",
                "-u",
                urgency,
                "-t",
                "8000",
                title,
                body,
            ],
            capture_output=True,
            text=True,
            check=False,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        log_info(f"desktop notification failed: {exc}")
        return 0

    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        log_info(
            "desktop notification failed"
            + (f": {detail}" if detail else f" (exit {result.returncode})")
        )

    return 0


# ------------------------------------------------------------
# Findings reports
# ------------------------------------------------------------

def notify_report(
    report_type,
    findings_path,
    report_path,
    catalog_path=None,
    state_dir=None,
    deliver=False,
    notify_send="notify-send",
    dry_run=False,
):
    findings_file = Path(findings_path)
    if not findings_file.is_file():
        return 0

    state_path = state_file(
        state_dir or default_state_dir(),
        report_type,
    )
    first_run = not state_path.is_file()

    catalog = fe.load_catalog(Path(catalog_path or default_catalog_path()))
    findings = fe.load_findings(findings_file)
    counts = fe.compute_counts(findings, catalog)
    status = fe.determine_overall_status(counts)

    concerns = sorted(
        [
            finding
            for finding in findings
            if finding.severity in NOTIFY_SEVERITIES
        ],
        key=lambda finding: (
            -finding.rank,
            finding.module,
            finding.finding_id,
            finding.message,
        ),
    )

    previous = load_signatures(state_path)
    current_signatures = {finding_signature(finding) for finding in concerns}
    new_findings = [
        finding
        for finding in concerns
        if finding_signature(finding) not in previous
    ]

    save_signatures(state_path, report_type, current_signatures)

    if not deliver:
        return 0

    title, body, urgency = build_report_payload(
        report_type,
        counts,
        status,
        new_findings,
        report_path,
        first_run,
    )
    return deliver_notification(
        title,
        body,
        urgency,
        notify_send=notify_send,
        dry_run=dry_run,
    )


# ------------------------------------------------------------
# Duplicate reports
# ------------------------------------------------------------

def notify_duplicates(
    groups,
    report_path,
    total_files=0,
    recoverable_bytes=0,
    state_dir=None,
    deliver=False,
    notify_send="notify-send",
    dry_run=False,
):
    signatures = sorted(
        f"{group['sha256']}:{group['size']}" for group in groups
    )
    state_path = state_file(
        state_dir or default_state_dir(),
        "duplicates",
    )
    first_run = not state_path.is_file()
    previous = load_signatures(state_path)
    new_groups = [
        signature for signature in signatures if signature not in previous
    ]

    save_signatures(state_path, "duplicates", set(signatures))

    if not deliver:
        return 0

    groups_count = len(groups)
    status = "REVIEW" if groups_count else "HEALTHY"
    title = f"Knownstate Duplicate Scan — {status}"

    lines = [
        f"Status: {status}",
        (
            f"Groups {groups_count} · Files {total_files} · "
            f"Recoverable {format_bytes(recoverable_bytes)}"
        ),
    ]

    if first_run:
        lines.append("First report — baseline established.")

    if new_groups:
        lines.append(f"New duplicate groups: {len(new_groups)}")
    else:
        lines.append("No new duplicate groups.")

    lines.append(f"Report: {report_path}")

    return deliver_notification(
        title,
        "\n".join(lines),
        "normal" if new_groups else "low",
        notify_send=notify_send,
        dry_run=dry_run,
    )


# ------------------------------------------------------------
# CLI
# ------------------------------------------------------------

def build_parser():
    parser = argparse.ArgumentParser(
        description="Build and optionally send Knownstate desktop notifications."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    report_parser = subparsers.add_parser(
        "report", help="Notify from a findings report."
    )
    report_parser.add_argument("--type", required=True)
    report_parser.add_argument("--findings", required=True)
    report_parser.add_argument("--report", required=True)
    report_parser.add_argument(
        "--catalog",
        default=str(default_catalog_path()),
    )
    report_parser.add_argument(
        "--state-dir",
        default=str(default_state_dir()),
    )
    report_parser.add_argument(
        "--deliver",
        choices=("no", "yes"),
        default="no",
    )
    report_parser.add_argument("--notify-send", default="notify-send")
    report_parser.add_argument("--dry-run", action="store_true")

    duplicate_parser = subparsers.add_parser(
        "duplicates", help="Notify from a duplicate-scan summary."
    )
    duplicate_parser.add_argument("--report", required=True)
    duplicate_parser.add_argument("--groups", type=int, default=0)
    duplicate_parser.add_argument("--files", type=int, default=0)
    duplicate_parser.add_argument("--recoverable", type=int, default=0)
    duplicate_parser.add_argument(
        "--signature",
        action="append",
        default=[],
        help="Group signature (sha256:size); repeat for each group.",
    )
    duplicate_parser.add_argument(
        "--state-dir",
        default=str(default_state_dir()),
    )
    duplicate_parser.add_argument(
        "--deliver",
        choices=("no", "yes"),
        default="no",
    )
    duplicate_parser.add_argument("--notify-send", default="notify-send")
    duplicate_parser.add_argument("--dry-run", action="store_true")

    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()

    if args.command == "report":
        return notify_report(
            args.type,
            args.findings,
            args.report,
            catalog_path=args.catalog,
            state_dir=args.state_dir,
            deliver=args.deliver == "yes",
            notify_send=args.notify_send,
            dry_run=args.dry_run,
        )

    groups = [
        {
            "sha256": signature.split(":", 1)[0],
            "size": int(signature.split(":", 1)[1])
            if ":" in signature
            else 0,
        }
        for signature in args.signature
    ]

    return notify_duplicates(
        groups,
        args.report,
        total_files=args.files,
        recoverable_bytes=args.recoverable,
        state_dir=args.state_dir,
        deliver=args.deliver == "yes",
        notify_send=args.notify_send,
        dry_run=args.dry_run,
    )


if __name__ == "__main__":
    sys.exit(main())
