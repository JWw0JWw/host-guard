#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Baseline Snapshot & Trend Analysis Engine
# File: lib/baseline_engine.py
# Version: 0.7.0
# ============================================================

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
SNAPSHOT_FILE = KNOWNSTATE_ROOT / "snapshots" / "baseline_history.json"
MAX_HISTORY = 50


def run_cmd(cmd: List[str]) -> str:
    try:
        res = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=10,
            shell=False,
            check=False,
        )
        return res.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def get_dir_mb(path_str: str) -> int:
    total = 0
    root = Path(path_str)
    if not root.exists():
        return 0
    for dirpath, _, filenames in os.walk(root):
        for fname in filenames:
            try:
                total += (Path(dirpath) / fname).stat().st_size
            except OSError:
                pass
    return total // (1024 * 1024)


def collect_metrics() -> Dict[str, Any]:
    st = os.statvfs("/")
    disk_total = st.f_blocks * st.f_frsize
    disk_used = (st.f_blocks - st.f_bfree) * st.f_frsize
    disk_pct = round((disk_used / disk_total) * 100) if disk_total else 0
    inode_pct = round(((st.f_files - st.f_ffree) / st.f_files) * 100) if st.f_files else 0

    mem_info: Dict[str, int] = {}
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) >= 2:
                mem_info[parts[0].rstrip(":")] = int(parts[1])
    except OSError:
        pass

    mem_tot = mem_info.get("MemTotal", 0)
    mem_avail = mem_info.get("MemAvailable", 0)
    mem_pct = round(((mem_tot - mem_avail) / mem_tot) * 100) if mem_tot else 0

    swap_tot = mem_info.get("SwapTotal", 0)
    swap_free = mem_info.get("SwapFree", 0)
    swap_pct = round(((swap_tot - swap_free) / swap_tot) * 100) if swap_tot else 0

    failed_units: List[str] = []
    if shutil.which("systemctl"):
        sys_out = run_cmd(["systemctl", "--failed", "--no-legend", "--plain"])
        usr_out = run_cmd(["systemctl", "--user", "--failed", "--no-legend", "--plain"])
        for line in sys_out.splitlines():
            if line.split():
                failed_units.append(line.split()[0])
        for line in usr_out.splitlines():
            if line.split():
                failed_units.append(f"user:{line.split()[0]}")

    deb_count = 0
    if shutil.which("dpkg-query"):
        out = run_cmd(["dpkg-query", "-f", "${Status}\n", "-W"])
        deb_count = sum(1 for ln in out.splitlines() if ln == "install ok installed")

    return {
        "timestamp": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "kernel": os.uname().release,
        "disk_pct": disk_pct,
        "inode_pct": inode_pct,
        "mem_pct": mem_pct,
        "swap_pct": swap_pct,
        "journal_mb": get_dir_mb("/var/log/journal"),
        "deb_count": deb_count,
        "failed_units": sorted(set(failed_units)),
    }
    
def load_history(path: Path = SNAPSHOT_FILE) -> List[Dict[str, Any]]:
    if not path.is_file():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except (OSError, ValueError):
        return []


def save_snapshot(snapshot: Dict[str, Any], path: Path = SNAPSHOT_FILE) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    history = load_history(path)
    history.append(snapshot)
    path.write_text(json.dumps(history[-MAX_HISTORY:], indent=2), encoding="utf-8")


def append_finding(findings_path: Optional[Path], sev: str, fid: str, msg: str, ev: str = "") -> None:
    if not findings_path:
        return
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"{ts}\ttrends\t{sev}\t{fid}\t{msg}\t{ev}\t\n"
    with findings_path.open("a", encoding="utf-8") as handle:
        handle.write(line)


def analyze_and_record(findings_path: Optional[Path] = None, persist: bool = True) -> str:
    current = collect_metrics()
    history = load_history()
    previous = history[-1] if history else None

    out: List[str] = []
    out.append("\n--- Baseline & Trend Comparison ---")

    if not previous:
        out.append(f"[INFO] Initial baseline snapshot recorded ({current['timestamp']}).")
        out.append(
            f"[INFO] Disk: {current['disk_pct']}% | RAM: {current['mem_pct']}% | "
            f"Journal: {current['journal_mb']} MB | Packages: {current['deb_count']}"
        )
        append_finding(findings_path, "PASS", "KNOWNSTATE_TREND_STABLE",
                       "Initial system baseline snapshot recorded")
        if persist:
            save_snapshot(current)
        return "\n".join(out)

    out.append(f"[INFO] Previous Baseline : {previous.get('timestamp', 'unknown')}")
    out.append(f"[INFO] Current Snapshot  : {current['timestamp']}")

    disk_delta = current["disk_pct"] - int(previous.get("disk_pct", current["disk_pct"]))
    mem_delta = current["mem_pct"] - int(previous.get("mem_pct", current["mem_pct"]))
    jrn_delta = current["journal_mb"] - int(previous.get("journal_mb", current["journal_mb"]))
    pkg_delta = current["deb_count"] - int(previous.get("deb_count", current["deb_count"]))

    out.append(f"[INFO] Root Disk Usage   : {previous.get('disk_pct')}% -> {current['disk_pct']}% ({disk_delta:+d}%)")
    out.append(f"[INFO] Physical RAM Used : {previous.get('mem_pct')}% -> {current['mem_pct']}% ({mem_delta:+d}%)")
    out.append(f"[INFO] Journal Disk Size : {previous.get('journal_mb')} MB -> {current['journal_mb']} MB ({jrn_delta:+d} MB)")
    out.append(f"[INFO] DEB Package Count : {previous.get('deb_count')} -> {current['deb_count']} ({pkg_delta:+d})")

    if previous.get("kernel") != current["kernel"]:
        out.append(f"[NOTICE] Kernel changed  : {previous.get('kernel')} -> {current['kernel']}")

    anomalies = 0
    if disk_delta >= 5:
        out.append(f"[WARN] Root disk usage jumped by {disk_delta:+d}% since last baseline.")
        append_finding(findings_path, "WARN", "KNOWNSTATE_TREND_DISK_SPIKE",
                       f"Root filesystem usage increased by {disk_delta:+d}% since {previous.get('timestamp')}",
                       f"{previous.get('disk_pct')}% -> {current['disk_pct']}%")
        anomalies += 1

    if jrn_delta >= 100:
        out.append(f"[NOTICE] Systemd journal grew by {jrn_delta:+d} MB since last baseline.")
        append_finding(findings_path, "NOTICE", "KNOWNSTATE_TREND_JOURNAL_SPIKE",
                       f"Systemd journal grew by {jrn_delta:+d} MB since {previous.get('timestamp')}",
                       f"{previous.get('journal_mb')} MB -> {current['journal_mb']} MB")
        anomalies += 1

    prev_failed = set(previous.get("failed_units", []))
    new_failed = sorted(set(current["failed_units"]) - prev_failed)
    if new_failed:
        joined = ", ".join(new_failed)
        out.append(f"[WARN] New failed unit(s) since last baseline: {joined}")
        append_finding(findings_path, "WARN", "KNOWNSTATE_TREND_NEW_FAILURES",
                       f"New failed systemd unit(s) since last baseline: {joined}",
                       f"New failures: {joined}")
        anomalies += 1

    if anomalies == 0:
        out.append("[PASS] System metrics are stable compared to previous baseline.")
        append_finding(findings_path, "PASS", "KNOWNSTATE_TREND_STABLE",
                       "System metrics are stable compared to previous baseline")

    if persist:
        save_snapshot(current)
    return "\n".join(out)


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "preview"
    if cmd in ("help", "-h", "--help"):
        print("Usage: baseline_engine.py [record FINDINGS_FILE | preview]")
        return 0
    if cmd == "record":
        f_path = Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else None
        print(analyze_and_record(f_path, persist=True))
    elif cmd == "preview":
        print(analyze_and_record(None, persist=False))
    else:
        print("Usage: baseline_engine.py [record FINDINGS_FILE | preview]", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
