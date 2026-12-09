#!/usr/bin/env python3

# ============================================================
# KNOWNSTATE - Unified Findings & Diagnostic Engine
# File: lib/findings_engine.py
# Version: 0.7.0
# ============================================================

import json
import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List


# Resolve the checkout beside this file so the catalog is found after a
# rename, a relocation, or a non-Git source extract. An already-resolved
# KNOWNSTATE_ROOT wins, so CLI and child-process callers stay authoritative.
KNOWNSTATE_ROOT = Path(
    os.environ.get("KNOWNSTATE_ROOT") or Path(__file__).resolve().parent.parent
)
DEFAULT_CATALOG_PATH = KNOWNSTATE_ROOT / "config" / "diagnostic_catalog.json"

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


ACTIONABLE_SEVERITIES = ("NOTICE", "WARN", "CRITICAL")
ACTIONABLE_MAX_LEVEL = 3
MANUAL_LEVEL = 4


def remediation_level(remediation: Dict[str, object]) -> int:
    try:
        return int(remediation.get("level", 2))
    except (TypeError, ValueError):
        return 2


def resolved_commands(finding: Finding, catalog: Dict[str, dict]) -> List[str]:
    entry = catalog.get(finding.finding_id, {})
    return [
        substitute_placeholders(command, finding.context)
        for command in entry.get("diagnostics", [])
    ]


def remediation_entry(finding: Finding, catalog: Dict[str, dict]):
    if finding.severity not in ACTIONABLE_SEVERITIES:
        return None

    remediation = catalog.get(finding.finding_id, {}).get("remediation")
    if not remediation:
        return None

    if remediation_level(remediation) > ACTIONABLE_MAX_LEVEL:
        return None

    return remediation


def is_actionable(finding: Finding, catalog: Dict[str, dict]) -> bool:
    return remediation_entry(finding, catalog) is not None


def actionable_findings(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[Finding]:
    """Return deduplicated ACTIONABLE findings in priority order."""

    unique: Dict[tuple, Finding] = {}

    for finding in findings:
        if not is_actionable(finding, catalog):
            continue

        signature = (finding.finding_id, tuple(resolved_commands(finding, catalog)))
        unique.setdefault(signature, finding)

    return sorted(
        unique.values(),
        key=lambda f: (-f.rank, f.module, f.finding_id),
    )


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

    # ACTIONABLE is defined once and reused for rendering, so the
    # reported count always matches the rendered actionable items.
    counts["ACTIONABLE"] = len(actionable_findings(findings, catalog))
    return counts


def determine_overall_status(counts: Dict[str, int]) -> str:
    if counts["CRITICAL"] > 0:
        return "CRITICAL (Immediate Investigation Required)"
    if counts["WARN"] > 0:
        return "REVIEW (Warnings Detected)"
    if counts["NOTICE"] > 0:
        return "HEALTHY (Notices Available)"
    return "HEALTHY"


def render_action_blocks(
    findings: List[Finding],
    catalog: Dict[str, dict],
    actionable_signatures: set,
) -> List[str]:
    lines: List[str] = []

    for finding in findings:
        entry = catalog.get(finding.finding_id, {})
        commands = resolved_commands(finding, catalog)
        signature = (finding.finding_id, tuple(commands))
        tag = " [ACTIONABLE]" if signature in actionable_signatures else ""

        lines.append("")
        lines.append(
            f"[{finding.severity}] {finding.finding_id}{tag} ({finding.module})"
        )
        lines.append(f"  Finding      : {finding.message}")
        if finding.evidence:
            evidence_single = finding.evidence.replace("\n", " | ")
            lines.append(f"  Evidence     : {evidence_single}")
        if entry.get("significance"):
            lines.append(f"  Significance : {entry['significance']}")

        if commands:
            lines.append("  Investigate  :")
            for step, command in enumerate(commands, start=1):
                lines.append(f"    {step}. {command}")
        else:
            lines.append("  Investigate  : Review module output above for details.")

    return lines


def render_diagnostic_actions(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[str]:
    actionable = actionable_findings(findings, catalog)
    actionable_signatures = {
        (f.finding_id, tuple(resolved_commands(f, catalog))) for f in actionable
    }

    priority: List[Finding] = []
    seen_signatures = set()
    for finding in sorted(
        [f for f in findings if f.severity in ("CRITICAL", "WARN")],
        key=lambda f: (-f.rank, f.module, f.finding_id),
    ):
        signature = (finding.finding_id, tuple(resolved_commands(finding, catalog)))
        if signature in seen_signatures:
            continue
        seen_signatures.add(signature)
        priority.append(finding)

    optional = [f for f in actionable if f.severity == "NOTICE"]

    lines: List[str] = []
    lines.append("------------------------------------------------------------")
    lines.append("DIAGNOSTIC ACTIONS (GENERATED FROM ACTIVE WARNINGS/CRITICALS)")
    lines.append("------------------------------------------------------------")

    if not priority and not optional:
        lines.append("No warnings or critical findings detected. No diagnostic commands required.")
        return lines

    if priority:
        lines.extend(render_action_blocks(priority, catalog, actionable_signatures))
    else:
        lines.append("")
        lines.append("No warnings or critical findings detected.")

    if optional:
        lines.append("")
        lines.append("OPTIONAL / MAINTENANCE ACTIONS (ACTIONABLE NOTICES)")
        lines.append("------------------------------------------------------------")
        lines.extend(render_action_blocks(optional, catalog, actionable_signatures))

    return lines


def render_remediation_candidates(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[str]:
    lines: List[str] = []
    candidates = actionable_findings(findings, catalog)

    if not candidates:
        return lines

    lines.append("")
    lines.append("AUTOMATED & GUIDED REMEDIATION CANDIDATES")
    lines.append("------------------------------------------------------------")

    for finding in candidates:
        rem = catalog.get(finding.finding_id, {}).get("remediation") or {}
        command = substitute_placeholders(rem.get("command", ""), finding.context)
        level = rem.get("level", 2)
        description = rem.get("description", finding.message)
        lines.append(f"  [Level {level}] {description}")
        lines.append(f"            Finding : {finding.message}")
        lines.append(f"            Command : {command or '(no command defined)'}")
        if rem.get("requires_confirm"):
            lines.append("            Confirm : required")
        dry_run = rem.get("dry_run")
        if dry_run:
            lines.append(
                "            Dry-run : "
                + substitute_placeholders(dry_run, finding.context)
            )
        verify = rem.get("verify")
        if verify:
            lines.append(
                "            Verify  : "
                + substitute_placeholders(verify, finding.context)
            )

    return lines


def manual_guidance_findings(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[tuple]:
    items = []

    for finding in findings:
        if finding.severity not in ACTIONABLE_SEVERITIES:
            continue

        remediation = catalog.get(finding.finding_id, {}).get("remediation")
        if not remediation:
            continue

        if remediation_level(remediation) != MANUAL_LEVEL:
            continue

        items.append((finding, remediation))

    return items


def render_manual_guidance(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[str]:
    items = manual_guidance_findings(findings, catalog)
    if not items:
        return []

    lines: List[str] = []
    lines.append("")
    lines.append("MANUAL / HIGH-RISK GUIDANCE (LEVEL 4, NOT AUTO-EXECUTED)")
    lines.append("------------------------------------------------------------")

    for finding, remediation in items:
        lines.append(
            f"  [Level 4] {remediation.get('description', finding.message)}"
        )
        lines.append(f"            Finding : {finding.message}")
        guidance = remediation.get("guidance") or ""
        if guidance:
            lines.append(f"            Guidance: {guidance}")
        verify = remediation.get("verify")
        if verify:
            lines.append(
                "            Verify  : "
                + substitute_placeholders(verify, finding.context)
            )
        lines.append(
            "            Note    : Manual intervention only. No command is executed automatically."
        )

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
            tag = " [ACTIONABLE]" if is_actionable(item, catalog) else ""
            out.append(f"  - [{item.severity}]{tag} {item.message}")

    out.extend(render_remediation_candidates(findings, catalog))
    out.append("")
    out.extend(render_diagnostic_actions(findings, catalog))
    out.extend(render_manual_guidance(findings, catalog))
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
                tag = " [ACTIONABLE]" if is_actionable(item, catalog) else ""
                out.append(
                    f"  - [{item.severity}]{tag} ({item.module}) {item.message}"
                )

        out.extend(render_remediation_candidates(findings, catalog))
        out.extend(render_manual_guidance(findings, catalog))
        return "\n".join(out)

    if mode == "diagnostics":
        return "\n".join(render_diagnostic_actions(findings, catalog))

    raise ValueError(f"Unknown overview render mode: {mode}")


def digest_fix_commands(finding: Finding, catalog: Dict[str, dict]) -> List[str]:
    commands: List[str] = []
    remediation = remediation_entry(finding, catalog)

    if remediation:
        command = substitute_placeholders(
            remediation.get("command", "") or "", finding.context
        )
        if command:
            commands.append(command)

    commands.append(f"knownstate investigate {finding.finding_id}")
    return commands


def digest_module_rollup(findings: List[Finding]) -> List[str]:
    modules = sorted({finding.module for finding in findings})
    if len(modules) < 2:
        return []

    counted = {
        name: {"PASS": 0, "NOTICE": 0, "WARN": 0, "CRITICAL": 0}
        for name in modules
    }

    for finding in findings:
        if finding.module in counted and finding.severity in counted[finding.module]:
            counted[finding.module][finding.severity] += 1

    lines = ["MODULE ROLL-UP"]
    for name in modules:
        counts = counted[name]
        lines.append(
            f"  {name:<18} {counts['PASS']} passed · "
            f"{counts['NOTICE']} notice · {counts['WARN']} warn · "
            f"{counts['CRITICAL']} critical"
        )
    return lines


def render_digest(
    mode: str,
    findings_path: Path,
    catalog_path: Path,
    report_path: str,
    title: str,
    hint: str = "",
) -> str:
    """Render the compact terminal digest that accompanies a saved report."""

    catalog = load_catalog(catalog_path)
    findings = load_findings(findings_path)
    counts = compute_counts(findings, catalog)
    status = determine_overall_status(counts)

    if mode == "quiet":
        short_status = status.split(" ", 1)[0]
        return "\n".join(
            [
                f"{title}: {short_status} · {counts['WARN']} warnings, "
                f"{counts['CRITICAL']} critical, "
                f"{counts['ACTIONABLE']} actionable",
                f"Report: {report_path}",
            ]
        )

    concerns: List[str] = []
    concern_count = 0
    seen: set = set()

    priority = [
        finding
        for finding in findings
        if finding.severity in ("CRITICAL", "WARN", "NOTICE")
    ]
    priority.sort(key=lambda f: (-f.rank, f.module, f.finding_id))

    for item in priority:
        signature = (item.finding_id, item.message)
        if signature in seen:
            continue
        seen.add(signature)
        concern_count += 1
        concerns.append(
            f"[{item.severity}] {item.finding_id} ({item.module}) {item.message}"
        )
        for command in digest_fix_commands(item, catalog):
            concerns.append(f"  → {command}")

    lines = [
        "=" * 60,
        f"  {title}",
        "=" * 60,
        f"Overall Status : {status}",
        f"Summary Counts : {counts['PASS']} Passed | {counts['INFO']} Info | "
        f"{counts['NOTICE']} Notice | {counts['WARN']} Warnings | "
        f"{counts['CRITICAL']} Critical | {counts['ACTIONABLE']} Actionable",
        f"Report         : {report_path}",
    ]

    rollup = digest_module_rollup(findings)
    if rollup:
        lines.append("")
        lines.extend(rollup)

    lines.append("")
    lines.append(f"CONCERNS ({concern_count})")
    if concerns:
        lines.extend(concerns)
    else:
        lines.append("No warnings, notices or actionable findings detected.")

    if hint:
        lines.append("")
        lines.append(f"Full detail: {hint}   (report keeps every item)")

    return "\n".join(lines)


def render_investigate(argv: List[str]) -> int:
    catalog_path = DEFAULT_CATALOG_PATH
    finding_id = ""
    context_args: List[str] = []

    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("--catalog", "-c"):
            if index + 1 >= len(argv):
                print("ERROR: --catalog requires a path", file=sys.stderr)
                return 2
            catalog_path = Path(argv[index + 1])
            index += 2
            continue
        if not finding_id:
            finding_id = arg
        else:
            context_args.append(arg)
        index += 1

    if not finding_id:
        print(
            "Usage: findings_engine.py render-investigate FINDING_ID "
            "[KEY=VALUE ...] [--catalog PATH]",
            file=sys.stderr,
        )
        return 2

    if not catalog_path.is_file():
        print(f"[FAIL] Diagnostic catalog not found: {catalog_path}")
        return 1

    catalog = load_catalog(catalog_path)
    entry = catalog.get(finding_id)
    if not entry:
        print(f"[FAIL] Unknown Finding ID: {finding_id}")
        return 1

    context: Dict[str, str] = {}
    for arg in context_args:
        if "=" in arg:
            key, value = arg.split("=", 1)
        else:
            key, value = "UNIT", arg
        if key.strip():
            context[key.strip()] = value.strip()

    print(f"Category     : {entry.get('category', 'unknown')}")
    print(f"Severity     : {entry.get('default_severity', 'INFO')}")
    print(f"Title        : {entry.get('title', '')}")
    print(f"Significance : {entry.get('significance', '')}")

    diagnostics = entry.get("diagnostics", [])
    if diagnostics:
        print("")
        print("Recommended Diagnostic Commands:")
        for number, command in enumerate(diagnostics, start=1):
            print(f"  {number}. {substitute_placeholders(command, context)}")

    remediation = entry.get("remediation")
    if remediation:
        level = remediation_level(remediation)
        print("")

        if level >= MANUAL_LEVEL:
            print("Guided Remediation (Level 4, MANUAL ONLY, NOT AUTO-EXECUTED):")
            print(f"  Action   : {remediation.get('description', '')}")
            guidance = remediation.get("guidance") or ""
            if guidance:
                print(f"  Guidance : {guidance}")
            if remediation.get("verify"):
                print(
                    "  Verify   : "
                    + substitute_placeholders(remediation.get("verify") or "", context)
                )
            print(
                "  Note     : Manual intervention required. No command is executed automatically."
            )
        else:
            confirmation = (
                "requires confirmation"
                if remediation.get("requires_confirm")
                else "no confirmation required"
            )
            print(f"Guided Remediation (Level {level}, {confirmation}):")
            print(f"  Action   : {remediation.get('description', '')}")
            print(
                "  Command  : "
                + substitute_placeholders(remediation.get("command", ""), context)
            )
            if remediation.get("dry_run"):
                print(
                    "  Dry-run  : "
                    + substitute_placeholders(remediation.get("dry_run") or "", context)
                )
            if remediation.get("verify"):
                print(
                    "  Verify   : "
                    + substitute_placeholders(remediation.get("verify") or "", context)
                )

    return 0


def get_remediation(argv: List[str]) -> int:
    """Emit remediation metadata as tab-separated key/value lines."""

    catalog_path = DEFAULT_CATALOG_PATH
    finding_id = ""

    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("--catalog", "-c"):
            if index + 1 >= len(argv):
                print("ERROR: --catalog requires a path", file=sys.stderr)
                return 2
            catalog_path = Path(argv[index + 1])
            index += 2
            continue
        if not finding_id:
            finding_id = arg
        index += 1

    if not finding_id:
        print(
            "Usage: findings_engine.py get-remediation FINDING_ID [--catalog PATH]",
            file=sys.stderr,
        )
        return 2

    if not catalog_path.is_file():
        print(f"[FAIL] Diagnostic catalog not found: {catalog_path}", file=sys.stderr)
        return 1

    entry = load_catalog(catalog_path).get(finding_id)
    if not entry:
        print(f"[FAIL] Unknown Finding ID: {finding_id}", file=sys.stderr)
        return 1

    remediation = entry.get("remediation")
    if not remediation:
        print(f"[FAIL] No remediation defined for: {finding_id}", file=sys.stderr)
        return 1

    level = remediation_level(remediation)
    fields = [
        ("level", str(level)),
        ("description", remediation.get("description", "")),
        ("command", remediation.get("command") or ""),
        ("guidance", remediation.get("guidance") or ""),
        (
            "requires_confirm",
            "true" if remediation.get("requires_confirm") else "false",
        ),
        ("dry_run", remediation.get("dry_run") or ""),
        ("verify", remediation.get("verify") or ""),
    ]

    for key, value in fields:
        print(f"{key}\t{value}")

    return 0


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
        if not fid.startswith("KNOWNSTATE_"):
            print(f"ERROR: Finding ID '{fid}' must start with KNOWNSTATE_", file=sys.stderr)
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

        remediation = entry.get("remediation")
        if remediation is None:
            continue
        if not isinstance(remediation, dict):
            print(f"ERROR: Finding '{fid}' remediation must be an object", file=sys.stderr)
            errors += 1
            continue

        level = remediation.get("level")
        if not isinstance(level, int) or isinstance(level, bool) or not 1 <= level <= 4:
            print(
                f"ERROR: Finding '{fid}' remediation.level must be an integer 1-4",
                file=sys.stderr,
            )
            errors += 1
            level = 2

        if not remediation.get("description"):
            print(
                f"ERROR: Finding '{fid}' remediation.description is required",
                file=sys.stderr,
            )
            errors += 1

        if not isinstance(remediation.get("requires_confirm"), bool):
            print(
                f"ERROR: Finding '{fid}' remediation.requires_confirm must be a boolean",
                file=sys.stderr,
            )
            errors += 1

        for field_name in ("dry_run", "verify"):
            if field_name not in remediation:
                print(
                    f"ERROR: Finding '{fid}' remediation.{field_name} is required (string or null)",
                    file=sys.stderr,
                )
                errors += 1
            elif remediation[field_name] is not None and not isinstance(
                remediation[field_name], str
            ):
                print(
                    f"ERROR: Finding '{fid}' remediation.{field_name} must be a string or null",
                    file=sys.stderr,
                )
                errors += 1

        if level <= ACTIONABLE_MAX_LEVEL:
            if not remediation.get("command"):
                print(
                    f"ERROR: Finding '{fid}' Level {level} remediation requires a command",
                    file=sys.stderr,
                )
                errors += 1
        else:
            if not remediation.get("guidance"):
                print(
                    f"ERROR: Finding '{fid}' Level 4 remediation requires guidance",
                    file=sys.stderr,
                )
                errors += 1
            if remediation.get("command"):
                print(
                    f"ERROR: Finding '{fid}' Level 4 remediation must use guidance, not an executable command",
                    file=sys.stderr,
                )
                errors += 1

    placeholder_schema = data.get("placeholder_schema") or {}
    allowed_placeholders = set(placeholder_schema.get("allowed") or [])
    if not allowed_placeholders:
        print(
            "ERROR: Catalog 'placeholder_schema.allowed' is missing or empty.",
            file=sys.stderr,
        )
        errors += 1
    else:
        used_placeholders = set()
        for entry in findings.values():
            for text in entry.get("diagnostics", []):
                used_placeholders.update(re.findall(r"\{([A-Z0-9_]+)\}", text))
            remediation = entry.get("remediation") or {}
            for field_name in ("command", "guidance", "dry_run", "verify"):
                used_placeholders.update(
                    re.findall(
                        r"\{([A-Z0-9_]+)\}", remediation.get(field_name) or ""
                    )
                )

        undeclared = used_placeholders - allowed_placeholders
        if undeclared:
            print(
                f"ERROR: Undeclared placeholders used in catalog: {sorted(undeclared)}",
                file=sys.stderr,
            )
            errors += 1

    if errors:
        return 1

    print(f"Catalog valid: {len(findings)} finding definitions verified.")
    return 0


TOOL_VERSION = "0.7.0"
JSON_SCHEMA_VERSION = "1.0"


def json_finding_payload(finding: Finding, catalog: Dict[str, dict]) -> dict:
    entry = catalog.get(finding.finding_id, {})
    remediation = entry.get("remediation") or {}
    level = remediation_level(remediation) if remediation else None
    command = None

    if remediation and level is not None and level <= ACTIONABLE_MAX_LEVEL:
        resolved = substitute_placeholders(
            remediation.get("command") or "", finding.context
        )
        command = resolved or None

    return {
        "timestamp": finding.timestamp,
        "module": finding.module,
        "severity": finding.severity,
        "id": finding.finding_id,
        "title": entry.get("title", ""),
        "category": entry.get("category", ""),
        "message": finding.message,
        "evidence": finding.evidence,
        "context": dict(sorted(finding.context.items())),
        "actionable": is_actionable(finding, catalog),
        "remediation_level": level,
        "remediation_command": command,
        "investigate_command": f"knownstate investigate {finding.finding_id}",
    }


def json_module_summary(
    findings: List[Finding],
    catalog: Dict[str, dict],
) -> List[dict]:
    modules: List[dict] = []

    for name in sorted({finding.module for finding in findings}):
        module_findings = [f for f in findings if f.module == name]
        counts = compute_counts(module_findings, catalog)
        modules.append(
            {
                "module": name,
                "passed": counts["PASS"],
                "info": counts["INFO"],
                "notice": counts["NOTICE"],
                "warn": counts["WARN"],
                "critical": counts["CRITICAL"],
                "actionable": counts["ACTIONABLE"],
            }
        )

    return modules


def render_json(
    findings_path: Path,
    catalog_path: Path,
    report_path: str,
    command_name: str,
    multi_module: bool = False,
) -> str:
    """Render a deterministic machine-readable snapshot of a saved report."""

    catalog = load_catalog(catalog_path)
    findings = load_findings(findings_path)
    counts = compute_counts(findings, catalog)

    ordered = sorted(
        findings,
        key=lambda f: (-f.rank, f.module, f.finding_id, f.timestamp),
    )

    document = {
        "schema_version": JSON_SCHEMA_VERSION,
        "tool": "knownstate",
        "version": TOOL_VERSION,
        "command": command_name,
        "overall_status": determine_overall_status(counts),
        "counts": {
            "passed": counts["PASS"],
            "info": counts["INFO"],
            "notice": counts["NOTICE"],
            "warn": counts["WARN"],
            "critical": counts["CRITICAL"],
            "actionable": counts["ACTIONABLE"],
        },
        "report_path": report_path,
        "modules": json_module_summary(findings, catalog) if multi_module else [],
        "findings": [json_finding_payload(finding, catalog) for finding in ordered],
    }

    return json.dumps(document, indent=2, ensure_ascii=False)


def main() -> int:
    cli_args = list(sys.argv)
    cli_args.pop(0)

    if not cli_args:
        print(
            "Usage: findings_engine.py (render-module | render-overview | "
            "render-digest | render-json | render-investigate | "
            "get-remediation | validate-catalog) ...",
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

    if command == "render-digest":
        if len(cli_args) < 5:
            print(
                "Usage: findings_engine.py render-digest MODE FINDINGS_FILE "
                "CATALOG_FILE REPORT_PATH TITLE [HINT]",
                file=sys.stderr,
            )
            return 2
        mode = cli_args.pop(0)
        f_path = Path(cli_args.pop(0))
        c_path = Path(cli_args.pop(0))
        report_path = cli_args.pop(0)
        title = cli_args.pop(0)
        hint = cli_args.pop(0) if cli_args else ""
        if mode not in ("compact", "quiet"):
            print(f"Unknown digest mode: {mode}", file=sys.stderr)
            return 2
        print(render_digest(mode, f_path, c_path, report_path, title, hint))
        return 0

    if command == "render-json":
        if len(cli_args) < 4:
            print(
                "Usage: findings_engine.py render-json FINDINGS_FILE "
                "CATALOG_FILE REPORT_PATH COMMAND [--multi-module]",
                file=sys.stderr,
            )
            return 2
        f_path = Path(cli_args.pop(0))
        c_path = Path(cli_args.pop(0))
        report_path = cli_args.pop(0)
        command_name = cli_args.pop(0)
        multi_module = False
        if cli_args:
            option = cli_args.pop(0)
            if option != "--multi-module" or cli_args:
                print(
                    "Usage: findings_engine.py render-json FINDINGS_FILE "
                    "CATALOG_FILE REPORT_PATH COMMAND [--multi-module]",
                    file=sys.stderr,
                )
                return 2
            multi_module = True
        print(
            render_json(
                f_path, c_path, report_path, command_name, multi_module
            )
        )
        return 0

    if command == "render-investigate":
        return render_investigate(cli_args)

    if command == "get-remediation":
        return get_remediation(cli_args)

    if command == "list-finding-ids":
        cat_path = Path(cli_args.pop(0)) if cli_args else DEFAULT_CATALOG_PATH
        catalog = load_catalog(cat_path)
        if not catalog:
            print(f"[FAIL] Diagnostic catalog not found: {cat_path}", file=sys.stderr)
            return 1
        for finding_id in sorted(catalog):
            print(finding_id)
        return 0

    if command == "list-placeholders":
        cat_path = Path(cli_args.pop(0)) if cli_args else DEFAULT_CATALOG_PATH
        if not cat_path.is_file():
            print(f"[FAIL] Diagnostic catalog not found: {cat_path}", file=sys.stderr)
            return 1
        try:
            data = json.loads(cat_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            print(f"ERROR: Invalid JSON in catalog: {exc}", file=sys.stderr)
            return 1
        allowed = (data.get("placeholder_schema") or {}).get("allowed") or []
        if not allowed:
            print("ERROR: Catalog 'placeholder_schema.allowed' is empty.", file=sys.stderr)
            return 1
        for name in allowed:
            print(name)
        return 0

    print(f"Unknown command: {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
