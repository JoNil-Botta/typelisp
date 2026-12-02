#!/usr/bin/env sh
set -eu

# Adapt the shared public LSP transcript framing to csvstat's live source.
. "$(dirname -- "$0")/../tests/public-tools/lib-result-checks.sh"

mode=$1
work=$2
app=$work/csvstat
native_app=$3/csvstat
uri=$(file_uri_for_path "$native_app")
case "$mode" in
    fix | recheck)
        # Open the current disk source, including the saved fix on recheck.
        LC_ALL=C awk -v BINMODE=3 -v mode="$mode" "$CORPUS_PATH_AWK"'
            { source = source (NR == 1 ? "" : "\\n") corpus_json_text($0) }
            END {
                root = "${{TMP_URI}}"
                uri = root "/src/main.tl"
                doc = "{\"uri\":\"" uri "\"}"
                printf "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"%s\",\"capabilities\":{}}}\n", root
                printf "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"%s\",\"languageId\":\"typelisp\",\"version\":1,\"text\":\"%s\"}}}\n", uri, source
                if (mode == "fix") {
                    # The diagnostic token and range are asserted against
                    # the publishDiagnostics notification in the case.
                    range = "{\"start\":{\"line\":174,\"character\":43},\"end\":{\"line\":174,\"character\":44}}"
                    diagnostic = "{\"range\":" range ",\"severity\":1,\"source\":\"typelisp\",\"code\":\"E0201\",\"message\":\"typecheck: unbound name colmun-line\",\"data\":{\"version\":1,\"kind\":\"compiler\",\"index\":0}}"
                    printf "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":%s,\"range\":%s,\"context\":{\"diagnostics\":[%s],\"only\":[\"quickfix\"]}}}\n", doc, range, diagnostic
                } else {
                    printf "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tl/check\",\"params\":{\"textDocument\":%s}}\n", doc
                }
                print "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}"
                print "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}"
            }
        ' "$app/src/main.tl" > "$work/$mode.in.json"
        write_json_frames "$work/$mode.in.json" "$work/$mode.in" "$native_app" "$uri"
        ;;
    apply)
        # csvstat's ASCII identifier fix is one single-line edit. Read its
        # coordinates and replacement from the WorkspaceEdit in the reply.
        # Require exactly one edit for this document and open version.
        document='"documentChanges":\[\{"textDocument":\{"uri":"([^"]+)","version":1\}'
        position='"line":([0-9]+),"character":([0-9]+)'
        range='"range":\{"start":\{'"$position"'\},"end":\{'"$position"'\}\}'
        edit=$(LC_ALL=C sed -nE '/^\{"jsonrpc":"2\.0","id":2,/s/.*'"$document"',"edits":\[\{'"$range"',"newText":"([a-z-]+)"\}\]\}\]\}\}\].*/\1 \2 \3 \4 \5 \6/p' "$4")
        set -f
        set -- $edit
        [ "$#" -eq 6 ] && [ "$1" = "$uri/src/main.tl" ] && [ "$2" -eq "$4" ] || exit 1
        # The formatter keeps this fixture's source without a final newline.
        LC_ALL=C awk -v BINMODE=3 -v line="$(($2 + 1))" -v start="$3" -v stop="$5" -v replacement="$6" '
            NR == line {
                if (substr($0, start + 1, stop - start) != "colmun-line") exit 1
                $0 = substr($0, 1, start) replacement substr($0, stop + 1)
                applied = 1
            }
            { printf "%s%s", (NR == 1 ? "" : "\n"), $0 }
            END { if (!applied) exit 1 }
        ' "$app/src/main.tl" > "$work/main.tl.fixed"
        ;;
    *) exit 2 ;;
esac
