#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Software Inventory & Persistence Drift Engine
# File: lib/drift_engine.py
# Version: 0.8.0
# ============================================================

import hashlib
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, List, Optional


# Resolve the checkout beside this file; KNOWNSTATE_ROOT wins when exported.
KNOWNSTATE_ROOT = Path(
    os.environ.get("KNOWNSTATE_ROOT") or Path(__file__).resolve().parent.parent
)
BASELINE_FILE = KNOWNSTATE_ROOT / "snapshots" / "software_baseline.json"
SECURITY_BASELINE_FILE = KNOWNSTATE_ROOT / "snapshots" / "security_baseline.json"

SECURITY_GROUPS = ("sudo", "admin")
SECURITY_CONFIG_FILES = (
    Path("/etc/fstab"),
    Path("/etc/ufw/ufw.conf"),
    Path("/etc/ssh/sshd_config"),
)


def run_cmd(cmd: List[str]) -> str:
    try:
        res = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=15,
            shell=False,
            check=False,
        )
        return res.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def collect_deb_packages() -> Dict[str, str]:
    pkgs: Dict[str, str] = {}
    if not shutil.which("dpkg-query"):
        return pkgs
    out = run_cmd(["dpkg-query", "-f", "${Status}\t${Package}\t${Version}\n", "-W"])
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 3 and parts[0] == "install ok installed":
            pkgs[parts[1]] = parts[2]
    return pkgs


def collect_snap_packages() -> Dict[str, str]:
    snaps: Dict[str, str] = {}
    if not shutil.which("snap"):
        return snaps
    out = run_cmd(["snap", "list"])
    for line in out.splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 3:
            snaps[parts[0]] = f"{parts[1]} (rev {parts[2]})"
    return snaps


def collect_enabled_units() -> List[str]:
    units: List[str] = []
    if not shutil.which("systemctl"):
        return units
    sys_out = run_cmd(["systemctl", "list-unit-files", "--state=enabled", "--no-legend", "--plain"])
    for line in sys_out.splitlines():
        parts = line.split()
        if parts:
            units.append(parts[0])
    usr_out = run_cmd(["systemctl", "--user", "list-unit-files", "--state=enabled", "--no-legend", "--plain"])
    for line in usr_out.splitlines():
        parts = line.split()
        if parts:
            units.append(f"user:{parts[0]}")
    return sorted(set(units))


def collect_cron_digest() -> Dict[str, str]:
    entries: Dict[str, str] = {}
    if shutil.which("crontab"):
        user_cron = run_cmd(["crontab", "-l"])
        if user_cron:
            entries["user_crontab"] = hashlib.sha256(
                user_cron.encode("utf-8")
            ).hexdigest()[:16]

    for cron_dir in ("/etc/cron.d", "/etc/cron.daily", "/etc/cron.hourly", "/etc/cron.weekly"):
        p = Path(cron_dir)
        if p.is_dir():
            files = sorted(f.name for f in p.iterdir() if not f.name.startswith("."))
            entries[cron_dir] = ",".join(files)
    return entries


def collect_state() -> Dict[str, Any]:
    return {
        "timestamp": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "deb": collect_deb_packages(),
        "snap": collect_snap_packages(),
        "enabled_units": collect_enabled_units(),
        "cron": collect_cron_digest(),
    }

def append_finding(findings_path: Optional[Path], sev: str, fid: str, msg: str, ev: str = "") -> None:
    if not findings_path:
        return
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"{ts}\tchanges\t{sev}\t{fid}\t{msg}\t{ev}\t\n"
    with findings_path.open("a", encoding="utf-8") as handle:
        handle.write(line)


def diff_dict(old: Dict[str, str], new: Dict[str, str]) -> Dict[str, List[str]]:
    added = [f"{k} ({new[k]})" for k in sorted(new.keys() - old.keys())]
    removed = [f"{k} ({old[k]})" for k in sorted(old.keys() - new.keys())]
    updated = [
        f"{k}: {old[k]} -> {new[k]}"
        for k in sorted(old.keys() & new.keys())
        if old[k] != new[k]
    ]
    return {"added": added, "removed": removed, "updated": updated}


def analyze_drift(findings_path: Optional[Path] = None, update_baseline: bool = True) -> str:
    current = collect_state()
    out: List[str] = ["\n--- Software Inventory & Persistence Drift ---"]

    if not BASELINE_FILE.is_file():
        BASELINE_FILE.parent.mkdir(parents=True, exist_ok=True)
        BASELINE_FILE.write_text(json.dumps(current, indent=2), encoding="utf-8")
        out.append(f"[INFO] Initial software & persistence baseline recorded ({current['timestamp']}).")
        out.append(
            f"[INFO] Tracked: {len(current['deb'])} DEB packages, "
            f"{len(current['snap'])} Snaps, {len(current['enabled_units'])} enabled units."
        )
        append_finding(findings_path, "PASS", "KNOWNSTATE_DRIFT_NONE",
                       "Initial software and persistence baseline recorded")
        return "\n".join(out)

    try:
        previous = json.loads(BASELINE_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        previous = {}

    out.append(f"[INFO] Baseline Timestamp : {previous.get('timestamp', 'unknown')}")
    out.append(f"[INFO] Current Timestamp  : {current['timestamp']}")

    deb_diff = diff_dict(previous.get("deb", {}), current["deb"])
    snap_diff = diff_dict(previous.get("snap", {}), current["snap"])

    old_units = set(previous.get("enabled_units", []))
    new_units = set(current["enabled_units"])
    added_units = sorted(new_units - old_units)
    removed_units = sorted(old_units - new_units)

    cron_changed = previous.get("cron", {}) != current["cron"]

    change_count = (
        len(deb_diff["added"]) + len(deb_diff["removed"]) + len(deb_diff["updated"])
        + len(snap_diff["added"]) + len(snap_diff["removed"]) + len(snap_diff["updated"])
        + len(added_units) + len(removed_units) + (1 if cron_changed else 0)
    )

    if change_count == 0:
        out.append("[PASS] No package, service, or cron changes detected since last baseline.")
        append_finding(findings_path, "PASS", "KNOWNSTATE_DRIFT_NONE",
                       "No software or persistence drift detected since last baseline")
    else:
        out.append(f"[NOTICE] Detected {change_count} software/persistence change(s) since baseline:")
        for label, items in [
            ("DEB Added", deb_diff["added"]),
            ("DEB Updated", deb_diff["updated"]),
            ("DEB Removed", deb_diff["removed"]),
            ("Snap Added", snap_diff["added"]),
            ("Snap Updated", snap_diff["updated"]),
            ("Snap Removed", snap_diff["removed"]),
            ("Enabled Units Added", added_units),
            ("Enabled Units Removed", removed_units),
        ]:
            for entry in items[:15]:
                out.append(f"  [{label}] {entry}")
            if len(items) > 15:
                out.append(f"  [{label}] ... and {len(items) - 15} more")
        if cron_changed:
            out.append("  [Cron] Scheduled cron configuration changed")

        append_finding(findings_path, "NOTICE", "KNOWNSTATE_DRIFT_DETECTED",
                       f"Detected {change_count} software/persistence change(s) since {previous.get('timestamp')}",
                       f"DEB:+{len(deb_diff['added'])}/~{len(deb_diff['updated'])}/-{len(deb_diff['removed'])}, Units:+{len(added_units)}/-{len(removed_units)}")

    if update_baseline:
        BASELINE_FILE.parent.mkdir(parents=True, exist_ok=True)
        BASELINE_FILE.write_text(json.dumps(current, indent=2), encoding="utf-8")

    return "\n".join(out)


def hash_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def collect_privileged_groups() -> Dict[str, List[str]]:
    import grp as grp_module

    groups: Dict[str, List[str]] = {}
    for name in SECURITY_GROUPS:
        try:
            entry = grp_module.getgrnam(name)
        except KeyError:
            continue
        groups[name] = sorted(entry.gr_mem)
    return groups


def collect_config_checksums() -> Dict[str, str]:
    checksums: Dict[str, str] = {}
    for path in SECURITY_CONFIG_FILES:
        if not path.is_file():
            continue
        try:
            checksums[str(path)] = hash_file(path)
        except OSError:
            continue
    return checksums


def collect_security_state() -> Dict[str, Any]:
    return {
        "timestamp": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "groups": collect_privileged_groups(),
        "configs": collect_config_checksums(),
    }


def describe_groups(groups: Dict[str, List[str]]) -> str:
    if not groups:
        return "no privileged groups found"
    return ", ".join(
        f"{name}: {' '.join(members) if members else '(none)'}"
        for name, members in sorted(groups.items())
    )


def group_drift_summary(
    previous: Dict[str, List[str]], current: Dict[str, List[str]]
) -> str:
    changes: List[str] = []
    for name in sorted(set(previous) | set(current)):
        old = set(previous.get(name, []))
        new = set(current.get(name, []))
        added = sorted(new - old)
        removed = sorted(old - new)
        if added:
            changes.append(f"{name} added: {' '.join(added)}")
        if removed:
            changes.append(f"{name} removed: {' '.join(removed)}")
    return "; ".join(changes)


def analyze_security_state() -> str:
    """Compare privileged groups and critical file checksums to a baseline."""

    current = collect_security_state()
    lines: List[str] = []

    if not SECURITY_BASELINE_FILE.is_file():
        SECURITY_BASELINE_FILE.parent.mkdir(parents=True, exist_ok=True)
        SECURITY_BASELINE_FILE.write_text(
            json.dumps(current, indent=2), encoding="utf-8"
        )

        if current["groups"]:
            lines.append(
                "PASS\tKNOWNSTATE_SECURITY_GROUPS_BASELINE\t"
                "Privileged-group baseline recorded\t"
                f"{describe_groups(current['groups'])}"
            )
        if current["configs"]:
            lines.append(
                "PASS\tKNOWNSTATE_SECURITY_CONFIG_BASELINE\t"
                "Critical configuration checksum baseline recorded\t"
                f"{', '.join(sorted(current['configs']))}"
            )
        return "\n".join(lines)

    try:
        previous = json.loads(
            SECURITY_BASELINE_FILE.read_text(encoding="utf-8")
        )
    except (OSError, ValueError):
        previous = {}

    previous_groups = previous.get("groups", {})
    previous_configs = previous.get("configs", {})

    if previous_groups:
        if previous_groups == current["groups"]:
            lines.append(
                "PASS\tKNOWNSTATE_SECURITY_GROUPS_OK\t"
                "Privileged group membership matches baseline\t"
                f"{describe_groups(current['groups'])}"
            )
        else:
            lines.append(
                "WARN\tKNOWNSTATE_SECURITY_GROUP_DRIFT\t"
                "Privileged group membership changed since baseline\t"
                f"{group_drift_summary(previous_groups, current['groups'])}"
            )

    if previous_configs:
        changed = sorted(
            path
            for path in set(previous_configs) | set(current["configs"])
            if previous_configs.get(path) != current["configs"].get(path)
        )
        if not changed:
            lines.append(
                "PASS\tKNOWNSTATE_SECURITY_CONFIG_OK\t"
                "Critical configuration checksums match baseline\t"
                f"{', '.join(sorted(current['configs']))}"
            )
        else:
            lines.append(
                "WARN\tKNOWNSTATE_SECURITY_CONFIG_DRIFT\t"
                "Critical configuration checksums changed since baseline\t"
                f"changed or unreadable: {', '.join(changed)}"
            )

    return "\n".join(lines)


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "preview"
    if cmd in ("help", "-h", "--help"):
        print(
            "Usage: drift_engine.py [preview | record FINDINGS_FILE | "
            "security-drift | reset]"
        )
        return 0
    if cmd == "record":
        f_path = Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else None
        print(analyze_drift(f_path, update_baseline=True))
    elif cmd == "security-drift":
        print(analyze_security_state())
    elif cmd == "preview":
        print(analyze_drift(None, update_baseline=False))
    elif cmd == "reset":
        if BASELINE_FILE.exists():
            BASELINE_FILE.unlink()
        print(analyze_drift(None, update_baseline=True))
    else:
        print(
            "Usage: drift_engine.py [preview | record FINDINGS_FILE | security-drift | reset]",
            file=sys.stderr,
        )
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
