# Source this file from Bash to complete the package-cache commands.
_typelisp_cache_complete() {
    local current=${COMP_WORDS[COMP_CWORD]} previous=${COMP_WORDS[COMP_CWORD-1]}
    local choices= index
    COMPREPLY=()

    if (( COMP_CWORD == 1 )); then
        choices=cache
    elif [[ ${COMP_WORDS[1]} == cache ]]; then
        case $COMP_CWORD:${COMP_WORDS[2]} in
            2:*) choices='location status verify prune restore purge --help -h' ;;
            *:location|*:status|*:verify|*:prune)
                case $previous in
                    --message-format) choices='human json' ;;
                    --manifest-path)
                        mapfile -t COMPREPLY < <(compgen -f -- "$current")
                        return ;;
                    *)
                        local manifest=--manifest-path format=--message-format apply=
                        [[ ${COMP_WORDS[2]} == prune ]] && apply=--apply
                        index=3
                        while (( index < COMP_CWORD )); do
                            case ${COMP_WORDS[index]} in
                                --manifest-path) manifest= ;;
                                --message-format) format= ;;
                                --apply)
                                    [[ -n $apply ]] || return
                                    apply=
                                    index=$((index + 1))
                                    continue
                                    ;;
                                *) return ;;
                            esac
                            index=$((index + 2))
                        done
                        choices="$manifest $format $apply"
                        if (( COMP_CWORD == 3 )); then
                            choices+=' --help -h'
                        fi
                        ;;
                esac
                ;;
        esac
    fi

    mapfile -t COMPREPLY < <(compgen -W "$choices" -- "$current")
}

complete -o bashdefault -o default -o filenames -F _typelisp_cache_complete typelisp
