# Source this file from Bash to complete the package-cache commands.
_typelisp_cache_complete() {
    local current=${COMP_WORDS[COMP_CWORD]} previous=${COMP_WORDS[COMP_CWORD-1]}
    local choices= index
    COMPREPLY=()

    if (( COMP_CWORD == 1 )); then
        choices=cache
    elif [[ ${COMP_WORDS[1]} == cache ]]; then
        case $COMP_CWORD:${COMP_WORDS[2]} in
            2:*) choices='location status verify --help -h' ;;
            *:location|*:status|*:verify)
                case $previous in
                    --message-format) choices='human json' ;;
                    --manifest-path)
                        mapfile -t COMPREPLY < <(compgen -f -- "$current")
                        return ;;
                    *)
                        local manifest=--manifest-path format=--message-format
                        for (( index=3; index<COMP_CWORD; index+=2 )); do
                            case ${COMP_WORDS[index]} in
                                --manifest-path) manifest= ;;
                                --message-format) format= ;;
                                *) return ;;
                            esac
                        done
                        choices="$manifest $format"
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
