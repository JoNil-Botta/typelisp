#!/usr/bin/env sh
# git-http-fixture.sh - serve bare Git repositories to package fetch
# transcripts over loopback smart HTTP (#7081). The compiler under test never
# runs Git; only this fixture's server runs `git http-backend`.
#
#   publish SRC ROOT OWNER/REPO      serve the repository SRC, as it changes, as
#                                    OWNER/REPO
#   serve ROOT COMPILER EXE [FAULT]  start the server on ROOT/repos and write the
#                                    user config ROOT/config/typelisp/config.json
#                                    that points github-origin at it; the
#                                    origin alone is in ROOT/origin
#   stop ROOT                        stop the server
#
# Run the compiler with XDG_CONFIG_HOME and APPDATA set to ROOT/config, and
# ROOT/nogit first on PATH: its `git` only records that it ran, in
# ROOT/nogit/called. The server also exits after 120 idle seconds.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source_file="$here/../fixtures/git_http_server.tl"

native() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi
}

build_server() {
    compiler=$1
    exe=$2
    key=$(cat "$compiler" "$source_file" | cksum | cut -d' ' -f1)
    dir="$here/../../target/git-http-fixture/$key"
    server="$dir/git_http_server$exe"
    if [ ! -x "$server" ]; then
        mkdir -p "$dir"
        tmp="$dir/build.$$"
        "$compiler" build "$(native "$source_file")" --opt-level 0 -o "$(native "$tmp$exe")" >"$dir/build.$$.log" 2>&1 ||
            { cat "$dir/build.$$.log" >&2; exit 1; }
        mv -f "$tmp$exe" "$server"
        rm -f "$dir/build.$$.log"
    fi
    printf '%s\n' "$server"
}

case "${1:-}" in
    publish)
        mkdir -p "$3/repos/$(dirname "$4")"
        native "$2" > "$3/repos/$4.git.path"
        ;;
    serve)
        root=$2
        server=$(build_server "$3" "$4")
        mkdir -p "$root/repos" "$root/config/typelisp" "$root/nogit"
        printf '#!/bin/sh\necho called >> "%s/nogit/called"\nexit 97\n' "$root" > "$root/nogit/git"
        chmod +x "$root/nogit/git"
        rm -f "$root/port"
        git_bin=$(native "$(command -v git)")
        "$server" "$git_bin" "$(native "$root/repos")" "$(native "$root/port")" \
            "$(native "$root/requests")" ${5:-} </dev/null >"$root/server.log" 2>&1 &
        echo $! > "$root/server.pid"
        tries=0
        while [ ! -s "$root/port" ]; do
            tries=$((tries + 1))
            [ "$tries" -le 200 ] || { echo "git fixture server did not start" >&2; exit 1; }
            sleep 0.05
        done
        printf 'http://127.0.0.1:%s\n' "$(cat "$root/port")" > "$root/origin"
        printf '{"version": 1, "github-origin": "%s"}\n' "$(cat "$root/origin")" \
            > "$root/config/typelisp/config.json"
        ;;
    stop)
        if [ -f "$2/server.pid" ]; then
            kill "$(cat "$2/server.pid")" 2>/dev/null || :
            rm -f "$2/server.pid"
        fi
        ;;
    *)
        echo "usage: git-http-fixture.sh publish|serve|stop ..." >&2
        exit 2
        ;;
esac
