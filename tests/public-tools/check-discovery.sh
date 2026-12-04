#!/usr/bin/env bash
# Check the installed tool against the published page and shell APIs.
set -eu
compiler=$1
root=$2
work=$3

"$compiler" reference markdown > "$work/reference.md"
"$compiler" reference man > "$work/reference.1"
tr -d '\r' < "$root/docs/command-reference.md" > "$work/site.md"
cmp "$work/reference.md" "$work/site.md"

"$compiler" --help 2> "$work/help.txt"
awk '/^Commands:/{on=1; next} /^$/{on=0} on{print $2}' "$work/help.txt" > "$work/commands"
"$compiler" __complete --prefix= | sed '/^-/d' > "$work/candidates"
cmp "$work/commands" "$work/candidates"
while read -r cmd; do
    "$compiler" "$cmd" --help 2> "$work/actual"
    "$compiler" help "$cmd" 2> "$work/topic"
    cmp "$work/topic" "$work/actual"
    awk -v cmd="$cmd" '
        $0 == "## typelisp " cmd {found=1; next}
        found && /^```text$/ {body=1; next}
        body && /^```$/ {exit}
        body {print}
    ' "$work/reference.md" > "$work/section"
    cmp "$work/actual" "$work/section"
    awk -v cmd="$cmd" '
        $0 == ".SH " cmd {found=1; next}
        found && /^\.nf$/ {body=1; next}
        body && /^\.fi$/ {exit}
        body {print}
    ' "$work/reference.1" > "$work/section"
    cmp "$work/actual" "$work/section"
done < "$work/commands"

for shell in bash zsh fish powershell; do
    "$compiler" completions "$shell" > "$work/adapter.$shell"
    "$compiler" completions "$shell" > "$work/repeated"
    cmp "$work/adapter.$shell" "$work/repeated"
done

typelisp() { "$compiler" "$@"; }
source "$work/adapter.bash"
COMP_WORDS=(typelisp build --target win)
COMP_CWORD=3
_typelisp_complete
[[ "${COMPREPLY[*]}" = windows-x86_64 ]]
COMP_WORDS=(typelisp run program.tl -- "")
COMP_CWORD=4
_typelisp_complete
[[ "${#COMPREPLY[@]}" = 0 ]]

# Let Readline split the word and insert the reply, then inspect the argv
# of the completed command. A doubled or missing "embedded:" fails the cmp.
printf '%s\n' \
    'typelisp() { if [[ $1 = __complete ]]; then "$compiler" "$@"; else printf "%s\n" "$@"; fi; }' \
    'source "$adapter"' \
    $'typelisp inspect embedded:st\t' \
    'exit' |
    env compiler="$compiler" adapter="$work/adapter.bash" INPUTRC=/dev/null HISTFILE=/dev/null \
        bash --noprofile --norc -i > "$work/bash-reply" 2> "$work/bash-session"
printf '%s\n' inspect embedded:stdlib.tlci > "$work/expected"
cmp "$work/bash-reply" "$work/expected"

# Exercise other native shells when present on the host. A function passes
# the precise compiler path even when another version is installed in PATH.
if command -v fish >/dev/null; then
    fish --no-config -c '
        set -g compiler $argv[1]
        function typelisp; command $compiler $argv; end
        source $argv[2]
        complete -C "typelisp clean --message-format "
    ' "$compiler" "$work/adapter.fish" > "$work/fish-reply"
    printf 'human\njson\n' > "$work/expected"
    cmp "$work/fish-reply" "$work/expected"
fi
if command -v zsh >/dev/null; then
    zsh -f -c '
        compiler=$1
        typelisp() { "$compiler" "$@"; }
        compdef() { :; }
        compadd() { shift; print -rl -- "$@"; }
        source "$2"
        words=(typelisp build --target win)
        CURRENT=4 PREFIX=win
        _typelisp
    ' _ "$compiler" "$work/adapter.zsh" > "$work/zsh-reply"
    printf 'windows-x86_64\n' > "$work/expected"
    cmp "$work/zsh-reply" "$work/expected"
fi
if command -v pwsh >/dev/null; then
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) binary=typelisp.exe ;;
        *) binary=typelisp ;;
    esac
    mkdir -p "$work/pwsh-bin"
    cp "$compiler" "$work/pwsh-bin/$binary"
    cp "$work/adapter.powershell" "$work/adapter.ps1"
    (
        cd "$work"
        export PATH="$PWD/pwsh-bin:$PATH"
        pwsh -NoProfile -Command '
            . ./adapter.ps1
            $line = "typelisp build --target win"
            (TabExpansion2 $line $line.Length).CompletionMatches.CompletionText
        '
    ) > "$work/pwsh-reply"
    tr -d '\r' < "$work/pwsh-reply" > "$work/pwsh-words"
    printf 'windows-x86_64\n' > "$work/expected"
    cmp "$work/pwsh-words" "$work/expected"
fi
