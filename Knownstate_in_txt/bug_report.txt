---
name: Bug report
about: Report a reproducible problem with a Knownstate command
title: "[Bug] "
labels: bug
---

## Summary

<!-- One or two sentences: what you expected, and what happened instead. -->

## Environment

- Ubuntu or Debian version: <!-- e.g. Ubuntu 24.04 LTS (output of `lsb_release -ds`) -->
- Kernel version: <!-- output of `uname -r` -->
- Shell: <!-- output of `echo "$SHELL"` -->
- How Knownstate is installed: <!-- ./scripts/install.sh, direct checkout, or source archive -->

## Version

```text
$ knownstate --version
<!-- paste the output here -->
```

## Command run

```bash
<!-- paste the exact command, with all flags -->
```

## Output

```text
<!-- paste the terminal output, including the compact digest or the --full report -->
```

## Report or log (sanitized)

<!--
Paste or attach the saved report from `reports/` and the relevant lines from
`logs/knownstate.log`.

Sanitize first. Remove or replace:
- usernames and home directory paths
- hostnames and IP addresses
- mount UUIDs and disk serial numbers
- file names you do not want public

Knownstate has no telemetry. Nothing is sent unless you paste it here.
-->

## Steps to reproduce

1.
2.
3.

## Additional context

<!-- Timer, notification, or headless/SSH session involved? Anything else that helps. -->
