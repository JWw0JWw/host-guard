#!/usr/bin/env python3

# ============================================================
# SYSMAINT - Unified Findings & Diagnostic Engine
# File: lib/findings_engine.py
# Version: 0.5.0
# ============================================================

import json
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List


SYSMAINT_ROOT = Path.home() / "SystemMaintenance"
DEFAULT_CATALOG_PATH = SYSMAINT_ROOT / "config" / "diagnostic_catalog.json"

SEVERITY_ORDER = {
    "CRITICAL": 4,
    "WARN": 3,
    "NOTICE": 2,
    "INFO": 1,
    "PASS": 0,
}


@dataclass
class Finding:
    timestamp: str
    module: str
    severity: str
    finding_id: str
    message: str
    evidence: str = ""
    context: Dict[str, str] = field(default_factory=dict)

    @property
    def rank(self) -> int:
        return SEVERITY_ORDER.get(self.severity.upper(), 1)


def parse_context(raw_context: str) -> Dict[str, str]:
    context: Dict[str, str] = {}
    if not raw_context:
        return context
    for pair in raw_context.split(";"):
        if "=" in pair:
            key, value = pair.split("=", 1)
            key = key.strip()
            if key:
                context[key] = value.strip()
    return context


def load_catalog(catalog_path: Path = DEFAULT_CATALOG_PATH) -> Dict[str, dict]:
    if not catalog_path.is_file():
        return {}
    with catalog_path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    return data.get("findings", {})


def load_findings(findings_path: Path) -> List[Finding]:
    findings: List[Finding] = []
    if not findings_path.is_file():
        return findings

    with findings_path.open("r", encoding="utf-8") as handle:
        for raw_line in handle:
            line = raw_line.rstrip("\n")
            if not line:
                continue
            parts = line.split("\t")
            while len(parts) < 7:
                parts.append("")
            ts, module, severity, finding_id, message, evidence, raw_ctx = parts[:7]
            findings.append(
                Finding(
                    timestamp=ts,
                    module=module,
                    severity=severity.upper(),
                    finding_id=finding_id,
                    message=message.replace("\\n", "\n"),
                    evidence=evidence.replace("\\n", "\n"),
                    context=parse_context(raw_ctx),
                )
            )
    return findings


def substitute_placeholders(command: str, context: Dict[str, str]) -> str:
    result = command
    for key, value in context.items():
        result = result.replace(f"{{{key}}}", value)
    return result


def compute_counts(findings: List[Finding], catalog: Dict[str, dict]) -> Dict[str, int]:
    counts = {
        "PASS": 0,
        "INFO": 0,
        "NOTICE": 0,
        "WARN": 0,
        "CRITICAL": 0,
        "ACTIONABLE": 0,
    }
    for item in findings:
        sev = item.severity if item.severity in counts else "INFO"
        counts[sev] += 1
        entry = catalog.get(item.finding_id, {})
        if entry.get("remediation") and item.severity in ("NOTICE", "WARN", "CRITICAL"):
            counts["ACTIONABLE"] += 1
    return counts


def determine_overall_status(counts: Dict[str, int]) -> str:
    if counts["CRITICAL"] > 0:
        return "CRITICAL (Immediate Investigation Required)"
    if counts["WARN"] > 0:
        return "REVIEW (Warnings Detected)"
    if counts["NOTICE"] > 0:
        return "HEALTHY (Notices Available)"
    return "HEALTHY"


def render_diagnostic_actions(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[str]:
    lines: List[str] = []
    actionable_findings = [
        f for f in findings if f.severity in ("CRITICAL", "WARN")
    ]
    actionable_findings.sort(key=lambda f: (-f.rank, f.module, f.finding_id))

    lines.append("------------------------------------------------------------")
    lines.append("DIAGNOSTIC ACTIONS (GENERATED FROM ACTIVE WARNINGS/CRITICALS)")
    lines.append("------------------------------------------------------------")

    if not actionable_findings:
        lines.append("No warnings or critical findings detected. No diagnostic commands required.")
        return lines

    seen_signatures = set()

    for finding in actionable_findings:
        entry = catalog.get(finding.finding_id, {})
        significance = entry.get("significance", "")
        raw_commands = entry.get("diagnostics", [])

        resolved_commands = [
            substitute_placeholders(cmd, finding.context) for cmd in raw_commands
        ]

        signature = (finding.finding_id, tuple(resolved_commands))
        if signature in seen_signatures:
            continue
        seen_signatures.add(signature)

        lines.append("")
        lines.append(f"[{finding.severity}] {finding.finding_id} ({finding.module})")
        lines.append(f"  Finding      : {finding.message}")
        if finding.evidence:
            evidence_single = finding.evidence.replace("\n", " | ")
            lines.append(f"  Evidence     : {evidence_single}")
        if significance:
            lines.append(f"  Significance : {significance}")

        if resolved_commands:
            lines.append("  Investigate  :")
            for step, cmd in enumerate(resolved_commands, start=1):
                lines.append(f"    {step}. {cmd}")
        else:
            lines.append("  Investigate  : Review module output above for details.")

    return lines

def render_remediation_candidates(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[str]:
    lines: List[str] = []
    candidates = []

    for finding in findings:
        if finding.severity not in ("NOTICE", "WARN", "CRITICAL"):
            continue
        entry = catalog.get(finding.finding_id, {})
        rem = entry.get("remediation")
        if rem:
            candidates.append((finding, rem))

    if not candidates:
        return lines

    lines.append("")
    lines.append("AUTOMATED & GUIDED REMEDIATION CANDIDATES")
    lines.append("------------------------------------------------------------")

    seen_cmds = set()
    for finding, rem in candidates:
        cmd = substitute_placeholders(rem.get("command", ""), finding.context)
        if not cmd or cmd in seen_cmds:
            continue
        seen_cmds.add(cmd)
        level = rem.get("level", 2)
        desc = rem.get("description", finding.message)
        lines.append(f"  [Level {level}] {desc}")
        lines.append(f"            Finding : {finding.message}")
        lines.append(f"            Command : {cmd}")

    return lines


def render_module_footer(findings_path: Path, catalog_path: Path) -> str:
    catalog = load_catalog(catalog_path)
    findings = load_findings(findings_path)
    counts = compute_counts(findings, catalog)
    status = determine_overall_status(counts)

    out: List[str] = []
    out.append("")
    out.append("------------------------------------------------------------")
    out.append("MODULE FINDINGS SUMMARY")
    out.append("------------------------------------------------------------")
    out.append(f"Overall Status : {status}")
    out.append(
        f"Breakdown      : {counts['PASS']} Passed | {counts['INFO']} Info | "
        f"{counts['NOTICE']} Notice | {counts['WARN']} Warnings | "
        f"{counts['CRITICAL']} Critical | {counts['ACTIONABLE']} Actionable"
    )

    priority = [
        f for f in findings if f.severity in ("CRITICAL", "WARN", "NOTICE")
    ]
    priority.sort(key=lambda f: (-f.rank, f.finding_id))

    if priority:
        out.append("")
        out.append("Priority Findings:")
        for item in priority:
            entry = catalog.get(item.finding_id, {})
            tag = " [ACTIONABLE]" if entry.get("remediation") else ""
            out.append(f"  - [{item.severity}]{tag} {item.message}")

    out.extend(render_remediation_candidates(findings, catalog))
    out.append("")
    out.extend(render_diagnostic_actions(findings, catalog))
    return "\n".join(out)


def render_overview_sections(
    findings_path: Path,
    catalog_path: Path,
    mode: str,
) -> str:
    catalog = load_catalog(catalog_path)
    findings = load_findings(findings_path)
    counts = compute_counts(findings, catalog)
    status = determine_overall_status(counts)

    if mode == "counts":
        return (
            f"{status}\t{counts['PASS']}\t{counts['INFO']}\t"
            f"{counts['NOTICE']}\t{counts['WARN']}\t{counts['CRITICAL']}\t"
            f"{counts['ACTIONABLE']}"
        )

    if mode == "priority":
        out: List[str] = []
        priority = [
            f for f in findings if f.severity in ("CRITICAL", "WARN", "NOTICE")
        ]
        priority.sort(key=lambda f: (-f.rank, f.module, f.finding_id))

        if priority:
            out.append("PRIORITY FINDINGS")
            out.append("------------------------------------------------------------")
            for item in priority:
                entry = catalog.get(item.finding_id, {})
                tag = " [ACTIONABLE]" if entry.get("remediation") else ""
                out.append(
                    f"  - [{item.severity}]{tag} ({item.module}) {item.message}"
                )

        out.extend(render_remediation_candidates(findings, catalog))
        return "\n".join(out)

    if mode == "diagnostics":
        return "\n".join(render_diagnostic_actions(findings, catalog))

    raise ValueError(f"Unknown overview render mode: {mode}")


def validate_catalog(catalog_path: Path) -> int:
    if not catalog_path.is_file():
        print(f"ERROR: Catalog not found at {catalog_path}", file=sys.stderr)
        return 1

    try:
        with catalog_path.open("r", encoding="utf-8") as handle:
            data = json.load(handle)
    except json.JSONDecodeError as exc:
        print(f"ERROR: Invalid JSON in catalog: {exc}", file=sys.stderr)
        return 1

    findings = data.get("findings")
    if not isinstance(findings, dict) or not findings:
        print("ERROR: Catalog 'findings' object is missing or empty.", file=sys.stderr)
        return 1

    required_keys = {"category", "default_severity", "title", "significance", "diagnostics"}
    errors = 0

    for fid, entry in findings.items():
        if not fid.startswith("SYSMAINT_"):
            print(f"ERROR: Finding ID '{fid}' must start with SYSMAINT_", file=sys.stderr)
            errors += 1
        missing = required_keys - set(entry.keys())
        if missing:
            print(f"ERROR: Finding '{fid}' missing keys: {sorted(missing)}", file=sys.stderr)
            errors += 1
        sev = entry.get("default_severity", "")
        if sev not in SEVERITY_ORDER:
            print(f"ERROR: Finding '{fid}' has invalid severity '{sev}'", file=sys.stderr)
            errors += 1
        if not isinstance(entry.get("diagnostics"), list):
            print(f"ERROR: Finding '{fid}' diagnostics must be a list", file=sys.stderr)
            errors += 1

    if errors:
        return 1

    print(f"Catalog valid: {len(findings)} finding definitions verified.")
    return 0


def main() -> int:
    cli_args = list(sys.argv)
    cli_args.pop(0)

    if not cli_args:
        print(
            "Usage: findings_engine.py (render-module | render-overview | validate-catalog) ...",
            file=sys.stderr,
        )
        return 2

    command = cli_args.pop(0)

    if command == "validate-catalog":
        cat_path = Path(cli_args.pop(0)) if cli_args else DEFAULT_CATALOG_PATH
        return validate_catalog(cat_path)

    if command == "render-module":
        if not cli_args:
            print("Usage: findings_engine.py render-module FINDINGS_FILE [CATALOG_FILE]", file=sys.stderr)
            return 2
        f_path = Path(cli_args.pop(0))
        c_path = Path(cli_args.pop(0)) if cli_args else DEFAULT_CATALOG_PATH
        print(render_module_footer(f_path, c_path))
        return 0

    if command == "render-overview":
        if len(cli_args) < 2:
            print(
                "Usage: findings_engine.py render-overview (counts | priority | diagnostics) FINDINGS_FILE [CATALOG_FILE]",
                file=sys.stderr,
            )
            return 2
        mode = cli_args.pop(0)
        f_path = Path(cli_args.pop(0))
        c_path = Path(cli_args.pop(0)) if cli_args else DEFAULT_CATALOG_PATH
        output = render_overview_sections(f_path, c_path, mode)
        if output:
            print(output)
        return 0

    print(f"Unknown command: {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
