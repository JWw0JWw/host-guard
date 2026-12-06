#!/usr/bin/env python3

# ============================================================
# SYSMAINT - Report Timer Engine
# File: lib/timer_engine.py
# Version: 0.7.0
# Validates report intervals and renders unprivileged systemd
# user units for scheduled reports. Writes to stdout only.
# ============================================================

import shutil
import subprocess
import sys
from pathlib import Path

REPORTS = (
    "overview",
    "health",
    "boot",
    "network",
    "storage",
    "security",
    "packages",
    "maintenance",
    "hardware",
    "duplicates",
)

# Every scheduled command prints the compact digest and saves the
# full report under reports/, exactly like a manual run.
REPORT_COMMANDS = {
    "overview": "overview --quiet",
    "health": "health --quiet",
    "boot": "boot --quiet",
    "network": "network --quiet",
    "storage": "storage --quiet",
    "security": "security --quiet",
    "packages": "packages --quiet",
    "maintenance": "maintenance audit --quiet",
    "hardware": "hardware --quiet",
    "duplicates": "duplicates --quiet",
}

DEFAULT_INTERVALS = {
    "overview": "weekly",
    "health": "daily",
    "boot": "daily",
    "network": "daily",
    "storage": "weekly",
    "security": "daily",
    "packages": "weekly",
    "maintenance": "daily",
    "hardware": "weekly",
    "duplicates": "monthly",
}

FRIENDLY_CALENDARS = {
    "hourly": "*-*-* *:00:00",
    "daily": "*-*-* 06:00:00",
    "weekly": "Mon *-*-* 06:00:00",
    "monthly": "*-*-01 06:00:00",
}

DEFAULT_INSTALL_DIR = "SystemMaintenance"


class IntervalError(ValueError):
    """Raised when a report or interval value is not supported."""


def validate_report(report: str) -> str:
    if report not in REPORT_COMMANDS:
        raise IntervalError(f"Unknown report type: {report}")
    return report


def normalize_interval(value: str) -> str:
    text = value.strip()
    if text.startswith("OnCalendar="):
        text = text[len("OnCalendar=") :].strip()

    if not text:
        raise IntervalError("Report interval is empty")

    friendly = FRIENDLY_CALENDARS.get(text.lower())
    if friendly:
        return friendly

    if "*" not in text or "\n" in text:
        raise IntervalError(
            "Use hourly, daily, weekly, monthly, or a systemd OnCalendar expression"
        )

    # Read-only validation when systemd is present; the shape check above
    # keeps custom expressions usable on minimal hosts.
    analyzer = shutil.which("systemd-analyze")
    if analyzer:
        try:
            result = subprocess.run(
                [analyzer, "calendar", text],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            result = None
        if result is not None and result.returncode != 0:
            raise IntervalError(f"Invalid systemd calendar expression: {text}")

    return text


def render_service(report: str, root: str, home: str) -> str:
    default_root = Path(home) / DEFAULT_INSTALL_DIR
    if Path(root) == default_root:
        executable = '"%h/SystemMaintenance/sysmaint"'
    else:
        executable = f'"{Path(root) / "sysmaint"}"'

    return "\n".join(
        [
            "[Unit]",
            f"Description=Sysmaint scheduled {report} report",
            "",
            "[Service]",
            "Type=oneshot",
            "Nice=10",
            f"ExecStart={executable} {REPORT_COMMANDS[report]}",
            "",
        ]
    )


def render_timer(report: str, oncalendar: str) -> str:
    return "\n".join(
        [
            "[Unit]",
            f"Description=Sysmaint scheduled {report} report timer",
            "",
            "[Timer]",
            f"OnCalendar={oncalendar}",
            "Persistent=true",
            f"Unit=sysmaint-report-{report}.service",
            "",
            "[Install]",
            "WantedBy=timers.target",
            "",
        ]
    )


def usage() -> int:
    print(
        "Usage: timer_engine.py (default-interval REPORT | to-oncalendar VALUE | "
        "render-service REPORT ROOT HOME | render-timer REPORT ONCALENDAR)",
        file=sys.stderr,
    )
    return 2


def main() -> int:
    args = sys.argv[1:]
    if not args:
        return usage()

    command = args.pop(0)

    try:
        if command == "default-interval":
            if len(args) != 1:
                return usage()
            print(DEFAULT_INTERVALS[validate_report(args[0])])
            return 0

        if command == "to-oncalendar":
            if len(args) != 1:
                return usage()
            print(normalize_interval(args[0]))
            return 0

        if command == "render-service":
            if len(args) != 3:
                return usage()
            print(
                render_service(
                    validate_report(args[0]),
                    args[1],
                    args[2],
                ),
                end="",
            )
            return 0

        if command == "render-timer":
            if len(args) != 2:
                return usage()
            print(
                render_timer(
                    validate_report(args[0]),
                    normalize_interval(args[1]),
                ),
                end="",
            )
            return 0

    except IntervalError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    print(f"Unknown command: {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
