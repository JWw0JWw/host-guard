---
name: Feature request
about: Suggest an improvement for Knownstate
title: "[Feature] "
labels: enhancement
---

## Problem

<!-- What is hard, slow, or missing today? Name the command or report if it exists. -->

## Proposed change

<!--
Describe the smallest change that solves the problem. Keep the project
constraints in mind: Bash plus the Python 3 standard library only, no new
runtime dependencies, and read-only audits by default.
-->

## Area

<!-- Tick the parts this touches. -->

- [ ] CLI command or flag
- [ ] Report module (overview, health, boot, network, storage, hardware, security, packages, diagnostics, maintenance, investigate)
- [ ] Finding catalog entry (`KNOWNSTATE_*` ID)
- [ ] Scheduled report timer or desktop notification
- [ ] Report retention or configuration setting
- [ ] Backup or duplicate scan
- [ ] Documentation
- [ ] Other:

## Safety impact

<!--
Does the request change system state, need root, or write outside the checkout?
If yes, say which remediation tier (Level 1 safe automatic, Level 2 interactive
cleanup, Level 3 guided, Level 4 manual only) it should belong to.
Routine audits must stay read-only with no `sudo` prompt.
-->

## Alternatives considered

<!-- Any other approach, workaround, or tool you already tried. -->

## Additional context

<!-- Sample output, related finding IDs, or links. Remove personal data first. -->
