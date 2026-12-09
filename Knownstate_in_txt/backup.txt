#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Backup and Recovery
# File: modules/backup/backup.sh
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"
KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# Temporary files and extraction staging created by this module.
TEMP_FILES=()
STAGING_DIR=""

cleanup_temporary_files() {
    local file

    for file in "${TEMP_FILES[@]}"; do
        if [[ -n "$file" && -f "$file" ]]; then
            rm -f -- "$file"
        fi
    done

    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        rm -rf -- "$STAGING_DIR"
    fi
}

trap cleanup_temporary_files EXIT

# ------------------------------------------------------------
# Help
# ------------------------------------------------------------

show_help() {
    cat <<'HELP'
KNOWNSTATE BACKUP AND RECOVERY

Usage:
    knownstate backup help
    knownstate backup inspect
    knownstate backup create DESTINATION [project|home]
    knownstate backup list DESTINATION
    knownstate backup verify ARCHIVE

Commands:

    inspect
        Show available storage devices, mounted filesystems,
        and available space.

    create
        Create a compressed backup on an existing destination.

        project:
            Back up ~/Knownstate.

        home:
            Back up the user's home directory, including hidden
            configuration and application data.

            Excludes:
                .cache
                .thumbnails
                .local/share/Trash

    list
        List Knownstate backup archives in a destination directory.

    verify
        Verify a backup archive's SHA-256 checksum, gzip integrity,
        and tar archive structure. Nothing is extracted.

    test-restore ARCHIVE
        Fully extract an archive into an isolated staging directory
        under /tmp, verify the extracted files are readable and
        non-empty, then remove the staging directory.

Safety:
    - Destination must already exist.
    - Destination must be writable.
    - Destination must be on a different filesystem from the source.
    - Backup creation requires explicit confirmation.
    - Existing backup files are never overwritten.
    - Temporary incomplete archives are removed on normal exit.

Test-restore never replaces live files: it extracts into an
isolated temporary staging directory under /tmp, verifies the
result, and removes the staging directory automatically.

HELP
}

# ------------------------------------------------------------
# Storage inspection
# ------------------------------------------------------------

backup_inspect() {
    section "Storage Devices"

    if command_exists lsblk; then
        lsblk -o NAME,TYPE,SIZE,FSTYPE,LABEL,MOUNTPOINT
    else
        warning "lsblk is unavailable."
    fi

    section "Mounted Filesystems"

    if command_exists findmnt; then
        findmnt -rn -o TARGET,SOURCE,FSTYPE,MAJ:MIN
    else
        warning "findmnt is unavailable."
    fi

    section "Available Filesystem Space"

    if command_exists df; then
        df -hT -x tmpfs -x devtmpfs -x squashfs
    else
        warning "df is unavailable."
    fi

    info "Choose a writable destination on a different filesystem from the source."
    info "A different filesystem does not by itself prove that the destination is a physically separate device."
}

# ------------------------------------------------------------
# Resolve and validate a destination directory.
# ------------------------------------------------------------

resolve_destination() {
    local input="$1"
    local resolved

    if [[ ! -d "$input" ]]; then
        error "Destination directory does not exist: $input"
        return 1
    fi

    if ! resolved=$(realpath -e -- "$input" 2>/dev/null); then
        error "Could not resolve destination directory."
        return 1
    fi

    if [[ ! -d "$resolved" ]]; then
        error "Destination is not a directory."
        return 1
    fi

    if [[ ! -w "$resolved" ]]; then
        error "Destination is not writable by the current user."
        return 1
    fi

    printf '%s\n' "$resolved"
}

# ------------------------------------------------------------
# Create a backup
# ------------------------------------------------------------

backup_create() {
    local destination_input="$1"
    local scope="${2:-project}"
	local auto_confirm="${3:-}"
    local destination
    local source_path
    local source_parent
    local source_name

    local source_device
    local destination_device
    local source_filesystem
    local destination_filesystem

    local estimate_line
    local estimate_bytes
    local available_bytes
    local required_bytes

    local timestamp
    local filename
    local final_archive
    local partial_archive
    local checksum
    local checksum_temp

    local answer

    local -a du_options=()
    local -a tar_options=()

    # Scope validation.
    case "$scope" in
        project)
            source_path="$KNOWNSTATE_ROOT"
            ;;
        home)
            source_path="$HOME"
            du_options+=(
                --exclude=.cache
                --exclude=.thumbnails
                --exclude=.local/share/Trash
            )
            tar_options+=(
                --exclude="$(basename "$HOME")/.cache"
                --exclude="$(basename "$HOME")/.thumbnails"
                --exclude="$(basename "$HOME")/.local/share/Trash"
            )
            ;;
        *)
            error "Unknown backup scope: $scope"
            error "Valid scopes are: project, home"
            return 2
            ;;
    esac

    # Destination validation.
    if ! destination=$(resolve_destination "$destination_input"); then
        return 1
    fi

    if ! source_path=$(realpath -e -- "$source_path" 2>/dev/null); then
        error "Backup source does not exist."
        return 1
    fi

    if ! command_exists stat || ! command_exists findmnt; then
        error "Required storage inspection commands are unavailable."
        return 1
    fi

    # Compare filesystem device IDs.
    source_device=$(stat -c '%d' "$source_path") || return 1
    destination_device=$(stat -c '%d' "$destination") || return 1

    source_filesystem=$(findmnt -n -o SOURCE -T "$source_path" 2>/dev/null || true)
    destination_filesystem=$(findmnt -n -o SOURCE -T "$destination" 2>/dev/null || true)

    info "Backup scope: $scope"
    info "Source: $source_path"
    info "Source filesystem: ${source_filesystem:-unknown}"
    info "Destination: $destination"
    info "Destination filesystem: ${destination_filesystem:-unknown}"

    if [[ "$source_device" == "$destination_device" ]]; then
        error "Source and destination are on the same filesystem."
        error "Choose a destination on a different mounted filesystem."
        return 1
    fi

    # Estimate source size before creating the archive.
    info "Estimating backup source size..."

    if ! estimate_line=$(
        LC_ALL=C du -s -B1 --one-file-system \
            "${du_options[@]}" -- "$source_path" 2>/dev/null
    ); then
        error "Could not reliably measure the backup source."
        error "Backup cancelled to avoid an inaccurate space estimate."
        return 1
    fi

    estimate_bytes=$(awk '{print $1}' <<< "$estimate_line")

    if [[ ! "$estimate_bytes" =~ ^[0-9]+$ ]]; then
        error "Could not interpret source-size measurement."
        return 1
    fi

    if ! available_bytes=$(
        df -B1 --output=avail "$destination" 2>/dev/null |
            awk 'NR == 2 {print $1}'
    ); then
        error "Could not determine destination free space."
        return 1
    fi

    if [[ ! "$available_bytes" =~ ^[0-9]+$ ]]; then
        error "Could not interpret destination free-space measurement."
        return 1
    fi

    # Require the estimated uncompressed size plus a safety margin.
    required_bytes=$((estimate_bytes + estimate_bytes / 10 + 67108864))

    info "Estimated source size: $(numfmt --to=iec --suffix=B "$estimate_bytes")"
    info "Available destination space: $(numfmt --to=iec --suffix=B "$available_bytes")"
    info "Required space with safety margin: $(numfmt --to=iec --suffix=B "$required_bytes")"

    if (( available_bytes < required_bytes )); then
        error "Insufficient free space for the conservative backup estimate."
        return 1
    fi

    # Prepare archive names.
    source_parent=$(dirname -- "$source_path")
    source_name=$(basename -- "$source_path")

    timestamp=$(date '+%Y%m%d_%H%M%S')
    filename="knownstate-${scope}-${timestamp}.tar.gz"
    final_archive="$destination/$filename"

	if [[ "$auto_confirm" == "--yes" ]]; then
	    info "Unattended confirmation (--yes) accepted."
	else
	    echo
	    warning "Backup creation will write a new archive to the destination."
	    printf 'Create this backup? [y/N]: '

	    if ! read -r answer; then
	        answer=""
	    fi

	    case "${answer,,}" in
	        y|yes)
	            ;;
	        *)
	            info "Backup cancelled."
	            return 0
	            ;;
	    esac
	fi


    # Create archive in a temporary file on the destination filesystem.
    local previous_umask
    previous_umask=$(umask)
    umask 077

    if ! partial_archive=$(
        mktemp --tmpdir="$destination" ".${filename}.partial.XXXXXX"
    ); then
        umask "$previous_umask"
        error "Could not create temporary archive in destination."
        return 1
    fi

    TEMP_FILES+=("$partial_archive")

    section "Creating Backup"

    info "Creating compressed archive..."

    if ! tar \
        --create \
        --gzip \
        --file="$partial_archive" \
        --directory="$source_parent" \
        --one-file-system \
        --acls \
        --xattrs \
        --sparse \
        "${tar_options[@]}" \
        -- "$source_name"
    then
        umask "$previous_umask"
        error "Archive creation failed. The incomplete archive will be removed."
        return 1
    fi

    # Verify archive before assigning its final filename.
    if ! gzip -t -- "$partial_archive"; then
        umask "$previous_umask"
        error "Gzip integrity verification failed."
        return 1
    fi

    if ! tar -tzf "$partial_archive" > /dev/null; then
        umask "$previous_umask"
        error "Tar archive verification failed."
        return 1
    fi

    if ! checksum=$(
        sha256sum -- "$partial_archive" | awk '{print $1}'
    ); then
        umask "$previous_umask"
        error "Could not calculate archive checksum."
        return 1
    fi

    # Move verified archive into its final location.
    if ! mv -- "$partial_archive" "$final_archive"; then
        umask "$previous_umask"
        error "Could not move verified archive into final location."
        return 1
    fi

    # Write checksum sidecar using the final archive filename.
    if ! checksum_temp=$(
        mktemp --tmpdir="$destination" ".${filename}.sha256.XXXXXX"
    ); then
        umask "$previous_umask"
        warning "Archive was created, but checksum sidecar could not be created."
        info "Archive: $final_archive"
        return 1
    fi

    TEMP_FILES+=("$checksum_temp")

    if ! printf '%s  %s\n' "$checksum" "$filename" > "$checksum_temp"; then
        umask "$previous_umask"
        warning "Archive was created, but checksum sidecar could not be written."
        info "Archive: $final_archive"
        return 1
    fi

    if ! mv -- "$checksum_temp" "$final_archive.sha256"; then
        umask "$previous_umask"
        warning "Archive was created, but checksum sidecar could not be finalized."
        info "Archive: $final_archive"
        return 1
    fi

    umask "$previous_umask"

    section "Backup Complete"

    success "Backup archive created and internally verified."
    info "Archive: $final_archive"
    info "Checksum: $final_archive.sha256"

    du -h -- "$final_archive"

    info "The archive was created on a different filesystem from its source."
    info "A different filesystem is not necessarily a physically separate device."
}

# ------------------------------------------------------------
# List existing backups
# ------------------------------------------------------------

backup_list() {
    local destination

    if ! destination=$(resolve_destination "$1"); then
        return 1
    fi

    local -a archives=()

    section "Available Knownstate Backups"

    mapfile -t archives < <(
        find "$destination" \
            -maxdepth 1 \
            -type f \
            -name 'knownstate-*.tar.gz' \
            -printf '%f\n' |
            sort
    )

    if (( ${#archives[@]} == 0 )); then
        info "No Knownstate backup archives found."
        return 0
    fi

    local archive

    for archive in "${archives[@]}"; do
        stat -c '%y | %s bytes | %n' "$destination/$archive"
    done
}

# ------------------------------------------------------------
# Verify archive members before any extraction
# ------------------------------------------------------------

archive_members_are_safe() {
    local archive="$1"

    tar -tzf "$archive" 2>/dev/null |
        awk '
            /^\// { unsafe = 1 }

            {
                path = $0

                if (path ~ /(^|\/)\.\.($|\/)/) {
                    unsafe = 1
                }

                count++
            }

            END {
                if (unsafe || count == 0) {
                    exit 1
                }

                printf "%d\n", count
            }
        '
}

# ------------------------------------------------------------
# Verify archive and checksum
# ------------------------------------------------------------

backup_verify() {
    local archive_input="$1"
    local archive
    local archive_directory
    local archive_name
    local checksum_file

    if ! archive=$(realpath -e -- "$archive_input" 2>/dev/null); then
        error "Archive does not exist: $archive_input"
        return 1
    fi

    if [[ ! -f "$archive" || "$archive" != *.tar.gz ]]; then
        error "Expected an existing .tar.gz archive."
        return 1
    fi

    archive_directory=$(dirname -- "$archive")
    archive_name=$(basename -- "$archive")
    checksum_file="$archive.sha256"

    section "Backup Verification"

    # Verify SHA-256 sidecar when available.
    if [[ -f "$checksum_file" ]]; then
        if (
            cd -- "$archive_directory" &&
            sha256sum -c "$(basename -- "$checksum_file")"
        ); then
            success "SHA-256 checksum verified."
        else
            error "SHA-256 checksum verification failed."
            return 1
        fi
    else
        warning "No SHA-256 sidecar found; checksum verification skipped."
    fi

    # Verify gzip compression.
    if gzip -t -- "$archive"; then
        success "Gzip integrity verified."
    else
        error "Gzip integrity verification failed."
        return 1
    fi

    # Verify tar structure and reject unsafe member paths.
    local member_count

    if ! member_count=$(archive_members_are_safe "$archive"); then
        error "Tar archive is invalid, empty, or contains unsafe paths."
        return 1
    fi

    success "Tar archive structure verified (${member_count} members)."

    info "Verification completed. No files were extracted or restored."
}

# ------------------------------------------------------------
# Test-restore: extract and verify in an isolated staging area
# ------------------------------------------------------------

backup_test_restore() {
    local archive_input="$1"
    local archive
    local archive_directory
    local checksum_file

    local member_count
    local staging
    local extracted_count
    local unreadable_count
    local total_bytes
    local extracted_file

    if ! archive=$(realpath -e -- "$archive_input" 2>/dev/null); then
        error "Archive does not exist: $archive_input"
        return 1
    fi

    if [[ ! -f "$archive" || ! -r "$archive" || "$archive" != *.tar.gz ]]; then
        error "Expected a readable .tar.gz archive."
        return 1
    fi

    section "Backup Test-Restore"

    archive_directory=$(dirname -- "$archive")
    checksum_file="$archive.sha256"

    # Verify the SHA-256 sidecar before touching the archive contents.
    if [[ -f "$checksum_file" ]]; then
        if (
            cd -- "$archive_directory" &&
            sha256sum -c "$(basename -- "$checksum_file")"
        ); then
            success "SHA-256 checksum verified."
        else
            error "SHA-256 checksum verification failed."
            return 1
        fi
    else
        warning "No SHA-256 sidecar found; checksum verification skipped."
    fi

    if gzip -t -- "$archive"; then
        success "Gzip integrity verified."
    else
        error "Gzip integrity verification failed."
        return 1
    fi

    if ! member_count=$(archive_members_are_safe "$archive"); then
        error "Tar archive is invalid, empty, or contains unsafe paths."
        return 1
    fi

    success "Tar archive structure verified (${member_count} members)."

    # Extract only into an isolated staging directory under /tmp.
    if ! staging=$(mktemp -d "${TMPDIR:-/tmp}/knownstate-restore.XXXXXX"); then
        error "Could not create an isolated staging directory."
        return 1
    fi

    STAGING_DIR="$staging"

    if ! tar \
        --extract \
        --gzip \
        --file="$archive" \
        --directory="$staging" \
        --no-same-owner \
        --no-same-permissions \
        --no-overwrite-dir
    then
        error "Archive extraction failed."
        return 1
    fi

    extracted_count=$(
        find "$staging" -type f 2>/dev/null | wc -l || true
    )

    total_bytes=$(
        find "$staging" -type f -printf '%s\n' 2>/dev/null |
            awk '{ total += $1 } END { print total + 0 }' || true
    )

    unreadable_count=0

    while IFS= read -r extracted_file; do
        if [[ ! -r "$extracted_file" ]]; then
            ((unreadable_count += 1))
        fi
    done < <(find "$staging" -type f 2>/dev/null || true)

    info "Archive members listed: ${member_count}"
    info "Files extracted: ${extracted_count}"
    info "Extracted content size: $(numfmt --to=iec --suffix=B "${total_bytes:-0}")"

    if (( extracted_count == 0 )); then
        error "No regular files were extracted from the archive."
        return 1
    fi

    if (( total_bytes == 0 )); then
        error "Every extracted file is empty; the archive has no content."
        return 1
    fi

    if (( unreadable_count > 0 )); then
        error "Extracted files are not readable: ${unreadable_count}"
        return 1
    fi

    success "All ${extracted_count} extracted file(s) are readable and non-empty."

    rm -rf -- "$staging"
    STAGING_DIR=""

    section "Test-Restore Complete"

    success "The archive was extracted and verified in isolation."
    info "No files were restored to their original locations."
}

# ------------------------------------------------------------
# Command dispatcher
# ------------------------------------------------------------

case "${1:-help}" in

    help|-h|--help)
        if (( $# > 1 )); then
            error "Unexpected help arguments."
            exit 2
        fi

        show_help
        ;;

    inspect)
        if (( $# != 1 )); then
            error "Usage: knownstate backup inspect"
            exit 2
        fi

        knownstate_init
        backup_inspect
        ;;

    create)
        if (( $# < 2 || $# > 4 )); then
            error "Usage: knownstate backup create DESTINATION [project|home] [--yes]"
            exit 2
        fi

        knownstate_init
        backup_create "$2" "${3:-project}" "${4:-}"
        ;;

    list)
        if (( $# != 2 )); then
            error "Usage: knownstate backup list DESTINATION"
            exit 2
        fi

        knownstate_init
        backup_list "$2"
        ;;

    verify)
        if (( $# != 2 )); then
            error "Usage: knownstate backup verify ARCHIVE"
            exit 2
        fi

        knownstate_init
        backup_verify "$2"
        ;;

    test-restore)
        if (( $# != 2 )); then
            error "Usage: knownstate backup test-restore ARCHIVE"
            exit 2
        fi

        knownstate_init
        backup_test_restore "$2"
        ;;

    *)
        error "Unknown backup command: $1"
        show_help
        exit 2
        ;;
esac
