#!/usr/bin/env sh
# Gate hosted-runner-syntax (#9388): fails on shell or jq syntax that the
# hosted runners' own tools reject, before a required hosted job meets it.
#
# - Shell (Linux only): every tracked *.sh file run by sh, every `sh` step and
#   sh-shebang `file` block of a *.cases file and every sh-shebang heredoc is
#   parsed with `sh -n`; Bash files with `bash -n`. On the hosted Ubuntu runner
#   sh is dash, the strictest shell any host runs these scripts with: Windows
#   runs them with MSYS bash, which accepts dash's syntax, so Windows skips
#   this part and spends no time forking a parser per script.
# - jq (every host): every jq filter in a tracked *.sh, *.cases or *.yml
#   (`run:` blocks) file, also through the wrappers and "$var" filters that
#   scripts/hosted-runner-syntax.tsv and scripts/hosted-runner-syntax.awk
#   resolve, is compiled, never run, by the host's jq in one process: jq
#   1.7.1 on Ubuntu, 1.8.2 on Windows. Shell expansions inside a filter are
#   checked as `x`, a function defined as `.`.
# - Inventory: every `grep -w jq` (or wrapper) word must be explained by a
#   collected call or a context the collector names (comment, probe, ...),
#   counted per line: a line with two calls needs both placed. A word it
#   cannot place fails the gate, so a call form it does not yet know cannot be
#   skipped silently.
# The hosted runners' tools are the reference; their versions are pinned in
# scripts/hosted-runner-syntax.tsv and checked on GitHub Actions after the
# tree check, which always runs first. There a jq whose major.minor differs
# from the pin, or a Linux /bin/sh that is not dash, fails the gate; a jq
# patch release only warns (::warning::), because image rollouts take days
# and must not turn every PR red. Locally the
# gate uses the host's sh and jq, which may accept more: a local pass is not
# a hosted pass. --jq/--sh name other binaries by absolute path, for example
# an official jq 1.7.1 release and Ubuntu's dash, to reproduce a hosted result.
#
# usage: scripts/check-hosted-runner-syntax.sh [--self-test | --tree] [--jq PATH] [--sh PATH]
# With neither --self-test nor --tree, both run (Windows: --tree only).
set -eu
for _hs_var in $(env | sed -n 's/^\(TYPELISP_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$_hs_var"; done
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
TABLE=scripts/hosted-runner-syntax.tsv
WORK=$ROOT/target/hosted-runner-syntax
JQ=jq
SH=sh
pins=0
mode=both
while [ "$#" -gt 0 ]; do
    case $1 in
        --self-test) mode=self-test ;;
        --tree) mode=tree ;;
        --jq) JQ=$2; pins=1; shift ;;
        --sh) SH=$2; pins=1; shift ;;
        *) echo "usage: $0 [--self-test | --tree] [--jq PATH] [--sh PATH]" >&2; exit 2 ;;
    esac
    shift
done
case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) HOST=windows ;;
    *) HOST=linux ;;
esac
fail() { echo "[hosted-runner-syntax] FAIL: $*" >&2; exit 1; }
say() { echo "[hosted-runner-syntax] $*"; }

jq_version() { "$JQ" --version 2>&1 | tr -d '\r'; }  # Windows jq ends lines with CR
# jq_minor VERSION: "1.7" for jq-1.7.1, empty when it is not jq-M.m[.p...].
jq_minor() { printf '%s\n' "$1" | sed -n 's/^jq-\([0-9][0-9]*\.[0-9][0-9]*\)\([.-].*\)\{0,1\}$/\1/p'; }

# check_pins TABLE ENFORCE: compare the tools with TABLE's tool rows. With
# ENFORCE (GitHub Actions) a jq major.minor or Linux sh other than the pin
# fails and a jq patch difference warns (see the header); without it, say
# which tools stand in for the hosted ones.
check_pins() {
    _cp_jq=$(jq_version) _cp_bad=0
    _cp_sh=
    [ "$HOST" = windows ] || _cp_sh=$(basename "$(readlink -f "$(command -v "$SH")")")
    while IFS="$(printf '\t')" read -r _cp_kind _cp_host _cp_tool _cp_want _cp_image; do
        [ "$_cp_kind" = tool ] && [ "$_cp_host" = "$HOST" ] || continue
        if [ "$_cp_tool" = jq ]; then _cp_have=$_cp_jq; else _cp_have=$_cp_sh; fi
        [ "$_cp_have" = "$_cp_want" ] && continue
        _cp_msg="hosted $HOST $_cp_tool is '$_cp_have', $1 pins '$_cp_want' ($_cp_image); update the row from the new image manifest"
        if [ "$2" -eq 0 ]; then
            say "note: $_cp_tool here is '$_cp_have'; the hosted $HOST reference is '$_cp_want' ($_cp_image), which may reject what passes here"
        elif [ "$_cp_tool" = jq ] && [ -n "$(jq_minor "$_cp_want")" ] && [ "$(jq_minor "$_cp_have")" = "$(jq_minor "$_cp_want")" ]; then
            echo "::warning::$_cp_msg (a patch release: the gate passes)"
        else
            echo "[hosted-runner-syntax] FAIL: $_cp_msg" >&2; _cp_bad=1
        fi
    done < "$1"
    return "$_cp_bad"
}

# check_all ROOT LIST OUT TABLE ENFORCE: the tree check, then the pins, both
# always run.
check_all() {
    _ca_bad=0
    check_tree "$1" "$2" "$3" || _ca_bad=1
    check_pins "$4" "$5" || _ca_bad=1
    return "$_ca_bad"
}

# check_tree ROOT LIST OUT: check the files named in LIST (relative to ROOT).
check_tree() {
    _ct_root=$1 _ct_list=$2 _ct_out=$3
    rm -rf "$_ct_out"; mkdir -p "$_ct_out/sh"
    # Inventory: every grep hit word needs a collector row, counted per line.
    # Windows lexes only the files with hits; Linux lexes every file for its
    # sh texts.
    _ct_words=jq$(awk -F'\t' '$1 == "wrapper" { printf "|%s", $3 }' "$TABLE")
    (cd "$_ct_root" && tr '\n' '\0' < "$_ct_list" | xargs -0 grep -n -H -o -w -E "$_ct_words" /dev/null) |
        cut -d: -f1,2 | sort | uniq -c | awk '{ print $2, $1 }' > "$_ct_out/grep-hits"
    _ct_lex=$_ct_list
    if [ "$HOST" = windows ]; then
        cut -d: -f1 "$_ct_out/grep-hits" | uniq > "$_ct_out/lex-files"; _ct_lex=$_ct_out/lex-files
    fi
    (cd "$_ct_root" && awk -v out="$_ct_out" -v list="$_ct_lex" -v table="$ROOT/$TABLE" \
        -f "$ROOT/scripts/hosted-runner-syntax.awk") || fail "collector failed"
    : >> "$_ct_out/jq.tsv"; : >> "$_ct_out/sh.tsv"; : >> "$_ct_out/words.tsv"
    _ct_bad=0
    awk -F'\t' '{ print $1 ":" $2, $3 }' "$_ct_out/words.tsv" |
        awk 'FILENAME != "-" { g[$1] = $2; next } { c[$1] = $2 }
            END {
                for (k in g) if (g[k] != c[k] + 0) printf "%s: %d grep words, %d placed\n", k, g[k], c[k]
                for (k in c) if (!(k in g)) printf "%s: no grep word, %d placed\n", k, c[k]
            }' "$_ct_out/grep-hits" - | sort > "$_ct_out/unexplained"
    awk -F'\t' '$3 ~ /^unclassified/ { print $1 ":" $2 ": " $3 ": " $4 }' "$_ct_out/jq.tsv" > "$_ct_out/unclassified"
    if [ -s "$_ct_out/unexplained" ] || [ -s "$_ct_out/unclassified" ]; then
        echo "jq words the collector cannot place (teach scripts/hosted-runner-syntax.awk or add a wrapper row to $TABLE):" >&2
        sed 's/^/  /' "$_ct_out/unexplained" "$_ct_out/unclassified" >&2
        _ct_bad=1
    fi
    say "inventory: $(awk '{ n += $2 } END { print n + 0 }' "$_ct_out/grep-hits") grep hit words; collector rows by kind: $(cut -f3 "$_ct_out/jq.tsv" | sort | uniq -c | awk '{ printf "%s%s=%s", s, $2, $1; s = " " }')"

    # jq: one program compiles every filter; a failure is narrowed per filter.
    awk -F'\t' -v dir="$_ct_out" '
        function unesc(s,   r, i, c) {
            r = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\\") { c = substr(s, ++i, 1); c = c == "n" ? "\n" : c == "t" ? "\t" : c }
                r = r c
            }
            return r
        }
        $3 == "filter" {
            f = unesc($4); n++
            printf "def x: .; empty | (\n%s\n)\n", f > (dir "/filter-" n ".jq"); close(dir "/filter-" n ".jq")
            printf "%s:%s\n", $1, $2 > (dir "/filter-where")
            all = all (n > 1 ? ",\n" : "") "(\n" f "\n)"
            while (match(f, /\$[A-Za-z_][A-Za-z0-9_]*/)) {
                v = substr(f, RSTART + 1, RLENGTH - 1); f = substr(f, RSTART + RLENGTH)
                if (v !~ /^(ENV|ARGS|__loc__|__prog_args)$/ && !(v in seen)) { seen[v] = 1; printf "--arg\n%s\n\n", v > (dir "/filter-args") }
            }
        }
        END { printf "def x: .; empty | (\n%s\n)\n", all > (dir "/all.jq") }
    ' "$_ct_out/jq.tsv"
    : >> "$_ct_out/filter-args"; : >> "$_ct_out/filter-where"
    _ct_filters=$(wc -l < "$_ct_out/filter-where" | tr -d ' ')
    set --
    while IFS= read -r _ct_a && IFS= read -r _ct_b && IFS= read -r _ct_c; do set -- "$@" "$_ct_a" "$_ct_b" "$_ct_c"; done < "$_ct_out/filter-args"
    if ! "$JQ" -n "$@" -f "$_ct_out/all.jq" > /dev/null 2> "$_ct_out/all.err"; then
        _ct_i=0
        while IFS= read -r _ct_where; do
            _ct_i=$((_ct_i + 1))
            "$JQ" -n "$@" -f "$_ct_out/filter-$_ct_i.jq" > /dev/null 2> "$_ct_out/filter.err" && continue
            echo "$_ct_where: jq filter does not compile with $(jq_version):" >&2
            sed 's/^/  /' "$_ct_out/filter.err" >&2
        done < "$_ct_out/filter-where"
        sed 's/^/  /' "$_ct_out/all.err" >&2
        _ct_bad=1
    fi
    say "jq: compiled $_ct_filters filters with $(jq_version) in one process"

    # Shell, Linux only (see the header).
    if [ "$HOST" = linux ]; then
        : > "$_ct_out/sh-files"; : > "$_ct_out/bash-files"
        _ct_bash=" $(awk -F'\t' '$1 == "bash" { printf "%s ", $2 }' "$TABLE")"
        (cd "$_ct_root" && grep '\.sh$' "$_ct_list" | tr '\n' '\0' | xargs -0 awk -v root="$_ct_root" -v out="$_ct_out" -v bash="$_ct_bash" '
            FNR == 1 {
                k = /^#!.*bash/ || (!/^#!/ && index(bash, " " FILENAME " ")) ? "bash" : "sh"
                print root "/" FILENAME >> (out "/" k "-files"); nextfile
            }')
        awk -F'\t' -v out="$_ct_out" '{ print $1 >> (out "/" $3 "-files") }' "$_ct_out/sh.tsv"
        for _ct_kind in sh bash; do
            if [ "$_ct_kind" = sh ]; then _ct_parser=$SH; else _ct_parser=bash; fi
            while IFS= read -r _ct_f; do
                "$_ct_parser" -n "$_ct_f" 2> "$_ct_out/parse.err" && continue
                _ct_origin=$(awk -F'\t' -v f="$_ct_f" '$1 == f { print $2 }' "$_ct_out/sh.tsv")
                echo "${_ct_origin:-$_ct_f}: does not parse with $_ct_parser -n:" >&2
                sed 's/^/  /' "$_ct_out/parse.err" >&2
                _ct_bad=1
            done < "$_ct_out/$_ct_kind-files"
        done
        say "shell: parsed $(wc -l < "$_ct_out/sh-files" | tr -d ' ') sh texts with $SH -n and $(wc -l < "$_ct_out/bash-files" | tr -d ' ') Bash files with bash -n"
    fi
    return "$_ct_bad"
}

# Self-test: a fixture tree holding each construct the collector must place,
# then planted failures. A planted construct the local tool accepts is checked
# for collection only; the hosted tools reject it, so CI proves the failure.
self_test() {
    _st=$WORK/self-test
    rm -rf "$_st"; mkdir -p "$_st/tree/t"
    cat > "$_st/tree/a.sh" <<'EOF'
#!/bin/sh
# a jq comment
command -v jq >/dev/null || echo "needs jq"
for tool in awk jq; do :; done
v=$(jq -r --arg a "$1" '.a
  | ascii_downcase' "$f") && printf '%s\n' "$(printf '%s' "$v" | jq -e "select(.tag == \"$tag\")")"
_filter='.rows[]'
jq -c "$_filter" x | xargs jq -n '.b' && ! jq --indent 2 '.c' y 2>/dev/null
gh api x --jq '.d'
cat > "$t/mock" <<'MOCK'
#!/bin/sh
jq -n '.e'
MOCK
jq --version >/dev/null && jq -h && jq --help
a=$(jq '.i' x) b=${c:-$(jq '.j' y)}
EOF
    printf 'sh jq -s %s {{dir}}/x\nfile f.jq\n.g\nend-file\nsh jq -f f.jq {{dir}}/x\n' "'.f'" > "$_st/tree/t/b.cases"
    printf 'jobs:\n  a:\n    steps:\n      - run: |\n          jq -r %s x\n      - run: |2-\n            jq %s x\n        name: n\n' "'.h'" "'.k'" > "$_st/tree/t/c.yml"
    (cd "$_st/tree" && find . -type f | sed 's|^\./||' | sort) > "$_st/list"
    check_tree "$_st/tree" "$_st/list" "$_st/out" > "$_st/clean.log" 2>&1 || { cat "$_st/clean.log" >&2; fail "self-test: clean fixture tree fails"; }
    _st_got=$(awk -F'\t' '$3 == "filter" { printf "%s:%s %s\n", $1, $2, $4 }' "$_st/out/jq.tsv" | sort)
    _st_want='a.sh:5 .a\n  | ascii_downcase
a.sh:6 select(.tag == "x")
a.sh:7 .rows[]
a.sh:8 .b
a.sh:8 .c
a.sh:12 .e
a.sh:15 .i
a.sh:15 .j
t/b.cases:1 .f
t/b.cases:5 .g\n
t/c.yml:5 .h
t/c.yml:7 .k'
    [ "$_st_got" = "$(printf '%s\n' "$_st_want" | sort)" ] || fail "self-test: collected filters differ:
$_st_got"
    grep -q "$(printf '\t')8$(printf '\t')variable" "$_st/out/jq.tsv" || fail "self-test: \$_filter not resolved"
    [ "$(grep -c "$(printf '\t')14$(printf '\t')probe" "$_st/out/jq.tsv")" -eq 3 ] || fail "self-test: jq --version/-h/--help not probes"

    # Pins: the tree check runs first; then a jq patch release warns and
    # passes, and another major.minor fails.
    _st_jq=$(jq_minor "$(jq_version)")
    if [ -n "$_st_jq" ]; then
        _st_sh=
        [ "$HOST" = windows ] || _st_sh=$(basename "$(readlink -f "$(command -v "$SH")")")
        for _st_pin in patch minor; do
            _st_want=jq-$_st_jq.999
            [ "$_st_pin" = patch ] || _st_want=jq-$(printf '%s\n' "$_st_jq" | awk -F. '{ print $1 "." $2 + 1 ".0" }')
            awk -F'\t' -v OFS='\t' -v h="$HOST" -v pin="$_st_want" -v sh="$_st_sh" \
                '$1 == "tool" && $2 == h { $4 = $3 == "sh" ? sh : pin } 1' "$TABLE" > "$_st/pins-$_st_pin.tsv"
        done
        check_all "$_st/tree" "$_st/list" "$_st/out" "$_st/pins-patch.tsv" 1 > "$_st/pins.log" 2>&1 &&
            grep -q '^::warning::.*a patch release' "$_st/pins.log" || { cat "$_st/pins.log" >&2; fail "self-test: a jq patch release does not warn and pass"; }
        ! check_all "$_st/tree" "$_st/list" "$_st/out" "$_st/pins-minor.tsv" 1 > "$_st/pins.log" 2>&1 &&
            grep -q 'jq: compiled' "$_st/pins.log" && grep -q 'FAIL: hosted .* j[q] is' "$_st/pins.log" ||
            { cat "$_st/pins.log" >&2; fail "self-test: a jq minor release does not fail after the tree check"; }
    else
        say "self-test: $(jq_version) is not jq-M.m[.p]; pin cases skipped"
    fi

    # Planted failures: each case is the fixture plus one file, cut from this
    # heredoc. It has no shebang, so the tree check reads it as text.
    mkdir -p "$_st/plants"
    awk -v d="$_st/plants" '/^== / { f = d "/" $2; next } { print > f }' <<'EOF'
== unknown.sh
run_bounded jq .a x
== quoted.sh
sh -c 'jq .a x'
== bad.cases
sh jq "{" x
== c9386.cases
sh jq -n --arg host x '{target:$host+"-x86_64"}'
== c9382.sh
powershell.exe() { :; }
== two.sh
a=$(jq '.a' x) b=${c:-$(jq '{' y)}
== count.sh
jq .a x; y=${c:-jq}
== cont.yml
jobs:
  a:
    steps:
      - run: echo a
          | jq .x
== heredoc.sh
cat <<'END'
#!/bin/sh
if then
END
EOF
    _st_case() {
        rm -rf "$_st/p"; cp -R "$_st/tree" "$_st/p"
        { case $1 in *.sh) echo '#!/bin/sh' ;; esac; cat "$_st/plants/$1"; } > "$_st/p/$1"
        printf '%s\n' "$1" | cat "$_st/list" - > "$_st/plist"
        ! check_tree "$_st/p" "$_st/plist" "$_st/pout" > "$_st/p.log" 2>&1
    }
    _st_case unknown.sh || fail "self-test: a jq call behind an unknown command passes"
    _st_case quoted.sh || fail "self-test: a jq call in a quoted script passes"
    _st_case bad.cases || fail "self-test: an invalid jq filter passes"
    _st_case two.sh || fail "self-test: an invalid second jq filter on a line passes"
    _st_case count.sh || fail "self-test: an unplaced second jq word on a line passes"
    _st_case cont.yml || fail "self-test: jq on a run: plain scalar continuation passes"
    # #9386: jq 1.7.1 rejects an unparenthesized object value.
    if "$JQ" -n --arg host x '{target:$host+"-x86_64"}' > /dev/null 2>&1; then
        _st_case c9386.cases ||
            grep -q '{target:\$host+"-x86_64"}' "$_st/pout/jq.tsv" || fail "self-test: #9386 filter not collected"
        say "self-test: $("$JQ" --version) accepts the #9386 filter; it is collected, and hosted jq 1.7.1 rejects it"
    else
        _st_case c9386.cases || fail "self-test: #9386 filter passes"
        say "self-test: #9386 filter fails with $("$JQ" --version)"
    fi
    if [ "$HOST" = linux ]; then
        # #9382: dash rejects a function name that is not a shell name.
        printf 'powershell.exe() { :; }\n' > "$_st/fn.sh"
        if "$SH" -n "$_st/fn.sh" 2> /dev/null; then
            ! _st_case c9382.sh ||
                fail "self-test: #9382 script fails with a shell that accepts it"
            grep -qx "$_st/p/c9382.sh" "$_st/pout/sh-files" || fail "self-test: #9382 script not parsed"
            say "self-test: $SH accepts the #9382 function name; it is parsed, and hosted dash rejects it"
        else
            _st_case c9382.sh || fail "self-test: #9382 script passes"
            say "self-test: #9382 function name fails with $SH -n"
        fi
        _st_case heredoc.sh || fail "self-test: a broken sh heredoc passes"
    fi
    say "self-test: ok"
}

mkdir -p "$WORK"
enforce=0
[ "${GITHUB_ACTIONS:-}" != true ] || [ "$pins" -ne 0 ] || enforce=1
# Windows skips the self-test by default: its jq is the local 1.8.2, so Linux
# covers it, and every Windows second is runner time.
if [ "$mode" = self-test ] || { [ "$mode" = both ] && [ "$HOST" = linux ]; }; then self_test; fi
if [ "$mode" = self-test ]; then
    check_pins "$TABLE" "$enforce" || fail "see above"
else
    git ls-files '*.sh' '*.cases' '*.yml' > "$WORK/files"
    check_all "$ROOT" "$WORK/files" "$WORK/tree" "$TABLE" "$enforce" || fail "see above"
fi
say "ok"
