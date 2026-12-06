# lib-lint-baseline.sh - shared repository lint-baseline helpers for the lint
# gates (docs/lint-baselines.md). Source after ROOT is set.

LINT_BASELINE="$ROOT/scripts/typelisp-source-lint-baseline.jsonl"

# lint_baseline_select LIST OUT: write the baseline rows for the sources named
# in LIST (one repository-relative path per line) to OUT. Succeeds only when at
# least one row applies; the chunk then checks against OUT instead of --check.
lint_baseline_select() {
    [ -f "$LINT_BASELINE" ] || return 1
    rm -f "$2"
    awk -F '"' -v out="$2" '
        FILENAME == ARGV[1] { if ($0 != "") chunk[$0] = 1; next }
        FNR == 1 { header = $0; next }
        ($4 in chunk) {
            if (!rows++) print header > out
            print > out
        }
        END { exit rows ? 0 : 1 }
    ' "$1" "$LINT_BASELINE"
}


# lint_baseline_clean STDOUT: baseline mode lets warnings pass, so succeed only
# when the summary reports no new and no unbaselineable finding.
lint_baseline_clean() {
    awk '
        /^lint baseline: / {
            seen = 1
            for (i = 3; i <= NF; i++) {
                split($i, kv, "=")
                if ((kv[1] == "new" || kv[1] == "ambiguous-or-unbaselineable") && kv[2] != 0) bad = 1
            }
        }
        END { exit (seen && !bad) ? 0 : 1 }
    ' "$1"
}

# lint_baseline_union OUT IN...: write the union of the baseline artifacts IN
# (one per target pass) to OUT in canonical order. A row found by several passes
# is kept once, so per-pass dense occurrences stay dense. Canonical order
# compares the six decoded identity fields joined by NUL, then the occurrence;
# hex-encoding each field lets a byte sort reproduce it.
lint_baseline_union() {
    _union_out=$1
    shift
    LC_ALL=C awk '
        BEGIN {
            for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i
            split("path owner rule kind anchor provenance", names, " ")
            esc["\""] = 34; esc["\\"] = 92; esc["/"] = 47
            esc["b"] = 8; esc["f"] = 12; esc["n"] = 10; esc["r"] = 13; esc["t"] = 9
        }
        function fail(why) {
            printf "lint_baseline_union: %s:%d: %s\n", FILENAME, FNR, why > "/dev/stderr"
            failed = 1
            exit 1
        }
        # The JSON string value of field `name`, decoded and hex-encoded.
        function field_hex(name,    pos, n, c, code, hex) {
            pos = index($0, "\"" name "\":\"")
            if (pos == 0) fail("missing " name)
            hex = ""
            for (pos += length(name) + 4; pos <= length($0); pos++) {
                c = substr($0, pos, 1)
                if (c == "\"") return hex
                if (c != "\\") {
                    hex = hex sprintf("%02x", ord[c])
                    continue
                }
                c = substr($0, ++pos, 1)
                if (c == "u") {
                    code = substr($0, pos + 1, 4)
                    if (code !~ /^00[0-9a-fA-F][0-9a-fA-F]$/) fail("unsupported escape")
                    hex = hex tolower(substr(code, 3, 2))
                    pos += 4
                } else if (c in esc) {
                    hex = hex sprintf("%02x", esc[c])
                } else {
                    fail("bad escape")
                }
            }
            fail("unterminated " name)
        }
        FNR == 1 {
            if (header == "") {
                header = $0
                printf "\t\t%s\n", header
            } else if ($0 != header) {
                fail("package header differs")
            }
            next
        }
        $0 == "" || seen[$0]++ { next }
        {
            key = field_hex(names[1])
            for (i = 2; i <= 6; i++) key = key "00" field_hex(names[i])
            if (!match($0, /"occurrence":[0-9]+}$/)) fail("missing occurrence")
            printf "%s\t%010d\t%s\n", key, substr($0, RSTART + 13, RLENGTH - 14), $0
        }
        END { if (!failed && header == "") fail("no input") }
    ' "$@" > "$_union_out.keys" || { rm -f "$_union_out.keys"; return 1; }
    LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2 "$_union_out.keys" | cut -f3- > "$_union_out.tmp" &&
        rm -f "$_union_out.keys" && mv "$_union_out.tmp" "$_union_out"
}
