# lib-lint-baseline.sh - shared repository lint-baseline helpers for the lint
# gates (docs/lint-baselines.md). Source after ROOT is set.

# The baseline is sharded per source: the rows of repository path P live in
# $LINT_BASELINE/P.jsonl, without the artifact header, in canonical order. A
# change to one source's debt touches only that source's shard.
LINT_BASELINE="$ROOT/scripts/typelisp-source-lint-baseline.d"
LINT_BASELINE_HEADER='{"version":1,"package":"typelisp"}'

# lint_baseline_select LIST OUT: assemble the baseline artifact for the sources
# named in LIST (one repository-relative path per line) in OUT. Succeeds only
# when at least one row applies; the chunk then checks against OUT instead of
# --check. Canonical order sorts rows by path first, so shards are joined in
# byte order of their paths.
lint_baseline_select() {
    rm -f "$2"
    printf '%s\n' "$LINT_BASELINE_HEADER" > "$2.tmp"
    LC_ALL=C sort -u "$1" | while IFS= read -r _select_path; do
        [ -z "$_select_path" ] || [ ! -f "$LINT_BASELINE/$_select_path.jsonl" ] ||
            cat "$LINT_BASELINE/$_select_path.jsonl"
    done >> "$2.tmp"
    if [ "$(wc -l < "$2.tmp")" -gt 1 ]; then
        mv "$2.tmp" "$2"
    else
        rm -f "$2.tmp"
        return 1
    fi
}

# lint_baseline_write ARTIFACT DIR: replace the shard directory DIR with the
# rows of ARTIFACT (a canonical artifact with the repository header), one shard
# per path. A source without rows has no shard, so shards that become empty are
# deleted.
lint_baseline_write() {
    IFS= read -r _write_header < "$1" || _write_header=
    if [ "$_write_header" != "$LINT_BASELINE_HEADER" ]; then
        echo "lint_baseline_write: $1: unexpected header: $_write_header" >&2
        return 1
    fi
    rm -rf "$2.tmp"
    mkdir -p "$2.tmp" || return 1
    tail -n +2 "$1" | cut -d '"' -f 4 | uniq | while IFS= read -r _write_path; do
        mkdir -p "$(dirname "$2.tmp/$_write_path")" || exit 1
    done || { rm -rf "$2.tmp"; return 1; }
    tail -n +2 "$1" | awk -F '"' -v dir="$2.tmp" '
        $4 != path {
            if ($4 in written) {
                print "lint_baseline_write: rows of " $4 " are not contiguous" > "/dev/stderr"
                exit 1
            }
            if (shard != "") close(shard)
            path = $4
            written[path] = 1
            shard = dir "/" path ".jsonl"
        }
        { print > shard }
    ' || { rm -rf "$2.tmp"; return 1; }
    rm -rf "$2" && mv "$2.tmp" "$2"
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
