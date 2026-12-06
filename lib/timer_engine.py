#!/usr/bin/env python3

# ============================================================
# SYSMAINT - Report Timer Engine
# File: lib/timer_engine.py
# Version: 0.7.0
# Validates report intervals and renders unprivileged systemd
# user units for scheduled reports. Writes to stdout only.
# ============================================================

import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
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


def set_notify(settings_path: str, value: str) -> int:
    normalized = value.lower()
    if normalized not in ("on", "off"):
        print("ERROR: notify value must be 'on' or 'off'", file=sys.stderr)
        return 2

    base = Path(settings_path)
    if not base.is_file():
        print(f"ERROR: settings file not found: {base}", file=sys.stderr)
        return 1

    enabled = "true" if normalized == "on" else "false"

    # local.conf wins at runtime. Update an existing override there instead
    # of changing a base value that would be shadowed; never create it here.
    path = base
    local = base.with_name("local.conf")
    if local.is_file():
        try:
            local_text = local.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"ERROR: unable to read {local}: {exc}", file=sys.stderr)
            return 1
        if re.search(r"^TIMER_NOTIFY_ENABLED=", local_text, re.MULTILINE):
            path = local

    try:
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    except OSError as exc:
        print(f"ERROR: unable to read {path}: {exc}", file=sys.stderr)
        return 1

    pattern = re.compile(r"^TIMER_NOTIFY_ENABLED=.*$")
    replaced = False
    for index, line in enumerate(lines):
        if pattern.match(line.rstrip("\r\n")):
            ending = "\n" if line.endswith("\n") else ""
            lines[index] = f"TIMER_NOTIFY_ENABLED={enabled}{ending}"
            replaced = True
            break

    if not replaced:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        lines.append(f"TIMER_NOTIFY_ENABLED={enabled}\n")

    temporary = None
    try:
        mode = stat.S_IMODE(path.stat().st_mode)
        descriptor, temporary = tempfile.mkstemp(
            prefix=f".{path.name}.",
            dir=str(path.parent),
        )
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write("".join(lines))
        os.chmod(temporary, mode)
        os.replace(temporary, path)
        temporary = None
    except OSError as exc:
        print(f"ERROR: unable to update {path}: {exc}", file=sys.stderr)
        return 1
    finally:
        if temporary:
            try:
                os.unlink(temporary)
            except OSError:
                pass

    print(enabled)
    return 0


def usage() -> int:
    print(
        "Usage: timer_engine.py (default-interval REPORT | to-oncalendar VALUE | "
        "render-service REPORT ROOT HOME | render-timer REPORT ONCALENDAR | "
        "set-notify --settings PATH on|off)",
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

        if command == "set-notify":
            if len(args) != 3 or args[0] != "--settings":
                return usage()
            return set_notify(args[1], args[2])

    except IntervalError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    print(f"Unknown command: {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
