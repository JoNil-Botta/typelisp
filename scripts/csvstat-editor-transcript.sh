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
    session)
        # One editor session: open the saved source, type the misspelling from
        # main.tl.broken, ask for its quick fix, then send the repaired text.
        # The case applies the quick fix reply to main.tl.broken and requires
        # exactly the repaired text sent here. The repaired document is then
        # checked and outlined, and its column-line definition is prepared
        # for rename. A rename under a package root edits only the
        # definition (#10565), so the session does not request one.
        LC_ALL=C awk -v BINMODE=3 "$CORPUS_PATH_AWK"'
            FNR == NR { clean = clean (FNR == 1 ? "" : "\\n") corpus_json_text($0); next }
            { broken = broken (FNR == 1 ? "" : "\\n") corpus_json_text($0) }
            END {
                root = "${{TMP_URI}}"
                uri = root "/src/main.tl"
                doc = "{\"uri\":\"" uri "\"}"
                printf "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"%s\",\"capabilities\":{\"textDocument\":{\"documentSymbol\":{\"hierarchicalDocumentSymbolSupport\":true}}}}}\n", root
                printf "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"%s\",\"languageId\":\"typelisp\",\"version\":1,\"text\":\"%s\"}}}\n", uri, clean
                printf "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"%s\",\"version\":2},\"contentChanges\":[{\"text\":\"%s\"}]}}\n", uri, broken
                # The diagnostic token and range are asserted against the
                # publishDiagnostics notification in the case.
                range = "{\"start\":{\"line\":174,\"character\":43},\"end\":{\"line\":174,\"character\":44}}"
                diagnostic = "{\"range\":" range ",\"severity\":1,\"source\":\"typelisp\",\"code\":\"E0201\",\"message\":\"typecheck: unbound name colmun-line\",\"data\":{\"version\":2,\"kind\":\"compiler\",\"index\":0}}"
                printf "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":%s,\"range\":%s,\"context\":{\"diagnostics\":[%s],\"only\":[\"quickfix\"]}}}\n", doc, range, diagnostic
                printf "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"%s\",\"version\":3},\"contentChanges\":[{\"text\":\"%s\"}]}}\n", uri, clean
                printf "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tl/check\",\"params\":{\"textDocument\":%s}}\n", doc
                printf "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":%s}}\n", doc
                # column-line is defined on line 104.
                printf "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/prepareRename\",\"params\":{\"textDocument\":%s,\"position\":{\"line\":103,\"character\":12}}}\n", doc
                print "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\",\"params\":null}"
                print "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}"
            }
        ' "$app/src/main.tl" "$work/main.tl.broken" > "$work/session.in.json"
        write_json_frames "$work/session.in.json" "$work/session.in" "$native_app" "$uri"
        ;;
    apply)
        # Apply the quick fix WorkspaceEdit in reply 2 of session output $4 to
        # main.tl.broken. The edit must change main.tl alone, at the misspelled
        # version 2, with single-line edits that each replace colmun-line
        # with an ASCII identifier.
        LC_ALL=C awk -v BINMODE=3 -v id=2 -v version=2 -v old=colmun-line \
            -v source="$work/main.tl.broken" -v uri="$uri/src/main.tl" '
            index($0, "{\"jsonrpc\":\"2.0\",\"id\":" id ",") == 1 { reply = $0; replies++ }
            END {
                if (replies != 1) exit 1
                head = "\"documentChanges\":[{\"textDocument\":{\"uri\":\"" uri "\",\"version\":" version "},\"edits\":["
                at = index(reply, head)
                if (!at) exit 1
                rest = substr(reply, at + length(head))
                n = 0
                while (match(rest, /^\{"range":\{"start":\{"line":[0-9]+,"character":[0-9]+\},"end":\{"line":[0-9]+,"character":[0-9]+\}\},"newText":"[a-z-]+"\}/)) {
                    edit = substr(rest, 1, RLENGTH)
                    rest = substr(rest, RLENGTH + 1)
                    if (substr(rest, 1, 1) == ",") rest = substr(rest, 2)
                    gsub(/[^0-9a-zA-Z-]+/, " ", edit)
                    split(edit, f, " ")
                    if (f[4] != f[9]) exit 1
                    n++
                    line[n] = f[4] + 1
                    start[n] = f[6] + 0
                    stop[n] = f[11] + 0
                    text[n] = f[13]
                    done[n] = 0
                }
                # The edit list closes and no second document follows.
                if (n == 0 || substr(rest, 1, 4) != "]}]}") exit 1
                lines = 0
                while ((status = (getline row < source)) > 0) src[++lines] = row
                if (status < 0) exit 1
                # Apply edits on one line from right to left.
                for (k = 1; k <= n; k++) {
                    pick = 0
                    for (j = 1; j <= n; j++)
                        if (!done[j] && (!pick || line[j] < line[pick] || (line[j] == line[pick] && start[j] > start[pick]))) pick = j
                    done[pick] = 1
                    row = src[line[pick]]
                    if (substr(row, start[pick] + 1, stop[pick] - start[pick]) != old) exit 1
                    src[line[pick]] = substr(row, 1, start[pick]) text[pick] substr(row, stop[pick] + 1)
                }
                # The formatter keeps this fixture source without a final newline.
                for (i = 1; i <= lines; i++) printf "%s%s", (i == 1 ? "" : "\n"), src[i]
            }
        ' "$4" > "$work/main.tl.fixed"
        ;;
    outline)
        # Print the top-level symbol names of documentSymbol reply 4 in session
        # output $4, in order, on one line.
        LC_ALL=C awk '
            index($0, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[") == 1 { reply = $0; replies++ }
            END {
                if (replies != 1) exit 1
                rest = substr(reply, length("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":") + 1)
                depth = 0
                while (rest != "") {
                    if (substr(rest, 1, 8) == "\"name\":\"" && depth == 2) {
                        rest = substr(rest, 9)
                        names = names (names == "" ? "" : " ") substr(rest, 1, index(rest, "\"") - 1)
                        rest = substr(rest, index(rest, "\"") + 1)
                        continue
                    }
                    c = substr(rest, 1, 1)
                    if (c == "\"") { rest = substr(rest, 2); rest = substr(rest, index(rest, "\"") + 1); continue }
                    if (c == "[" || c == "{") depth++
                    if (c == "]" || c == "}") depth--
                    rest = substr(rest, 2)
                }
                print names
            }
        ' "$4"
        ;;
    events)
        # Name each message of session output $4 in arrival order, on one
        # line: "reply ID", or "publish" with the published diagnostic codes.
        LC_ALL=C awk '
            /^\{"jsonrpc":"2\.0","id":[0-9]+,/ {
                id = $0
                sub(/^\{"jsonrpc":"2\.0","id":/, "", id)
                sub(/,.*/, "", id)
                events = events (events == "" ? "" : " ") "reply " id
            }
            /^\{"jsonrpc":"2\.0","method":"textDocument\/publishDiagnostics",/ {
                codes = ""
                line = $0
                while (match(line, /"code":"E[0-9]+"/)) {
                    codes = codes " " substr(line, RSTART + 8, RLENGTH - 9)
                    line = substr(line, RSTART + RLENGTH)
                }
                events = events (events == "" ? "" : " ") "publish" (codes == "" ? " none" : codes)
            }
            END { print events }
        ' "$4"
        ;;
    *) exit 2 ;;
esac
