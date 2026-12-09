#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Bash Completion
# File: scripts/knownstate-completion.bash
# Version: 0.8.0
# Static completion only: no filesystem scans or command execution.
# Source this file, or let bash-completion load the installed symlink.
# ============================================================

_knownstate() {
    local cur prev commands reports actions
    local timer_actions backup_actions maintenance_actions

    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    commands="help version test selftest health boot network storage \
hardware duplicates backup security packages diagnostics doctor timer \
maintenance log overview trends changes investigate"
    reports="overview health boot network storage security packages \
maintenance hardware duplicates"
    timer_actions="status enable disable interval reset notify help"
    backup_actions="help inspect create list verify test-restore"
    maintenance_actions="audit clean-cache autoremove journal-clean temp-clean \
clean-reports update-index upgrade help"

    case "$prev" in
        timer)
            if (( COMP_CWORD == 2 )); then
                COMPREPLY=( $(compgen -W "$timer_actions" -- "$cur") )
                return 0
            fi
            ;;
        enable|disable|interval|reset)
            COMPREPLY=( $(compgen -W "$reports" -- "$cur") )
            return 0
            ;;
        notify)
            COMPREPLY=( $(compgen -W "on off status" -- "$cur") )
            return 0
            ;;
        backup)
            if (( COMP_CWORD == 2 )); then
                COMPREPLY=( $(compgen -W "$backup_actions" -- "$cur") )
                return 0
            fi
            ;;
        maintenance)
            if (( COMP_CWORD == 2 )); then
                COMPREPLY=( $(compgen -W "$maintenance_actions --json --full --quiet --notify" -- "$cur") )
                return 0
            fi
            ;;
        overview)
            COMPREPLY=( $(compgen -W "diff run help" -- "$cur") )
            return 0
            ;;
        doctor)
            COMPREPLY=( $(compgen -W "help" -- "$cur") )
            return 0
            ;;
        duplicates)
            COMPREPLY=( $(compgen -W "--clean --progress --json --full --quiet --notify help" -- "$cur") )
            return 0
            ;;
        health|boot|network|storage|hardware|security|packages|diagnostics|investigate)
            COMPREPLY=( $(compgen -W "--json --full --quiet --notify help" -- "$cur") )
            return 0
            ;;
        maintenance)
            if (( COMP_CWORD == 2 )); then
                COMPREPLY=( $(compgen -W "$maintenance_actions --json --full --quiet --notify" -- "$cur") )
                return 0
            fi
            ;;
    esac

    COMPREPLY=( $(compgen -W "$commands" -- "$cur") )
    return 0
}

complete -F _knownstate knownstate
complete -F _knownstate sysmaint
