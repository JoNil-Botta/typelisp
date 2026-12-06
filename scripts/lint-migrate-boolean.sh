#!/bin/sh
# lint-migrate-boolean.sh - apply the noncanonical-boolean-expression rewrites
# reported by `typelisp lint --format flat` to selected source files.
#
# Usage:
#   scripts/lint-migrate-boolean.sh <findings-file> <path-regex>
#
# <findings-file> holds flat lint output, for example the concatenated
# target/tl-lint-check/chunks/*.stdout of a scripts/check-tl-lint.sh run.
# Only `path:line:col: noncanonical boolean expression:` findings whose path
# matches the extended regex <path-regex> are rewritten:
#
#   (not (= a b))       -> (!= a b)
#   (not (!= a b))      -> (= a b)
#   (if c true false)   -> c
#   (if c false true)   -> (not c)
#
# Operand text is kept byte for byte. A form whose removed text is anything but
# whitespace (a comment, say) is skipped and listed. Nested findings overlap an
# outer edit and are left for the next round: lint again and rerun until the
# script reports no rewrites, then run `typelisp fmt` on the changed files.
set -eu

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <findings-file> <path-regex>" >&2
    exit 2
fi
findings=$1
regex=$2
[ -f "$findings" ] || { echo "missing findings file: $findings" >&2; exit 2; }

files=$(LINT_MIGRATE_REGEX=$regex awk '
    / noncanonical boolean expression: / {
        split($0, part, ":")
        if (part[1] ~ ENVIRON["LINT_MIGRATE_REGEX"]) print part[1]
    }
' "$findings" | LC_ALL=C sort -u)

total=0
for file in $files; do
    [ -f "$file" ] || { echo "skip missing $file" >&2; continue; }
    tmp="$file.lint-migrate.$$"
    final_newline=$(tail -c 1 "$file" | wc -l | tr -d ' ')
    count=$(awk -v target="$file" -v out="$tmp" -v final_newline="$final_newline" '
        FNR == 1 { fileno++ }
        fileno == 1 {
            if (index($0, target ":") != 1) next
            if ($0 !~ / noncanonical boolean expression: /) next
            rest = substr($0, length(target) + 2)
            split(rest, part, ":")
            n++
            want_line[n] = part[1] + 0
            want_col[n] = part[2] + 0
            next
        }
        {
            line_start[FNR] = length(src) + 1
            src = src $0 "\n"
        }
        function is_space(c) { return c == " " || c == "\t" || c == "\n" || c == "\r" }
        function is_delim(c) { return is_space(c) || c == "(" || c == ")" || c == "[" || c == "]" || c == "\"" || c == ";" || c == "" }
        # Offset just past the datum starting at p (after skipping nothing).
        function datum_end(p,    c, depth) {
            c = substr(src, p, 1)
            if (c == "(" || c == "[") {
                depth = 0
                while (p <= len) {
                    c = substr(src, p, 1)
                    if (c == "\"") { p = string_end(p); continue }
                    if (c == "\047" && substr(src, p + 2, 1) == "\047") { p += 3; continue }
                    if (c == "\047" && substr(src, p + 1, 1) == "\\" && substr(src, p + 3, 1) == "\047") { p += 4; continue }
                    if (c == ";") { while (p <= len && substr(src, p, 1) != "\n") p++; continue }
                    if (c == "(" || c == "[") depth++
                    else if (c == ")" || c == "]") { depth--; if (depth == 0) return p + 1 }
                    p++
                }
                return 0
            }
            if (c == "\"") return string_end(p)
            if (is_delim(c)) return 0
            while (p <= len && !is_delim(substr(src, p, 1))) p++
            return p
        }
        function string_end(p,    c) {
            p++
            while (p <= len) {
                c = substr(src, p, 1)
                if (c == "\\") { p += 2; continue }
                if (c == "\"") return p + 1
                p++
            }
            return len + 1
        }
        function skip_space(p) {
            while (p <= len && is_space(substr(src, p, 1))) p++
            return p
        }
        function atom_at(p,    e) {
            e = datum_end(p)
            if (e == 0) return ""
            return substr(src, p, e - p)
        }
        # Try one rewrite at p; sets rep_end/rep_text and returns 1.
        function rewrite(p,    q, head, inner, op, inner_end, after, c1, c1e, b1, b2, b1e, b2e, cl) {
            if (substr(src, p, 1) != "(") return 0
            q = p + 1
            head = atom_at(q)
            if (head == "not") {
                inner = skip_space(q + 3)
                if (inner == q + 3 || substr(src, inner, 1) != "(") return 0
                op = atom_at(inner + 1)
                if (op != "=" && op != "!=") return 0
                if (!is_space(substr(src, inner + 1 + length(op), 1))) return 0
                inner_end = datum_end(inner)
                if (inner_end == 0) return 0
                cl = skip_space(inner_end)
                if (substr(src, cl, 1) != ")") return 0
                rep_end = cl + 1
                rep_text = "(" (op == "=" ? "!=" : "=") substr(src, inner + 1 + length(op), inner_end - inner - 1 - length(op))
                return 1
            }
            if (head == "if") {
                c1 = skip_space(q + 2)
                if (c1 == q + 2) return 0
                c1e = datum_end(c1)
                if (c1e == 0) return 0
                b1 = skip_space(c1e)
                if (b1 == c1e) return 0
                b1e = datum_end(b1)
                b2 = skip_space(b1e)
                if (b2 == b1e) return 0
                b2e = datum_end(b2)
                cl = skip_space(b2e)
                if (substr(src, cl, 1) != ")") return 0
                rep_end = cl + 1
                if (substr(src, b1, b1e - b1) == "true" && substr(src, b2, b2e - b2) == "false")
                    rep_text = substr(src, c1, c1e - c1)
                else if (substr(src, b1, b1e - b1) == "false" && substr(src, b2, b2e - b2) == "true")
                    rep_text = "(not " substr(src, c1, c1e - c1) ")"
                else return 0
                return 1
            }
            return 0
        }
        END {
            len = length(src)
            # Keep a missing final newline missing.
            if (!final_newline) src = substr(src, 1, len - 1)
            len = length(src)
            for (i = 1; i <= n; i++) {
                start[i] = line_start[want_line[i]] + want_col[i] - 1
            }
            # Apply from the end so earlier offsets stay valid; skip overlaps.
            for (i = 1; i <= n; i++) order[i] = i
            for (i = 2; i <= n; i++) {
                k = order[i]; j = i - 1
                while (j >= 1 && start[order[j]] < start[k]) { order[j + 1] = order[j]; j-- }
                order[j + 1] = k
            }
            out_src = src
            low = len + 2
            applied = 0
            for (i = 1; i <= n; i++) {
                k = order[i]
                p = start[k]
                if (!rewrite(p)) {
                    printf "skip %s:%d:%d (shape or comment)\n", target, want_line[k], want_col[k] > "/dev/stderr"
                    continue
                }
                if (rep_end > low) continue
                out_src = substr(out_src, 1, p - 1) rep_text substr(out_src, rep_end)
                low = p
                applied++
            }
            if (applied > 0) printf "%s", out_src > out
            print applied
        }
    ' "$findings" "$file")
    if [ "$count" -gt 0 ]; then
        mv "$tmp" "$file"
        echo "$file: $count rewrite(s)"
        total=$((total + count))
    else
        rm -f "$tmp"
    fi
done
echo "lint-migrate-boolean: $total rewrite(s)"
