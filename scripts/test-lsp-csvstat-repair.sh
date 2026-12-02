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
document=$(jq -cn --arg uri "$uri" '{uri:$uri}')
open_clean() {
    lsp_start "$work" "$compiler" lsp
    lsp_request initialize "$(jq -cn --arg root "$root_uri" '{rootUri:$root,capabilities:{}}')"
    jq -cn --argjson doc "$document" --rawfile text "$clean" \
        '{textDocument:($doc + {version:1,languageId:"typelisp",$text})}' > "$work/params"
    lsp_notify_file textDocument/didOpen "$work/params"
}
change() {
    jq -cn --argjson doc "$document" --argjson version "$1" --rawfile text "$2" \
        '{textDocument:($doc + {$version}),contentChanges:[{$text}]}' > "$work/params"
    lsp_notify_file textDocument/didChange "$work/params"
}
diagnostics() {
    lsp_read_message "$work/notification"
    jq -ce --arg uri "$uri" 'select(.method == "textDocument/publishDiagnostics" and .params.uri == $uri)
        | .params.diagnostics' "$work/notification"
}
check() {
    lsp_request tl/check "{\"textDocument\":$document}"
    lsp_result_text
}

open_clean
[ "$(diagnostics)" = '[]' ] || fail "clean open has diagnostics"
jq -bjRs 'sub("column-line \\(& column\\)"; "colmun-line (& column)")' "$clean" > "$work/broken"
change 2 "$work/broken"
diagnostics > "$work/diagnostics"
jq -e 'length == 1 and (.[0] | .code == "E0201" and .data.version == 2 and
    .message == "typecheck: unbound name colmun-line")' "$work/diagnostics" >/dev/null ||
    fail "expected colmun-line diagnostic: $(cat "$work/diagnostics")"
params=$(jq -c --argjson doc "$document" '{textDocument:$doc,range:.[0].range,context:{diagnostics:.,only:["quickfix"]}}' "$work/diagnostics")
lsp_request textDocument/codeAction "$params"
# Apply the single edit to the ASCII identifier using the returned coordinates.
jq -bej --rawfile broken "$work/broken" --arg uri "$uri" '
    [.result[] | select(.kind == "quickfix" and .title == "Replace misspelled name")] | select(length == 1)
    | .[0].edit.documentChanges | select(length == 1)
    | .[0] | select(.textDocument == {$uri,version:2}) | .edits | select(length == 1)
    | .[0] | .range.start as $a | .range.end as $b | .newText as $replacement
    | select($a.line == $b.line and $replacement == "column-line")
    | ($broken | split("\n")) | select(.[$a.line][$a.character:$b.character] == "colmun-line")
    | .[$a.line] |= (.[:$a.character] + $replacement + .[$b.character:]) | join("\n")
' "$work/response.json" > "$work/repaired" || fail "invalid quick fix"
cmp "$clean" "$work/repaired"
change 3 "$work/repaired"
warm_diags=$(diagnostics)
warm_check=$(check)
lsp_close 1

open_clean
fresh_diags=$(diagnostics)
fresh_check=$(check)
lsp_close 1
[ "$fresh_diags" = '[]' ] && [ "$warm_diags" = "$fresh_diags" ] ||
    fail "warm diagnostics $warm_diags, fresh diagnostics $fresh_diags"
[ "$fresh_check" = '{"success":true}' ] && [ "$warm_check" = "$fresh_check" ] ||
    fail "warm tl/check $warm_check, fresh tl/check $fresh_check"
