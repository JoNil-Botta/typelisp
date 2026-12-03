#!/usr/bin/env sh
set -eu

compiler=$1
app=$2
work=$3
. "$(dirname -- "$0")/lib-lsp-client.sh"
. "$(dirname -- "$0")/../tests/public-tools/lib-result-checks.sh"
fail() { echo "csvstat LSP replay: $*" >&2; exit 1; }

clean=$app/src/main.tl
root_uri=$(file_uri_for_path "$app")
uri=$root_uri/src/main.tl
document=$(jq -bcn --arg uri "$uri" '{uri:$uri}')
LSP_DIR=$work
export LC_ALL=C

# Keep a prefix of framed requests in a regular file. Extend and replay it as
# replies supply the diagnostic and then the edit for the next request.
open_clean() {
    exec 3> "$work/prefix"
    lsp_send_text "$(jq -bcn --arg root "$root_uri" \
        '{jsonrpc:"2.0",id:1,method:"initialize",params:{rootUri:$root,capabilities:{}}}')"
    jq -bcn --argjson doc "$document" --rawfile text "$clean" \
        '{textDocument:($doc + {version:1,languageId:"typelisp",$text})}' > "$work/params"
    lsp_notify_file textDocument/didOpen "$work/params"
}
change() {
    jq -bcn --argjson doc "$document" --argjson version "$1" --rawfile text "$2" \
        '{textDocument:($doc + {$version}),contentChanges:[{$text}]}' > "$work/params"
    lsp_notify_file textDocument/didChange "$work/params"
}
replay() {
    cp "$work/prefix" "$work/session"
    {
        lsp_send_text '{"jsonrpc":"2.0","id":4,"method":"shutdown","params":null}'
        lsp_notify exit null
    } 3>> "$work/session"
    "$compiler" lsp < "$work/session" > "$work/output" 2> "$work/lsp.stderr" ||
        fail "server exited during replay: $(cat "$work/lsp.stderr")"
    [ ! -s "$work/lsp.stderr" ] || fail "server stderr: $(cat "$work/lsp.stderr")"
    exec 4< "$work/output"
    lsp_read_message "$work/response.json"
    jq -e '.id == 1 and has("result")' "$work/response.json" >/dev/null
}
diagnostics() {
    lsp_read_message "$work/notification"
    jq -bce --arg uri "$uri" 'select(.method == "textDocument/publishDiagnostics" and .params.uri == $uri)
        | .params.diagnostics' "$work/notification"
}
read_broken() {
    [ "$(diagnostics)" = '[]' ] || fail "clean open has diagnostics"
    diagnostics > "$work/diagnostics"
    jq -e 'length == 1 and (.[0] | .code == "E0201" and .data.version == 2 and
        .message == "typecheck: unbound name colmun-line")' "$work/diagnostics" >/dev/null ||
        fail "expected colmun-line diagnostic: $(cat "$work/diagnostics")"
}
check_request() {
    lsp_send_text "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tl/check\",\"params\":{\"textDocument\":$document}}"
}
check_reply() {
    lsp_read_message "$work/response.json"
    jq -bce 'select(.id == 3) | .result' "$work/response.json"
}
finish() {
    lsp_read_message "$work/response.json"
    jq -e '.id == 4 and has("result") and .result == null' "$work/response.json" >/dev/null
    [ "$(wc -c <&4)" -eq 0 ] || fail "unexpected message after shutdown"
}

open_clean
jq -bjRs 'sub("column-line \\(& column\\)"; "colmun-line (& column)")' "$clean" > "$work/broken"
change 2 "$work/broken"
replay
read_broken
finish
jq -bc --argjson doc "$document" '{jsonrpc:"2.0",id:2,method:"textDocument/codeAction",
    params:{textDocument:$doc,range:.[0].range,context:{diagnostics:.,only:["quickfix"]}}}' \
    "$work/diagnostics" > "$work/action"
lsp_send_file "$work/action"
replay
read_broken
lsp_read_message "$work/edit.json"
finish
# Apply the single edit to the ASCII identifier using the returned coordinates.
jq -bej --rawfile broken "$work/broken" --arg uri "$uri" '
    select(.id == 2) | [.result[] | select(.kind == "quickfix" and .title == "Replace misspelled name")] | select(length == 1)
    | .[0].edit.documentChanges | select(length == 1)
    | .[0] | select(.textDocument == {$uri,version:2}) | .edits | select(length == 1)
    | .[0] | .range.start as $a | .range.end as $b | .newText as $replacement
    | select($a.line == $b.line and $replacement == "column-line")
    | ($broken | split("\n")) | select(.[$a.line][$a.character:$b.character] == "colmun-line")
    | .[$a.line] |= (.[:$a.character] + $replacement + .[$b.character:]) | join("\n")
' "$work/edit.json" > "$work/repaired" || fail "invalid quick fix"
cmp "$clean" "$work/repaired"
change 3 "$work/repaired"
check_request
replay
read_broken
lsp_read_message "$work/response.json"
cmp "$work/edit.json" "$work/response.json"
warm_diags=$(diagnostics)
warm_check=$(check_reply)
finish

open_clean
check_request
replay
fresh_diags=$(diagnostics)
fresh_check=$(check_reply)
finish
[ "$fresh_diags" = '[]' ] && [ "$warm_diags" = "$fresh_diags" ] ||
    fail "warm diagnostics $warm_diags, fresh diagnostics $fresh_diags"
[ "$fresh_check" = '{"success":true}' ] && [ "$warm_check" = "$fresh_check" ] ||
    fail "warm tl/check $warm_check, fresh tl/check $fresh_check"
