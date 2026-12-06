#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Plain-Text Mirror & Repository Tree Sync
# File: scripts/sync_txt_mirror.sh
# Version: 0.7.0
# Mirrors every tracked shell, Python, JSON, config and markdown
# file (plus the sysmaint entrypoint) into
# SystemMaintenance_in_txt/ as .txt files, prunes stale mirrors,
# and regenerates docs/SystemMaintenance_Tree.txt together with
# its mirror copy.
# Volatile runtime artifacts (snapshots/, reports/, logs/,
# backups/) are never mirrored, so ordinary audit runs cannot
# cause mirror drift.
# Usage: scripts/sync_txt_mirror.sh [--check]
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

MIRROR_DIR="$SYSMAINT_ROOT/SystemMaintenance_in_txt"
TREE_FILE="$SYSMAINT_ROOT/docs/SystemMaintenance_Tree.txt"
MIRROR_TREE_FILE="$MIRROR_DIR/SystemMaintenance_Tree.txt"

# Created on demand at runtime; named here so the committed tree is
# identical before and after the first audit run on a fresh checkout.
RUNTIME_DIRS=(backups logs reports snapshots)

# Runtime artifacts are rewritten by ordinary audits and are not tracked;
# this guard keeps them out of the mirror even if one is ever force-added.
VOLATILE_PATHS='^(snapshots|reports|logs|backups)/'

declare -A MIRROR_SOURCES=()

CHECK_ONLY=0
UPDATED_MIRRORS=0
PRUNED_MIRRORS=0

if (( $# > 1 )); then
    printf 'Usage: %s [--check]\n' "$0" >&2
    exit 2
fi

case "${1:-}" in
    "")
        ;;
    --check)
        CHECK_ONLY=1
        ;;
    *)
        printf 'Usage: %s [--check]\n' "$0" >&2
        exit 2
        ;;
esac

source "$SYSMAINT_ROOT/lib/common.sh"

collect_mirror_sources() {
    local relative name stem

    if ! git -C "$SYSMAINT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        error "Not a Git work tree: $SYSMAINT_ROOT"
        return 1
    fi

    while IFS= read -r -d '' relative; do
        if [[ "$relative" =~ $VOLATILE_PATHS ]]; then
            continue
        fi

        # A file deleted from the working tree is not a mirror source, so
        # the tree matches the commit that removes it (Git still lists it
        # until that deletion is staged).
        if [[ ! -f "$SYSMAINT_ROOT/$relative" ]]; then
            continue
        fi

        name="${relative##*/}"
        stem="${name%.*}"

        if [[ -n "${MIRROR_SOURCES[$stem]:-}" ]]; then
            error "Mirror name collision: ${MIRROR_SOURCES[$stem]} and $relative both map to $stem.txt"
            return 1
        fi

        MIRROR_SOURCES["$stem"]="$relative"
    done < <(git -C "$SYSMAINT_ROOT" ls-files -z -- \
        '*.sh' '*.bash' '*.py' '*.json' '*.conf' '*.md' 'sysmaint')
}

sync_mirrors() {
    local stem source target

    mkdir -p "$MIRROR_DIR"

    if (( ${#MIRROR_SOURCES[@]} == 0 )); then
        return 0
    fi

    while IFS= read -r stem; do
        source="$SYSMAINT_ROOT/${MIRROR_SOURCES[$stem]}"
        target="$MIRROR_DIR/$stem.txt"

        if [[ -f "$target" ]] && cmp -s "$source" "$target"; then
            continue
        fi

        if (( CHECK_ONLY )); then
            error "Mirror drift: ${MIRROR_SOURCES[$stem]} != ${target#"$SYSMAINT_ROOT"/}"
            return 1
        fi

        if ! cp -- "$source" "$target"; then
            error "Unable to mirror ${MIRROR_SOURCES[$stem]} -> ${target#"$SYSMAINT_ROOT"/}"
            return 1
        fi

        info "Mirrored ${MIRROR_SOURCES[$stem]} -> ${target#"$SYSMAINT_ROOT"/}"
        UPDATED_MIRRORS=$((UPDATED_MIRRORS + 1))
    done < <(printf '%s\n' "${!MIRROR_SOURCES[@]}" | LC_ALL=C sort)
}

prune_stale_mirrors() {
    local target stem

    for target in "$MIRROR_DIR"/*.txt; do
        [[ -e "$target" ]] || continue

        stem="${target##*/}"
        stem="${stem%.txt}"

        [[ "$stem" == "SystemMaintenance_Tree" ]] && continue
        [[ -n "${MIRROR_SOURCES[$stem]:-}" ]] && continue

        if (( CHECK_ONLY )); then
            error "Stale mirror: ${target#"$SYSMAINT_ROOT"/} has no tracked source"
            return 1
        fi

        rm -f -- "$target"
        notice "Pruned stale mirror: ${target#"$SYSMAINT_ROOT"/}"
        PRUNED_MIRRORS=$((PRUNED_MIRRORS + 1))
    done
}

tree_sources() {
    local stem relative

    while IFS= read -r -d '' relative; do
        [[ -f "$SYSMAINT_ROOT/$relative" ]] || continue
        printf '%s\n' "$relative"
    done < <(git -C "$SYSMAINT_ROOT" ls-files -z)

    for stem in "${!MIRROR_SOURCES[@]}"; do
        printf '%s\n' "SystemMaintenance_in_txt/$stem.txt"
    done

    printf '%s\n' "scripts/sync_txt_mirror.sh"
    printf '%s/\n' "${RUNTIME_DIRS[@]}"
}

generate_tree() {
    local list_file generated status=0

    list_file=$(mktemp "/tmp/sysmaint_tree_sources.XXXXXX") || return 1
    generated=$(mktemp "/tmp/sysmaint_tree.XXXXXX") || {
        rm -f -- "$list_file"
        return 1
    }

    if ! tree_sources > "$list_file"; then
        rm -f -- "$list_file" "$generated"
        error "Unable to enumerate tracked files for the repository tree"
        return 1
    fi

    if ! python3 - "$SYSMAINT_ROOT" "$list_file" > "$generated" <<'PY'
import sys
from pathlib import Path


class Node:
    __slots__ = ("dirs", "files")

    def __init__(self):
        self.dirs = {}
        self.files = set()


tree = Node()

for raw in Path(sys.argv[2]).read_text(encoding="utf-8").splitlines():
    entry = raw.strip()
    if not entry:
        continue
    if entry.endswith("/"):
        node = tree
        for part in entry.rstrip("/").split("/"):
            node = node.dirs.setdefault(part, Node())
        continue
    parts = entry.split("/")
    node = tree
    for part in parts[:-1]:
        node = node.dirs.setdefault(part, Node())
    node.files.add(parts[-1])


def render(node, prefix, lines):
    names = sorted([*node.dirs, *node.files])
    for index, name in enumerate(names):
        leaf = index == len(names) - 1
        branch = "└── " if leaf else "├── "
        if name in node.files:
            lines.append(f"{prefix}{branch}{name}")
        else:
            lines.append(f"{prefix}{branch}{name}/")
            render(node.dirs[name], prefix + ("    " if leaf else "│   "), lines)


def count(node):
    directories = len(node.dirs)
    files = len(node.files)
    for child in node.dirs.values():
        child_dirs, child_files = count(child)
        directories += child_dirs
        files += child_files
    return directories, files


lines = [Path(sys.argv[1]).name]
render(tree, "", lines)
directories, files = count(tree)
lines.append("")
lines.append(f"{directories} directories, {files} files")
sys.stdout.write("\n".join(lines) + "\n")
PY
    then
        rm -f -- "$list_file" "$generated"
        error "Unable to render the repository tree"
        return 1
    fi

    rm -f -- "$list_file"
    mkdir -p "$SYSMAINT_ROOT/docs"

    if cmp -s "$generated" "$TREE_FILE"; then
        (( CHECK_ONLY )) || success "Regenerated docs/SystemMaintenance_Tree.txt"
    elif (( CHECK_ONLY )); then
        error "Tree drift: docs/SystemMaintenance_Tree.txt is out of date"
        status=1
    else
        cp -- "$generated" "$TREE_FILE"
        success "Regenerated docs/SystemMaintenance_Tree.txt"
    fi

    if cmp -s "$TREE_FILE" "$MIRROR_TREE_FILE"; then
        (( CHECK_ONLY )) || success "Synced SystemMaintenance_in_txt/SystemMaintenance_Tree.txt"
    elif (( CHECK_ONLY )); then
        error "Tree drift: SystemMaintenance_in_txt/SystemMaintenance_Tree.txt is out of date"
        status=1
    else
        cp -- "$TREE_FILE" "$MIRROR_TREE_FILE"
        success "Synced SystemMaintenance_in_txt/SystemMaintenance_Tree.txt"
    fi

    rm -f -- "$generated"
    return "$status"
}

section "SYSMAINT Plain-Text Mirror & Tree Sync"

if ! collect_mirror_sources; then
    exit 1
fi

if (( CHECK_ONLY )); then
    info "Checking ${#MIRROR_SOURCES[@]} tracked source mirrors (--check)"
else
    info "Mirroring ${#MIRROR_SOURCES[@]} tracked source files into SystemMaintenance_in_txt/"
fi

status=0
sync_mirrors || status=1
prune_stale_mirrors || status=1
generate_tree || status=1

if (( status != 0 )); then
    error "Plain-text mirror or repository tree is stale (run bash scripts/sync_txt_mirror.sh)"
    exit 1
fi

if (( CHECK_ONLY )); then
    success "Plain-text mirror and repository tree are in sync (${#MIRROR_SOURCES[@]} mirrors)"
else
    success "Mirror sync complete (${#MIRROR_SOURCES[@]} mirrors, ${UPDATED_MIRRORS} updated, ${PRUNED_MIRRORS} pruned)"
fi
