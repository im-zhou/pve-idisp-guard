# SPDX-License-Identifier: GPL-2.0-only
# Bash completion for the public management commands.
_idisp_ctl() {
    local cur=${COMP_WORDS[COMP_CWORD]} action=${COMP_WORDS[1]}
    local actions='status check prepare activate re-enroll enable disable inhibit unlock hardware-check dkms-install dkms-status dkms-remove driver-update'
    local config_dir=/opt/pve-idisp-guard/config file id options
    COMPREPLY=()
    if (( COMP_CWORD == 1 )); then
        options="$actions help"
        [[ $cur != -* ]] || options='-h --help -v --version'
        mapfile -t COMPREPLY < <(compgen -W "$options" -- "$cur")
    elif [[ $action == help && $COMP_CWORD == 2 ]]; then
        mapfile -t COMPREPLY < <(compgen -W "$actions" -- "$cur")
    elif [[ " $actions " != *" $action "* ]]; then
        return 0
    elif [[ $action == driver-update ]]; then
        case "$COMP_CWORD:${COMP_WORDS[2]}" in
            2:*) options='--force --check -h --help' ;;
            3:--force) options=--check ;;
            3:--check) options=--force ;;
            *) return 0 ;;
        esac
        mapfile -t COMPREPLY < <(compgen -W "$options" -- "$cur")
    elif [[ $action == hardware-check ]]; then
        (( COMP_CWORD == 2 )) || return 0
        mapfile -t COMPREPLY < <(compgen -W '-h --help' -- "$cur")
    elif [[ $action == dkms-* ]]; then
        (( COMP_CWORD == 2 )) || return 0
        options='-h --help'
        if [[ $cur == -* ]]; then
            mapfile -t COMPREPLY < <(compgen -W "$options" -- "$cur")
        elif [[ $action == dkms-install ]]; then
            compopt -o filenames
            mapfile -t COMPREPLY < <(compgen -d -- "$cur")
        elif [[ $action == dkms-remove ]]; then
            for file in /opt/pve-idisp-guard/src/pve-idisp-guard-"$cur"*; do
                [[ -d $file && ! -L $file ]] || continue
                id=${file##*/pve-idisp-guard-}
                [[ $id =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || continue
                COMPREPLY+=("$id")
            done
        fi
    elif (( COMP_CWORD == 2 )); then
        if [[ $cur == -* ]]; then
            mapfile -t COMPREPLY < <(compgen -W '-h --help' -- "$cur")
        elif [[ $cur =~ ^[0-9]*$ ]]; then
            # Read names only. Never source a VM configuration or run a control command.
            for file in "$config_dir"/"$cur"*.conf; do
                [[ -f $file && ! -L $file ]] || continue
                id=${file##*/}
                [[ $id =~ ^[1-9][0-9]{2,5}\.conf$ ]] || continue
                COMPREPLY+=("${id%.conf}")
            done
        else
            compopt -o filenames
            mapfile -t COMPREPLY < <(compgen -f -- "$cur")
        fi
    elif (( COMP_CWORD == 3 )); then
        case $action in
            activate) options=--replace-hook ;;
            unlock) options=--reset-budget ;;
            *) return 0 ;;
        esac
        mapfile -t COMPREPLY < <(compgen -W "$options" -- "$cur")
    fi
}
complete -F _idisp_ctl idisp-ctl
