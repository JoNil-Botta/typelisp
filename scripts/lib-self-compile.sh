# lib-self-compile.sh - pure logic for the main-relative self_compile gate.
#
# Sourced by scripts/self-compile.sh. Nothing here measures or touches git, and
# only the GitHub API helpers at the end talk to the network; every decision the
# gate, the reference workflow and the ledger make is a function of record files
# and integers, so `scripts/self-compile.sh --self-test` can drive each rule
# from fixtures.
# perf/README.md (`self_compile`) describes the contract; #9307 defines it.

SC_METRIC=self_compile/compile_cli_opt1
SC_RECORD_SCHEMA=typelisp-self-compile-record/1
SC_RESULT_SCHEMA=typelisp-self-compile-result/1
SC_ENTRY_SCHEMA=typelisp-self-compile-ledger-entry/1
SC_ACCOUNT_SCHEMA=typelisp-self-compile-account/2
SC_REFERENCE_WORKFLOW=.github/workflows/self-compile-reference.yml
SC_CI_WORKFLOW=.github/workflows/ci.yml
SC_REFERENCE_JOB_NAME="Self-compile reference (Linux)"
SC_LEDGER_JOB_NAME="Self-compile ledger"
# The CI job that runs linux-self-compile-measurement and uploads its record:
# the lane scripts/ci-gates.d/*.tsv assigns it (scripts/ci-lane.sh check enforces
# this name). A PR whose last CI predates the lanes (#7767 slice 2) ran it in
# the Linux job, which the ledger falls back to only when no lane job exists.
SC_CI_JOB_NAME="CI lane linux-2"
SC_CI_LEGACY_JOB_NAME="Test + Integration"
SC_REFERENCE_ARTIFACT=self-compile-reference
SC_MEASUREMENT_ARTIFACT=self-compile-measurement
SC_LEDGER_ARTIFACT=self-compile-ledger
SC_DECLARATION_DIR=perf/self-compile-declarations
SC_RESOLUTIONS_FILE=perf/self-compile-ledger-resolutions.tsv
SC_CHECKPOINT_FILE=perf/self-compile-ledger-checkpoint.tsv
# When GitHub lists no PR for a merge commit, the ledger scans closed PRs into
# main, newest-updated first, at most this many pages of this size.
SC_PR_SCAN_PAGES=10
SC_PR_SCAN_PER_PAGE=100
# Maximum first-parent ancestor steps when immediate base/parent B is unbuildable
# (both hosted reference unavailable and in-place fallback failed).
SC_UNBUILDABLE_BASE_WALK_LIMIT=${TYPELISP_SELF_COMPILE_UNBUILDABLE_WALK_LIMIT:-5}

# The measured invocation. The output directory keeps the historical `-o`
# argument byte-for-byte (target/instruction-count-check/measure/...), so a
# value measured by this gate is directly comparable with the hosted values the
# retired checked row recorded: the -o path length changes the count.
SC_HARNESS_OUTPUT=target/instruction-count-check/measure
SC_HARNESS_LOG=self_compile-compile_cli_opt1-1.cachegrind.out
# The measurement procedure: the harness files that define the measured
# command, its environment, the Cachegrind flags and the Ir extraction. The
# measured argv, cwd and env are recorded separately. Build-recipe scripts are
# deliberately not part of it: they shape the compiler under test, so their
# effect is part of a PR's own cost, like a compiler source change.
SC_PROCEDURE_FILES="scripts/measure-instruction-counts.sh scripts/lib-benchmark.sh"

# Tolerance and bounds. TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM keeps its name
# and 5000 ppm default from the retired checked-row gate. The landed window
# uses it as is; the PR gate is narrower by the class-M bound, which is left as
# headroom: an undeclared PR within the PR window lands inside the landed
# window unless main's cost moved between its base and its parent.
SC_TOLERANCE_PPM=${TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM:-5000}
SC_RUNNER_VARIATION_IR=1000
SC_CLASS_S_WARN_IR=1000
SC_CLASS_S_FAIL_IR=10000
SC_CLASS_M_WARN_IR=10000
SC_CLASS_M_FAIL_PPM=1000

# sc_pr_gate_ppm_set  ->  SC_PR_GATE_PPM, the PR gate window: the landed window
# SC_TOLERANCE_PPM less the class-M bound, left as headroom for the interaction
# A a landing can add. The caller validates the tolerance override first, so a
# malformed one fails with its own message, not an arithmetic error here.
sc_pr_gate_ppm_set() {
    SC_PR_GATE_PPM=$((SC_TOLERANCE_PPM - SC_CLASS_M_FAIL_PPM))
}

# Reuse key and measurement identity: two measurements may be subtracted only
# when every one of these fields is equal. The kernel is
# recorded as info.kernel but not bound: Cachegrind counts guest user-space
# instructions of a static binary, and hosted runners alternate kernels. That
# field is not required, so a record published before it was recorded (it then
# carried key.kernel) stays readable; a missing kernel is simply unknown.
SC_COMPARABLE_KEYS="metric argv_normalized cwd env procedure key.image_os key.valgrind key.as key.ld key.workspace key.arch"
SC_RECORD_REQUIRED_KEYS="schema metric ir_count commit tree role argv argv_normalized cwd env procedure compiler_sha256 compiler_commit key.image_os key.valgrind key.as key.ld key.workspace key.arch info.image_version info.cpu authority"

sc_log() {
    printf '[self-compile] %s\n' "$*" >&2
}

# --- records --------------------------------------------------------------
# A record is a TSV of `key<TAB>value` lines. Values never contain tabs or
# newlines; sc_record_line enforces that when writing.

sc_record_get() {
    awk -F '\t' -v key="$2" '
        $1 == key { print substr($0, length($1) + 2); found = 1; exit }
        END { exit found ? 0 : 1 }
    ' "$1"
}

SC_RECORD_CR=$(printf '\r')
sc_record_line() {
    _srl_value=$2
    case "$_srl_value" in
        *'	'* | *'
'* | *"$SC_RECORD_CR"*) _srl_value=$(printf '%s' "$2" | tr '\t\r\n' '   ') ;;
    esac
    printf '%s\t%s\n' "$1" "$_srl_value"
}

sc_is_sha() {
    case "$1" in
        "" | *[!0-9a-f]*) return 1 ;;
    esac
    [ "${#1}" -eq 40 ]
}

sc_is_count() {
    case "$1" in
        "" | *[!0-9]* | 0*) return 1 ;;
    esac
    [ "${#1}" -le 15 ]
}

# sc_record_validate FILE [ROLE...]
#   Structural validation; prints the first problem and fails.
SC_RECORD_AWK='
    # Prefix values so awk never compares numeric-looking identities as numbers.
    # Match sc_record_get: first occurrence wins; retain the complete value.
    function record_read(file, slot,    line, key, pos) {
        while ((getline line < file) > 0) {
            pos = index(line, "\t")
            key = pos ? substr(line, 1, pos - 1) : line
            if (!((slot SUBSEP key) in rec))
                rec[slot, key] = "x" (pos ? substr(line, pos + 1) : "")
        }
        close(file)
    }
    function value(slot, key) { return substr(rec[slot, key], 2) }
    function problem(message) { print "record " ARGV[1] " " message; exit 1 }
'

sc_record_validate() {
    [ -f "$1" ] || { echo "missing record $1"; return 1; }
    awk -v required="$SC_RECORD_REQUIRED_KEYS" -v schema="$SC_RECORD_SCHEMA" -v metric="$SC_METRIC" "$SC_RECORD_AWK"'
        BEGIN {
            record_read(ARGV[1], 1)
            n = split(required, keys, " ")
            for (i = 1; i <= n; i++) {
                key = keys[i]
                if (!((1 SUBSEP key) in rec)) problem("lacks " key)
                if (length(value(1, key)) == 0) problem("has an empty " key)
            }
            if (rec[1, "schema"] != "x" schema) problem("has schema " value(1, "schema") ", expected " schema)
            if (rec[1, "metric"] != "x" metric) problem("measures " value(1, "metric") ", not " metric)
            count = value(1, "ir_count")
            if (count !~ /^[1-9][0-9]*$/ || length(count) > 15) problem("has a malformed ir_count")
            for (i = 1; i <= 2; i++) {
                key = i == 1 ? "commit" : "tree"
                sha = value(1, key)
                if (length(sha) != 40 || sha ~ /[^0-9a-f]/) problem("has a malformed " key)
            }
            if (rec[1, "compiler_commit"] != rec[1, "commit"])
                problem("measured a compiler stamped " value(1, "compiler_commit") ", not its commit")
            if (ARGC > 2) {
                wants = ""
                for (i = 2; i < ARGC; i++) {
                    if (rec[1, "role"] == "x" ARGV[i]) ok = 1
                    wants = wants (i == 2 ? "" : " ") ARGV[i]
                }
                if (!ok) problem("has role " value(1, "role") ", expected one of: " wants)
            }
            exit 0
        }' "$@"
}

# sc_records_comparable A B
#   Succeeds when every identity key matches; otherwise prints one line per
#   differing key and fails. A hosted record never compares with a local one.
sc_records_comparable() {
    awk -v keys="$SC_COMPARABLE_KEYS authority" "$SC_RECORD_AWK"'
        BEGIN {
            record_read(ARGV[1], 1)
            record_read(ARGV[2], 2)
            n = split(keys, names, " ")
            for (i = 1; i <= n; i++) {
                key = names[i]
                a = ((1 SUBSEP key) in rec) ? rec[1, key] : "x<missing>"
                b = ((2 SUBSEP key) in rec) ? rec[2, key] : "x<missing>"
                if (a != b || a == "xunknown" || a == "x<missing>") {
                    print key ": " substr(a, 2) " | " substr(b, 2)
                    bad = 1
                }
            }
            exit bad ? 1 : 0
        }' "$1" "$2"
}

# sc_same_commit_binary A B  ->  two records of one commit built with the same
# assembler and linker at the same workspace must have measured byte-identical
# compilers. Prints a problem and fails; succeeds (silently) when the check
# does not apply.
sc_same_commit_binary() {
    [ "$(sc_record_get "$1" commit)" = "$(sc_record_get "$2" commit)" ] || return 0
    [ "$(sc_record_get "$1" key.as)" = "$(sc_record_get "$2" key.as)" ] || return 0
    [ "$(sc_record_get "$1" key.ld)" = "$(sc_record_get "$2" key.ld)" ] || return 0
    [ "$(sc_record_get "$1" key.workspace)" = "$(sc_record_get "$2" key.workspace)" ] || return 0
    [ "$(sc_record_get "$1" compiler_sha256)" = "$(sc_record_get "$2" compiler_sha256)" ] || {
        echo "commit $(sc_record_get "$1" commit) built with the same as/ld measured two different compilers: $(sc_record_get "$1" compiler_sha256) | $(sc_record_get "$2" compiler_sha256)"
        return 1
    }
}

# sc_records_same_compiler A B
#   Two measurements of one tree. The fixpoint compiler is stamped with its
#   source commit in a separate static field, so builds of one tree from two
#   commits (a tested merge and its squash) differ there. Two measurements of
#   one commit must have measured byte-identical compilers.
#   Prints `identical` or `commit-stamped`; prints a problem and fails otherwise.
sc_records_same_compiler() {
    [ "$(sc_record_get "$1" tree)" = "$(sc_record_get "$2" tree)" ] || {
        echo "trees differ: $(sc_record_get "$1" tree) | $(sc_record_get "$2" tree)"
        return 1
    }
    if [ "$(sc_record_get "$1" commit)" != "$(sc_record_get "$2" commit)" ]; then
        echo commit-stamped
        return 0
    fi
    [ "$(sc_record_get "$1" compiler_sha256)" = "$(sc_record_get "$2" compiler_sha256)" ] || {
        echo "one commit, different compilers: $(sc_record_get "$1" compiler_sha256) | $(sc_record_get "$2" compiler_sha256)"
        return 1
    }
    echo identical
}

# --- exact integer arithmetic ---------------------------------------------
# Counts reach 1.2e11 and windows multiply them by 1e6 and by a declared ppm
# with decimals, past 64-bit shell arithmetic and double precision. Every
# boundary is decided on decimal strings instead.
SC_BN_AWK='
function bn_strip(a,    s) {
    s = ""
    if (substr(a, 1, 1) == "-") { s = "-"; a = substr(a, 2) }
    else if (substr(a, 1, 1) == "+") { a = substr(a, 2) }
    sub(/^0+/, "", a)
    if (a == "") return "0"
    return s a
}
function bn_neg(a) {
    a = bn_strip(a)
    if (a == "0") return a
    return substr(a, 1, 1) == "-" ? substr(a, 2) : "-" a
}
function bn_abs(a) {
    a = bn_strip(a)
    return substr(a, 1, 1) == "-" ? substr(a, 2) : a
}
function bn_cmp_mag(a, b) {
    if (length(a) != length(b)) return length(a) < length(b) ? -1 : 1
    if (a == b) return 0
    return a < b ? -1 : 1
}
function bn_cmp(a, b,    na, nb) {
    a = bn_strip(a); b = bn_strip(b)
    na = substr(a, 1, 1) == "-"; nb = substr(b, 1, 1) == "-"
    if (na && !nb) return -1
    if (!na && nb) return 1
    if (na) return -bn_cmp_mag(substr(a, 2), substr(b, 2))
    return bn_cmp_mag(a, b)
}
function bn_add_mag(a, b,    i, j, c, d, r) {
    r = ""; c = 0; i = length(a); j = length(b)
    while (i > 0 || j > 0 || c > 0) {
        d = c + (i > 0 ? substr(a, i, 1) + 0 : 0) + (j > 0 ? substr(b, j, 1) + 0 : 0)
        r = (d % 10) r; c = int(d / 10); i--; j--
    }
    return bn_strip(r)
}
function bn_sub_mag(a, b,    i, j, c, d, r) {
    r = ""; c = 0; i = length(a); j = length(b)
    while (i > 0) {
        d = substr(a, i, 1) - c - (j > 0 ? substr(b, j, 1) : 0)
        if (d < 0) { d += 10; c = 1 } else { c = 0 }
        r = d r; i--; j--
    }
    return bn_strip(r)
}
function bn_add(a, b,    na, nb, ma, mb, k, r) {
    a = bn_strip(a); b = bn_strip(b)
    na = substr(a, 1, 1) == "-"; nb = substr(b, 1, 1) == "-"
    ma = na ? substr(a, 2) : a; mb = nb ? substr(b, 2) : b
    if (na == nb) { r = bn_add_mag(ma, mb); return na ? bn_neg(r) : r }
    k = bn_cmp_mag(ma, mb)
    if (k == 0) return "0"
    if (k > 0) { r = bn_sub_mag(ma, mb); return na ? bn_neg(r) : r }
    r = bn_sub_mag(mb, ma); return nb ? bn_neg(r) : r
}
function bn_sub(a, b) { return bn_add(a, bn_neg(b)) }
function bn_mul(a, b,    na, nb, i, j, la, lb, res, k, c, r) {
    a = bn_strip(a); b = bn_strip(b)
    na = substr(a, 1, 1) == "-"; nb = substr(b, 1, 1) == "-"
    if (na) a = substr(a, 2)
    if (nb) b = substr(b, 2)
    la = length(a); lb = length(b)
    for (k = 0; k < la + lb; k++) res[k] = 0
    for (i = 0; i < la; i++)
        for (j = 0; j < lb; j++)
            res[i + j] += substr(a, la - i, 1) * substr(b, lb - j, 1)
    c = 0; r = ""
    for (k = 0; k < la + lb; k++) { res[k] += c; r = (res[k] % 10) r; c = int(res[k] / 10) }
    while (c > 0) { r = (c % 10) r; c = int(c / 10) }
    r = bn_strip(r)
    return (na != nb) ? bn_neg(r) : r
}
function bn_pow10(k,    r) { r = "1"; while (k-- > 0) r = r "0"; return r }
# A finite signed decimal into numerator and power-of-ten scale.
function dec_parse(s,    m) {
    if (s !~ /^[+-]?[0-9]+(\.[0-9]+)?$/) return 0
    dec_sign = substr(s, 1, 1) == "-" ? "-" : ""
    sub(/^[+-]/, "", s)
    if (index(s, ".") > 0) {
        dec_scale = length(s) - index(s, ".")
        sub(/\./, "", s)
    } else {
        dec_scale = 0
    }
    dec_num = bn_strip(dec_sign s)
    return 1
}
'

# sc_bn OP A [B]  ->  add, sub, mul, cmp, abs, neg
sc_bn() {
    awk -v op="$1" -v a="$2" -v b="${3:-0}" "$SC_BN_AWK"'
        BEGIN {
            if (op == "add") print bn_add(a, b)
            else if (op == "sub") print bn_sub(a, b)
            else if (op == "mul") print bn_mul(a, b)
            else if (op == "cmp") print bn_cmp(a, b)
            else if (op == "abs") print bn_abs(a)
            else if (op == "neg") print bn_neg(a)
            else exit 2
        }'
}

# sc_window DELTA BASE DECLARED_PPM TOLERANCE_PPM [DECLARED_BASE]
#   Prints `in` when |DELTA*1e6 - DECLARED*DECLARED_BASE| <= TOLERANCE*BASE,
#   using exact integers, else `out`. DECLARED is a finite signed decimal;
#   DECLARED_BASE defaults to BASE and is only needed for a nonzero declaration.
sc_window() {
    awk -v delta="$1" -v base="$2" -v declared="$3" -v tol="$4" \
        -v declared_base="${5-$2}" "$SC_BN_AWK"'
        BEGIN {
            if (!dec_parse(declared)) { print "malformed"; exit 2 }
            center = "0"
            if (dec_num != "0") {
                if (declared_base !~ /^[1-9][0-9]*$/) { print "malformed"; exit 2 }
                center = bn_mul(dec_num, declared_base)
            }
            scale = bn_pow10(dec_scale)
            lhs = bn_abs(bn_sub(bn_mul(bn_mul(delta, "1000000"), scale), center))
            rhs = bn_mul(bn_mul(tol, scale), base)
            print (bn_cmp(lhs, rhs) <= 0) ? "in" : "out"
        }'
}

# sc_ppm_exceeds VALUE BASE PPM  ->  `yes` when |VALUE|*1e6 > PPM*BASE.
sc_ppm_exceeds() {
    awk -v v="$1" -v base="$2" -v ppm="$3" "$SC_BN_AWK"'
        BEGIN {
            print (bn_cmp(bn_mul(bn_abs(v), "1000000"), bn_mul(ppm, base)) > 0) ? "yes" : "no"
        }'
}

# sc_abs_exceeds VALUE BOUND  ->  `yes` when |VALUE| > BOUND.
sc_abs_exceeds() {
    awk -v v="$1" -v bound="$2" "$SC_BN_AWK"'
        BEGIN { print (bn_cmp(bn_abs(v), bound) > 0) ? "yes" : "no" }'
}

# sc_decimal_cmp A B  ->  -1, 0 or 1 for two finite signed decimals.
sc_decimal_cmp() {
    awk -v a="$1" -v b="$2" "$SC_BN_AWK"'
        BEGIN {
            if (!dec_parse(a)) exit 2
            an = dec_num; as = dec_scale
            if (!dec_parse(b)) exit 2
            bnum = dec_num; bs = dec_scale
            print bn_cmp(bn_mul(an, bn_pow10(bs)), bn_mul(bnum, bn_pow10(as)))
        }'
}

# Display only: ppm of BASE with three decimals. Decisions never use it.
sc_ppm_display() {
    awk -v v="$1" -v base="$2" 'BEGIN { printf "%+.3f", (v * 1000000.0) / base }'
}

sc_signed() {
    case "$1" in
        -*) printf '%s' "$1" ;;
        0) printf '0' ;;
        *) printf '+%s' "$1" ;;
    esac
}

# --- declarations ----------------------------------------------------------

# sc_declaration_parse FILE  ->  prints the declared ppm, or a diagnostic and
# fails. Exactly one line: metric, finite signed decimal ppm, non-empty reason.
sc_declaration_parse() {
    awk -F '\t' -v metric="$SC_METRIC" '
        { sub(/\r$/, "") }
        NF == 0 || $0 == "" { blank++; next }
        { lines++; line = $0; fields = NF; f1 = $1; f2 = $2; f3 = $3 }
        END {
            if (lines != 1) { print "declaration must have exactly one non-empty line, found " lines; exit 1 }
            if (fields != 3) { print "declaration needs three tab-separated fields: metric, ppm, reason"; exit 1 }
            if (f1 != metric) { print "declaration names " f1 ", expected " metric; exit 1 }
            if (f2 !~ /^[+-]?[0-9]+(\.[0-9]+)?$/) { print "declared ppm is not a finite signed decimal: " f2; exit 1 }
            if (f3 ~ /^[[:space:]]*$/) { print "declaration has an empty reason"; exit 1 }
            print f2
        }
    ' "$1"
}

# sc_declaration_diff_check PR NAME_STATUS_FILE B_HAS_OWN
#   NAME_STATUS_FILE is `git diff --name-status -M B T -- perf/self-compile-declarations`.
#   Prints one violation per line and fails when there is any: a PR may add only
#   its own pr-<PR>.tsv, and only when B lacks it; it may never add another PR's
#   declaration or modify, delete or rename one already present in B.
sc_declaration_diff_check() {
    awk -F '\t' -v pr="$1" -v b_has_own="$3" -v dir="$SC_DECLARATION_DIR" '
        { sub(/\r$/, "") }
        NF == 0 { next }
        {
            status = substr($1, 1, 1)
            own = dir "/pr-" pr ".tsv"
            if (status == "A") {
                if ($2 != own) { print "adds a declaration that is not this PR'"'"'s (" own "): " $2; bad = 1 }
            } else if (status == "M" || status == "T") {
                print "modifies a merged declaration: " $2; bad = 1
            } else if (status == "D") {
                print "deletes a merged declaration: " $2; bad = 1
            } else if (status == "R" || status == "C") {
                print "renames or copies a declaration: " $2 " -> " $3; bad = 1
            } else {
                print "unexpected change " $1 ": " $2; bad = 1
            }
        }
        END {
            if (b_has_own == "yes") { print "the base already carries " dir "/pr-" pr ".tsv"; bad = 1 }
            exit bad ? 1 : 0
        }
    ' "$2"
}

# --- PR gate -------------------------------------------------------------------

# sc_gate_decide HEAD_REC BASE_REC DECLARED  ->  writes key/value lines:
# own, ppm, status, routing. DECLARED is `none` or a finite signed decimal.
# The window is SC_PR_GATE_PPM: the landed window SC_TOLERANCE_PPM less the
# class-M bound, left as headroom for the interaction A a landing can add. An
# undeclared PR within it lands inside the landed window unless main's cost
# moved between its base and its parent.
sc_gate_decide() {
    _sgd_now=$(sc_record_get "$1" ir_count)
    _sgd_base=$(sc_record_get "$2" ir_count)
    _sgd_own=$(sc_bn sub "$_sgd_now" "$_sgd_base")
    _sgd_declared=$3
    _sgd_d=$_sgd_declared
    [ "$_sgd_d" = none ] && _sgd_d=0
    _sgd_window=$(sc_window "$_sgd_own" "$_sgd_base" "$_sgd_d" "$SC_PR_GATE_PPM")
    if [ "$_sgd_window" = in ]; then
        _sgd_status=ok
        [ "$_sgd_declared" != none ] && _sgd_status=declared-ok
    elif [ "$_sgd_declared" != none ]; then
        _sgd_status=DECLARATION-MISMATCH
    elif [ "$(sc_bn cmp "$_sgd_own" 0)" -gt 0 ]; then
        _sgd_status=REGRESSION
    else
        _sgd_status=IMPROVEMENT
    fi
    # A cost beyond +5000 ppm, declared or measured, is non-routine; an
    # improvement beyond -5000 ppm must have its source explained.
    _sgd_routing=routine
    if [ "$(sc_ppm_exceeds "$_sgd_own" "$_sgd_base" 5000)" = yes ]; then
        if [ "$(sc_bn cmp "$_sgd_own" 0)" -gt 0 ]; then
            _sgd_routing=non-routine
        else
            _sgd_routing=explain-improvement
        fi
    fi
    if [ "$_sgd_declared" != none ]; then
        if [ "$(sc_decimal_cmp "$_sgd_declared" 5000)" -gt 0 ]; then
            _sgd_routing=non-routine
        elif [ "$(sc_decimal_cmp "$_sgd_declared" -5000)" -lt 0 ] && [ "$_sgd_routing" = routine ]; then
            _sgd_routing=explain-improvement
        fi
    fi
    _sgd_variation=no
    if [ "$(sc_abs_exceeds "$_sgd_own" "$SC_RUNNER_VARIATION_IR")" = no ]; then
        _sgd_variation=yes
    fi
    sc_record_line own "$_sgd_own"
    sc_record_line own_ppm "$(sc_ppm_display "$_sgd_own" "$_sgd_base")"
    sc_record_line declared_ppm "$_sgd_declared"
    sc_record_line tolerance_ppm "$SC_PR_GATE_PPM"
    sc_record_line status "$_sgd_status"
    sc_record_line routing "$_sgd_routing"
    sc_record_line within_runner_variation_bound "$_sgd_variation"
}

# --- reference selection ------------------------------------------------------

# The workflow runs request is already scoped by workflow, event, branch and
# SHA. An empty result after client-side filtering does not prove absence.
sc_reference_runs_state() {
    jq -ers '
        if length != 1 then error("expected one runs response") else .[0] end
        | if ((.workflow_runs | type) != "array")
            or ((.total_count | type) != "number")
            or (.total_count < (.workflow_runs | length))
            or (.total_count != (.total_count | floor))
          then error("invalid workflow runs response")
          elif .total_count == 0 then "zero"
          elif (.workflow_runs | length) > 0 then "present"
          else error("empty page with a positive workflow run count")
          end' "$1"
}

# sc_select_reference_run RUNS_JSON REPO COMMIT
#   RUNS_JSON is the reference workflow's runs list for head_sha=COMMIT. Prints
#   `id<TAB>attempt<TAB>status<TAB>conclusion` of the newest run that is a push
#   to main of the reviewed workflow in this repository, or nothing. A run's
#   status can be in_progress before the named reference job has started.
sc_select_reference_run() {
    _ssrr_result=$(jq -r --arg repo "$2" --arg sha "$3" --arg path "$SC_REFERENCE_WORKFLOW" '
        [.workflow_runs[]
         | select(.event == "push"
                  and .head_branch == "main"
                  and .head_sha == $sha
                  and .path == $path
                  and .repository.full_name == $repo
                  and .head_repository.full_name == $repo)]
        | sort_by(.run_number, .id) | last // empty
        | [(.id | tostring), (.run_attempt | tostring), .status, (.conclusion // "")]
        | @tsv' "$1") || return 1
    [ -z "$_ssrr_result" ] || printf '%s\n' "$_ssrr_result" | tr -d '\r'
}

# sc_job_latest JOBS_JSON NAME  ->  `attempt<TAB>status<TAB>conclusion` of the
# named job's latest executed instance in a run's all-attempts job list, or
# nothing. "Re-run failed jobs" copies every job it does not re-run into the
# new attempt, with that attempt's number but the original runner, start and
# completion; such a copy uploaded nothing, so it resolves to the instance it
# copies. A later instance, including a queued re-run, replaces earlier ones.
sc_job_latest() {
    _sjl_result=$(jq -r --arg name "$2" '
        def executed(j):
            if (j | length) > 1
               and j[-1].started_at != null
               and j[-1].started_at == j[-2].started_at
               and j[-1].completed_at == j[-2].completed_at
               and j[-1].runner_name == j[-2].runner_name
            then executed(j[:-1]) else j[-1] end;
        [.jobs[] | select(.name == $name)] | sort_by(.run_attempt)
        | if length == 0 then empty else executed(.) end
        | [(.run_attempt | tostring), .status, (.conclusion // "")] | @tsv' "$1") || return 1
    [ -z "$_sjl_result" ] || printf '%s\n' "$_sjl_result" | tr -d '\r'
}

# sc_run_coalesced RUN_CONCLUSION JOBS_JSON  ->  succeeds when a cancelled run
# never started its `measure` job (no such job, or its latest instance has no
# start or no steps): `measure` coalesces to the newest main commit, so a merge
# burst cancels the pending runs it supersedes. A measurement that started and
# was then cancelled or timed out is not coalesced.
sc_run_coalesced() {
    [ "$1" = cancelled ] || return 1
    jq -e --arg name "$SC_REFERENCE_JOB_NAME" '[.jobs[] | select(.name == $name)]
        | sort_by(.run_attempt) | last
        | . == null or .started_at == null or ((.steps // []) | length) == 0' "$2" >/dev/null 2>&1
}

# sc_reference_poll_delay STATUS WAITED WAIT_LIMIT INTERVAL
#   Print the next sleep duration, or return 1 when polling should stop.
#   The limit is measured from the first lookup. Only a running reference is
#   polled: a queued job cannot publish a reference within a few polls (and
#   may need this runner's slot), so the caller falls back at once.
sc_reference_poll_delay() {
    [ "$1" = in_progress ] || return 1
    _srpd_left=$(($3 - $2))
    [ "$_srpd_left" -gt 0 ] || return 1
    _srpd_delay=$4
    [ "$_srpd_delay" -gt 0 ] || _srpd_delay=1
    [ "$_srpd_delay" -le "$_srpd_left" ] || _srpd_delay=$_srpd_left
    printf '%s\n' "$_srpd_delay"
}

# sc_select_artifact LISTING NAME RUN  ->  the id of the newest unexpired
# artifact called NAME uploaded by RUN, or nothing. A run's listing holds
# every attempt's upload of a name (an upload cannot remove an earlier
# attempt's artifact), so the newest is the latest attempt's; the record it
# holds is then bound to the producing attempt.
sc_select_artifact() {
    jq -r --arg name "$2" --argjson run "$3" '
        [.artifacts[] | select(.name == $name and .expired == false and .workflow_run.id == $run)]
        | sort_by(.id) | last // empty | .id | tostring' "$1" | tr -d '\r'
}

# sc_select_pr_run RUNS_JSON REPO HEAD  ->  the id of the newest successful
# pull_request CI run of this repository's ci.yml for HEAD, or nothing.
sc_select_pr_run() {
    jq -r --arg repo "$2" --arg h "$3" --arg path "$SC_CI_WORKFLOW" '
        [.workflow_runs[]
         | select(.event == "pull_request" and .head_sha == $h and .path == $path
                  and .repository.full_name == $repo
                  and .status == "completed" and .conclusion == "success")]
        | sort_by(.run_number, .id) | last // empty | .id | tostring' "$1" | tr -d '\r'
}

# sc_merged_prs PULLS_JSON COMMIT  ->  `number<TAB>head` of each distinct PR in
# the listing that merged into main with COMMIT as its merge commit.
sc_merged_prs() {
    jq -r --arg c "$2" '
        [.[] | select(.merge_commit_sha == $c and .merged_at != null and .base.ref == "main")]
        | unique_by(.number) | .[] | [(.number | tostring), .head.sha] | @tsv' "$1" | tr -d '\r'
}

# sc_pr_page_ends PULLS_JSON PER_PAGE SINCE  ->  succeeds when a listing sorted
# newest-updated first needs no further page: it ended (a short page) or has
# reached a PR last updated before SINCE (seconds since the epoch).
sc_pr_page_ends() {
    jq -e --argjson n "$2" --argjson since "$3" '
        length < $n or ([.[].updated_at | fromdateiso8601] | min) < $since' "$1" >/dev/null
}

# sc_same_repository RECORDED EXPECTED  ->  succeeds when a record's
# run.repository names EXPECTED. The repository moved from
# JoNil-Botta/typelisp to JoNil/typelisp on 2026-12-07 (#10940): records
# produced before the move carry that one old slug.
sc_same_repository() {
    [ "$1" = "$2" ] ||
        { [ "$1" = JoNil-Botta/typelisp ] && [ "$2" = JoNil/typelisp ]; }
}

# sc_same_workflow_ref RECORDED EXPECTED_REPO  ->  succeeds when a record's
# run.workflow_ref is the reference workflow on main of EXPECTED_REPO
# (sc_same_repository).
sc_same_workflow_ref() {
    _sswr_repo=${1%%/.github/*}
    sc_same_repository "$_sswr_repo" "$2" &&
        [ "${1#"$_sswr_repo"}" = "/$SC_REFERENCE_WORKFLOW@refs/heads/main" ]
}

# sc_reference_record_provenance_check REF REPO RUN_ID ATTEMPT COMMIT EXPECT_ROLE
#   Structural and producer-provenance validation of a downloaded reference
#   record, independent of runner/procedure identity comparability. Prints
#   every problem; fails on any.
sc_reference_record_provenance_check() {
    _srrc_ref=$1
    _srrc_status=0
    _srrc_msg=$(sc_record_validate "$_srrc_ref" "$6") || { echo "$_srrc_msg"; return 1; }
    [ "$(sc_record_get "$_srrc_ref" commit)" = "$5" ] || {
        echo "record commit $(sc_record_get "$_srrc_ref" commit) is not $5"
        _srrc_status=1
    }
    [ "$(sc_record_get "$_srrc_ref" authority)" = hosted ] || {
        echo "record authority is $(sc_record_get "$_srrc_ref" authority), not hosted"
        _srrc_status=1
    }
    sc_same_repository "$(sc_record_get "$_srrc_ref" run.repository 2>/dev/null || true)" "$2" || {
        echo "record repository $(sc_record_get "$_srrc_ref" run.repository 2>/dev/null || true) is not $2"
        _srrc_status=1
    }
    [ "$(sc_record_get "$_srrc_ref" run.id 2>/dev/null || true)" = "$3" ] || {
        echo "record run $(sc_record_get "$_srrc_ref" run.id 2>/dev/null || true) is not producer run $3"
        _srrc_status=1
    }
    [ "$(sc_record_get "$_srrc_ref" run.attempt 2>/dev/null || true)" = "$4" ] || {
        echo "record attempt $(sc_record_get "$_srrc_ref" run.attempt 2>/dev/null || true) is not the producer's latest attempt $4"
        _srrc_status=1
    }
    [ "$(sc_record_get "$_srrc_ref" run.event 2>/dev/null || true)" = push ] || {
        echo "record event $(sc_record_get "$_srrc_ref" run.event 2>/dev/null || true) is not push"
        _srrc_status=1
    }
    sc_same_workflow_ref "$(sc_record_get "$_srrc_ref" run.workflow_ref 2>/dev/null || true)" "$2" || {
        echo "record workflow $(sc_record_get "$_srrc_ref" run.workflow_ref 2>/dev/null || true) is not $2/$SC_REFERENCE_WORKFLOW@refs/heads/main"
        _srrc_status=1
    }
    return "$_srrc_status"
}

# sc_reference_record_check REF HEAD REPO RUN_ID ATTEMPT COMMIT EXPECT_ROLE
#   Binds a downloaded record to the run that produced it and to the commit it
#   claims, then requires a comparable measurement identity with HEAD. Prints
#   every problem; fails on any.
sc_reference_record_check() {
    _srrc_all_status=0
    _srrc_msg=$(sc_record_validate "$1" "$7") || { echo "$_srrc_msg"; return 1; }
    sc_reference_record_provenance_check "$1" "$3" "$4" "$5" "$6" "$7" || _srrc_all_status=1
    if ! _srrc_diff=$(sc_records_comparable "$2" "$1"); then
        printf '%s\n' "$_srrc_diff" | sed 's/^/identity differs: /'
        _srrc_all_status=1
    fi
    return "$_srrc_all_status"
}

# --- ledger -------------------------------------------------------------------

# sc_ledger_entry INPUT_DIR  ->  writes an entry (key/value lines) on stdout.
# INPUT_DIR holds:
#   commit, parent              the merge c and its first parent p
#   tree.commit, tree.parent    their trees
#   parent.tsv, landed.tsv      a comparable measurement pair of p and c
#   pr.tsv                      optional: the merged PR's result, with
#   pr-head.tsv, pr-base.tsv    its own head (T) and base (B) records
#   rep-head.tsv, rep-base.tsv  optional: T and B reproduced in the landed
#                               pair's identity when the PR's differs
#   merges-between              optional: the B..p merges, one per line
#   coalesced, coalesced.tsv    optional: the merges between p and c whose push
#                               runs were coalesced, and their PRs' own costs
#                               (or coalesced-problem)
#   binary-problem              optional: a same-commit compiler mismatch
# The entry is classified S (the landed tree is the tested tree) or M, with
# exact bounds, the landed gate window, and every failure named.
sc_ledger_entry() {
    _sle_dir=$1
    _sle_c=$(cat "$_sle_dir/commit")
    _sle_p=$(cat "$_sle_dir/parent")
    _sle_tc=$(cat "$_sle_dir/tree.commit")
    _sle_tp=$(cat "$_sle_dir/tree.parent")
    _sle_failures=
    _sle_warnings=
    sc_record_line schema "$SC_ENTRY_SCHEMA"
    sc_record_line commit "$_sle_c"
    sc_record_line parent "$_sle_p"
    if [ -f "$_sle_dir/git-parent" ]; then
        sc_record_line git_parent "$(cat "$_sle_dir/git-parent")"
        sc_record_line effective_parent "$_sle_p"
    fi

    # The step must subtract a comparable pair of p and c.
    _sle_pair_ok=yes
    if ! _sle_m=$(sc_record_validate "$_sle_dir/landed.tsv") ||
        ! _sle_m2=$(sc_record_validate "$_sle_dir/parent.tsv"); then
        _sle_pair_ok=no
        sc_record_line pair_problem "${_sle_m:-}${_sle_m2:-}"
    elif [ "$(sc_record_get "$_sle_dir/landed.tsv" commit)" != "$_sle_c" ] ||
        [ "$(sc_record_get "$_sle_dir/parent.tsv" commit)" != "$_sle_p" ] ||
        [ "$(sc_record_get "$_sle_dir/landed.tsv" tree)" != "$_sle_tc" ] ||
        [ "$(sc_record_get "$_sle_dir/parent.tsv" tree)" != "$_sle_tp" ]; then
        _sle_pair_ok=no
        sc_record_line pair_problem "pair records do not measure commit $_sle_c and parent $_sle_p"
    elif ! _sle_d=$(sc_records_comparable "$_sle_dir/parent.tsv" "$_sle_dir/landed.tsv"); then
        _sle_pair_ok=no
        sc_record_line pair_problem "$(printf '%s' "$_sle_d" | tr '\n' ';')"
    fi
    if [ "$_sle_pair_ok" != yes ]; then
        sc_record_line class none
        sc_ledger_finish comparability ""
        return 0
    fi
    _sle_mc=$(sc_record_get "$_sle_dir/landed.tsv" ir_count)
    _sle_mp=$(sc_record_get "$_sle_dir/parent.tsv" ir_count)
    _sle_step=$(sc_bn sub "$_sle_mc" "$_sle_mp")
    sc_record_line m_parent "$_sle_mp"
    sc_record_line m_commit "$_sle_mc"
    sc_record_line step "$_sle_step"
    sc_record_line step_ppm "$(sc_ppm_display "$_sle_step" "$_sle_mp")"
    # No run measured a coalesced merge: the step spans it, so its PR's own
    # cost is subtracted with c's and the window and A bound the residual of
    # the whole span with the same tolerances.
    _sle_cown=0
    _sle_cproblem=
    if [ -s "$_sle_dir/coalesced" ]; then
        sc_record_line coalesced "$(tr '\n' ' ' < "$_sle_dir/coalesced" | sed 's/ *$//')"
        if [ -f "$_sle_dir/coalesced-problem" ] || [ ! -f "$_sle_dir/coalesced.tsv" ]; then
            _sle_cproblem=$(cut -f2 "$_sle_dir/coalesced-problem" 2>/dev/null || echo "not attributed")
            sc_record_line coalesced_problem "$_sle_cproblem"
        fi
        if [ ! -f "$_sle_dir/coalesced.tsv" ] || grep -q '^attribution' "$_sle_dir/coalesced-problem" 2>/dev/null; then
            sc_record_line class none
            sc_record_line attribution missing
            sc_ledger_finish "$_sle_failures attribution" ""
            return 0
        fi
        for _sle_o in $(cut -f3 "$_sle_dir/coalesced.tsv"); do
            _sle_cown=$(sc_bn add "$_sle_cown" "$_sle_o")
        done
        sc_record_line coalesced_own "$_sle_cown"
    fi
    # Two measurements of one commit with the same as/ld that measured
    # different compilers: the measured values are not trusted as one identity.
    if [ -s "$_sle_dir/binary-problem" ]; then
        sc_record_line binary_problem "$(tr '\n' ';' < "$_sle_dir/binary-problem")"
        _sle_failures="$_sle_failures comparability"
    fi
    sc_record_line pair_identity "$(sc_record_get "$_sle_dir/landed.tsv" info.kernel 2>/dev/null || echo unknown)|$(sc_record_get "$_sle_dir/landed.tsv" key.valgrind)|$(sc_record_get "$_sle_dir/landed.tsv" key.as)|$(sc_record_get "$_sle_dir/landed.tsv" procedure)"

    # The PR's declaration uses its originally measured base B. The landed
    # window applies the full SC_TOLERANCE_PPM to the landed parent p.
    _sle_declared=none
    _sle_mb=
    if [ -f "$_sle_dir/pr.tsv" ]; then
        _sle_declared=$(sc_record_get "$_sle_dir/pr.tsv" declared_ppm 2>/dev/null || echo none)
        _sle_mb=$(sc_record_get "$_sle_dir/pr-base.tsv" ir_count 2>/dev/null || true)
    fi
    _sle_d=$_sle_declared
    [ "$_sle_d" = none ] && _sle_d=0
    if [ -z "$_sle_cproblem" ] &&
        [ "$(sc_window "$(sc_bn sub "$_sle_step" "$_sle_cown")" "$_sle_mp" "$_sle_d" "$SC_TOLERANCE_PPM" "$_sle_mb")" != in ]; then
        _sle_failures="$_sle_failures landed-gate-window"
    fi
    if [ "$(sc_ppm_exceeds "$_sle_step" "$_sle_mp" 5000)" = yes ]; then
        if [ "$(sc_bn cmp "$_sle_step" 0)" -gt 0 ]; then
            sc_record_line routing non-routine
        else
            sc_record_line routing explain-improvement
        fi
    fi

    # Attribution: the merged PR's own CI result.
    if [ ! -f "$_sle_dir/pr.tsv" ] || [ ! -f "$_sle_dir/pr-head.tsv" ] || [ ! -f "$_sle_dir/pr-base.tsv" ]; then
        sc_record_line class none
        sc_record_line attribution missing
        sc_ledger_finish "$_sle_failures attribution" "$_sle_warnings"
        return 0
    fi
    _sle_own_original=$(sc_record_get "$_sle_dir/pr.tsv" own)
    sc_record_line pr "$(sc_record_get "$_sle_dir/pr.tsv" pr)"
    sc_record_line pr_head "$(sc_record_get "$_sle_dir/pr.tsv" head)"
    sc_record_line pr_tested_merge "$(sc_record_get "$_sle_dir/pr.tsv" merge)"
    sc_record_line pr_tested_base "$(sc_record_get "$_sle_dir/pr.tsv" base)"
    sc_record_line declared_ppm "$_sle_declared"
    sc_record_line own_original "$_sle_own_original"

    # The PR's T and B must be comparable with the landed pair: its own report
    # when its identity matches, else its comparison reproduced in the landed
    # pair's identity (rep-head.tsv, rep-base.tsv), with the original kept.
    _sle_th=
    _sle_tbr=
    _sle_reproduced=no
    if ! _sle_pdiff=$(sc_records_comparable "$_sle_dir/pr-head.tsv" "$_sle_dir/landed.tsv"); then
        sc_record_line pr_identity_differences "$(printf '%s' "$_sle_pdiff" | tr '\n' ';')"
    fi
    if sc_records_comparable "$_sle_dir/pr-head.tsv" "$_sle_dir/landed.tsv" >/dev/null &&
        sc_records_comparable "$_sle_dir/pr-base.tsv" "$_sle_dir/landed.tsv" >/dev/null; then
        _sle_th=$_sle_dir/pr-head.tsv
        _sle_tbr=$_sle_dir/pr-base.tsv
        sc_record_line own_source "PR report"
    elif [ -f "$_sle_dir/rep-head.tsv" ] && [ -f "$_sle_dir/rep-base.tsv" ] &&
        sc_record_validate "$_sle_dir/rep-head.tsv" >/dev/null &&
        sc_record_validate "$_sle_dir/rep-base.tsv" >/dev/null &&
        [ "$(sc_record_get "$_sle_dir/rep-head.tsv" tree)" = "$(sc_record_get "$_sle_dir/pr-head.tsv" tree)" ] &&
        [ "$(sc_record_get "$_sle_dir/rep-base.tsv" tree)" = "$(sc_record_get "$_sle_dir/pr-base.tsv" tree)" ] &&
        sc_records_comparable "$_sle_dir/rep-head.tsv" "$_sle_dir/landed.tsv" >/dev/null &&
        sc_records_comparable "$_sle_dir/rep-base.tsv" "$_sle_dir/landed.tsv" >/dev/null; then
        _sle_th=$_sle_dir/rep-head.tsv
        _sle_tbr=$_sle_dir/rep-base.tsv
        _sle_reproduced=yes
        sc_record_line own_source "reproduced in the landed pair's identity"
    else
        sc_record_line class none
        sc_record_line detail "the PR's measurement identity differs from the landed pair and was not reproduced"
        sc_ledger_finish "$_sle_failures comparability" "$_sle_warnings"
        return 0
    fi
    _sle_tt=$(sc_record_get "$_sle_th" tree)
    _sle_tb=$(sc_record_get "$_sle_tbr" tree)
    _sle_mt=$(sc_record_get "$_sle_th" ir_count)
    # own: the PR-reported cost, from its own T and B in its own identity.
    # The comparable own (reproduced or the same) is what A subtracts.
    _sle_own_reported=$(sc_bn sub "$(sc_record_get "$_sle_dir/pr-head.tsv" ir_count)" \
        "$(sc_record_get "$_sle_dir/pr-base.tsv" ir_count)")
    _sle_own=$(sc_bn sub "$_sle_mt" "$(sc_record_get "$_sle_tbr" ir_count)")
    if [ -n "$_sle_cproblem" ]; then
        # A coalesced merge's own is only reported: the span's residual is not
        # computed, and a reviewed resolution can name the failure.
        sc_record_line own "$(sc_bn add "$_sle_own_reported" "$_sle_cown")"
        sc_record_line class none
        sc_ledger_finish "$_sle_failures comparability" "$_sle_warnings"
        return 0
    fi
    _sle_a=$(sc_bn sub "$(sc_bn sub "$_sle_step" "$_sle_own")" "$_sle_cown")
    sc_record_line own "$(sc_bn add "$_sle_own_reported" "$_sle_cown")"
    if [ "$_sle_reproduced" = yes ]; then
        sc_record_line own_reproduced "$(sc_bn add "$_sle_own" "$_sle_cown")"
    fi
    sc_record_line a "$_sle_a"
    sc_record_line a_ppm "$(sc_ppm_display "$_sle_a" "$_sle_mp")"

    if [ "$_sle_tt" = "$_sle_tc" ]; then
        _sle_class=S
        # Reproduction residual. In one identity: the landed tree against the
        # PR's measurement of the same tree. Reproduced: the reproduced own
        # cost against the reported one, two deltas of the same T and B trees,
        # each taken within one identity (the comparable paired-delta form).
        if [ "$_sle_reproduced" = yes ]; then
            _sle_r=$(sc_bn sub "$_sle_own" "$_sle_own_reported")
            sc_record_line r "$_sle_r"
            sc_record_line r_method paired-delta
            _sle_y=
        elif _sle_y=$(sc_records_same_compiler "$_sle_th" "$_sle_dir/landed.tsv"); then
            _sle_r=$(sc_bn sub "$_sle_mc" "$_sle_mt")
            sc_record_line r "$_sle_r"
            sc_record_line r_method direct
            sc_record_line r_compiler "$_sle_y"
        else
            _sle_r=
        fi
        if [ -n "$_sle_r" ]; then
            if [ "$(sc_abs_exceeds "$_sle_r" "$SC_CLASS_S_FAIL_IR")" = yes ]; then
                _sle_failures="$_sle_failures class-s"
            elif [ "$(sc_abs_exceeds "$_sle_r" "$SC_CLASS_S_WARN_IR")" = yes ]; then
                _sle_warnings="$_sle_warnings class-s"
            fi
        else
            sc_record_line r_problem "$_sle_y"
            _sle_failures="$_sle_failures comparability"
        fi
        if [ "$_sle_tb" = "$_sle_tp" ]; then
            sc_record_line a_class S
            if [ "$(sc_abs_exceeds "$_sle_a" "$SC_CLASS_S_FAIL_IR")" = yes ]; then
                _sle_failures="$_sle_failures class-s-attribution"
            elif [ "$(sc_abs_exceeds "$_sle_a" "$SC_CLASS_S_WARN_IR")" = yes ]; then
                _sle_warnings="$_sle_warnings class-s-attribution"
            fi
        else
            sc_record_line a_class M
        fi
    else
        _sle_class=M
        sc_record_line a_class M
    fi
    sc_record_line class "$_sle_class"
    if [ "$_sle_class" = M ] || [ "$_sle_tb" != "$_sle_tp" ]; then
        if [ -f "$_sle_dir/merges-between" ]; then
            sc_record_line merges_between "$(tr '\n' ' ' < "$_sle_dir/merges-between" | sed 's/ *$//')"
        fi
        if [ "$(sc_ppm_exceeds "$_sle_a" "$_sle_mp" "$SC_CLASS_M_FAIL_PPM")" = yes ]; then
            _sle_failures="$_sle_failures class-m"
        elif [ "$(sc_abs_exceeds "$_sle_a" "$SC_CLASS_M_WARN_IR")" = yes ]; then
            _sle_warnings="$_sle_warnings class-m"
        fi
    fi

    sc_ledger_finish "$_sle_failures" "$_sle_warnings"
}

# sc_ledger_finish FAILURES WARNINGS  ->  the failure, warning and outcome
# lines of an entry. The outcome names every failure class present, joined by
# `+` (comparability, attribution, numerical), so a resolution must name all
# of them; otherwise it is `warning` or `ok`.
sc_ledger_finish() {
    _slf_failures=$(printf '%s' "$1" | sed 's/^ *//; s/  */ /g')
    _slf_warnings=$(printf '%s' "$2" | sed 's/^ *//; s/  */ /g')
    sc_record_line failures "${_slf_failures:--}"
    sc_record_line warnings "${_slf_warnings:--}"
    _slf_outcome=
    case " $_slf_failures " in
        *" comparability "*) _slf_outcome=comparability-failure ;;
    esac
    case " $_slf_failures " in
        *" attribution "*) _slf_outcome="${_slf_outcome:+$_slf_outcome+}attribution-failure" ;;
    esac
    case " $_slf_failures " in
        *" class-s "* | *" class-s-attribution "* | *" class-m "* | *" landed-gate-window "*)
            _slf_outcome="${_slf_outcome:+$_slf_outcome+}numerical-failure"
            ;;
    esac
    if [ -z "$_slf_outcome" ]; then
        if [ -n "$_slf_warnings" ]; then _slf_outcome=warning; else _slf_outcome=ok; fi
    fi
    sc_record_line outcome "$_slf_outcome"
}

# --- cumulative account ----------------------------------------------------------
# The account carried from ledger run to ledger run is the anchor plus one
# line per merge since it, with tab-separated fields (no value holds a tab):
#   entry  commit class a_class outcome step own a r pair_identity failures own_reproduced
# where own is the PR-reported cost, own_reproduced the comparable own when the
# comparison was reproduced (else `-`), a missing quantity is `-`, and the
# reviewed resolutions applied so far:
#   resolved  commit outcome reference
# Every sum and count is re-folded from those lines (sc_account_summary), so a
# repaired entry replaces its line and every later total follows, and nothing
# is summed from a value that was never measured.

# sc_account_seed ANCHOR_COMMIT ANCHOR_PARENT PARENT_IR  ->  an empty account.
sc_account_seed() {
    sc_record_line schema "$SC_ACCOUNT_SCHEMA"
    sc_record_line anchor.commit "$1"
    sc_record_line anchor.parent "$2"
    sc_record_line anchor.parent_ir "$3"
    sc_record_line last.commit "$2"
}

# sc_account_entry_line ENTRY  ->  the tab-separated fields of an `entry` line.
sc_account_entry_line() {
    for _sael_key in commit class a_class outcome step own a r pair_identity failures own_reproduced; do
        _sael_value=$(sc_record_get "$1" "$_sael_key" 2>/dev/null || printf -- -)
        [ -n "$_sael_value" ] || _sael_value=-
        printf '%s\n' "$_sael_value" | tr '\t' ' '
    done | paste -s -d '\t' -
}

# sc_account_apply ACCOUNT ENTRY  ->  the account with ENTRY's line, replacing
# an earlier line for the same commit (a repaired entry), and last.commit
# advanced when the entry is a new merge.
sc_account_apply() {
    _saa_line=$(sc_account_entry_line "$2")
    awk -F '\t' -v line="$_saa_line" '
        BEGIN { split(line, f, "\t"); commit = f[1] }
        {
            if ($1 == "entry" && $2 == commit) { out[++n] = "entry\t" line; replaced = 1; next }
            out[++n] = $0
        }
        END {
            for (i = 1; i <= n; i++) {
                if (!replaced && out[i] ~ /^last\.commit\t/) { print "last.commit\t" commit; continue }
                print out[i]
            }
            if (!replaced) print "entry\t" line
        }
    ' "$1"
}

# sc_account_resolve ACCOUNT RESOLUTIONS  ->  the account with each reviewed
# resolution (`commit<TAB>outcome<TAB>reference`) that names a failing entry
# whose quantities are complete. A resolution for an entry without its step or
# its attribution is refused: that needs a repaired entry first.
sc_account_resolve() {
    if [ ! -s "$2" ]; then
        cat "$1"
        return 0
    fi
    awk -F '\t' -v resolutions="$2" '
        BEGIN { OFS = "\t" }
        FILENAME == resolutions {
            sub(/\r$/, "")
            if ($0 ~ /^#/ || NF < 3) next
            want[$1 SUBSEP $2] = $3
            order[++n] = $1 SUBSEP $2
            next
        }
        $1 == "resolved" { have[$2 SUBSEP $3] = 1 }
        $1 == "resolution_refused" { refused[$2 SUBSEP $3] = 1 }
        $1 == "entry" { outcome[$2] = $5; step[$2] = $6; own[$2] = $7 }
        { print }
        END {
            for (i = 1; i <= n; i++) {
                key = order[i]
                if (key in have) continue
                split(key, k, SUBSEP)
                if (!(k[1] in outcome) || outcome[k[1]] != k[2]) continue
                if (step[k[1]] == "-" || own[k[1]] == "-") {
                    if (!(key in refused))
                        print "resolution_refused", k[1], k[2], "incomplete quantities; repair the entry first"
                    continue
                }
                print "resolved", k[1], k[2], want[key]
            }
        }
    ' "$2" "$1"
}

# sc_account_summary ACCOUNT  ->  the totals, re-folded from the entry lines.
# An entry is unresolved while it fails without a resolution, or while its
# step or attribution is missing (which no resolution clears).
sc_account_summary() {
    awk -F '\t' "$SC_BN_AWK"'
        BEGIN { OFS = "\t"; sstep = "0"; sown = "0"; sa = "0"; srs = "0"; sam = "0"; srep = "0" }
        $1 == "anchor.commit" { anchor = $2 }
        $1 == "last.commit" { last = $2 }
        $1 == "resolved" { resolved[$2 SUBSEP $3] = 1 }
        $1 == "entry" { order[++n] = $0 }
        END {
            prev = ""
            for (i = 1; i <= n; i++) {
                split(order[i], e, "\t")
                commit = e[2]; class = e[3]; aclass = e[4]; outcome = e[5]
                step = e[6]; own = e[7]; a = e[8]; r = e[9]; pid = e[10]; failures = e[11]
                ownrep = (12 in e) ? e[12] : "-"
                # A subtracts the comparable own; where it was reproduced, the
                # difference from the reported own keeps the totals adding up:
                # sum.step - sum.own - sum.a = sum.reproduction_delta (complete account).
                if (ownrep != "-" && own != "-") srep = bn_add(srep, bn_sub(ownrep, own))
                merges++
                if (step == "-") missing_steps++; else sstep = bn_add(sstep, step)
                if (own == "-") unattributed++; else sown = bn_add(sown, own)
                if (a != "-") sa = bn_add(sa, a)
                if (class == "S") { cs++; if (r != "-") srs = bn_add(srs, r) }
                if (class == "M") cm++
                if (aclass == "M" && a != "-") sam = bn_add(sam, a)
                if (outcome == "warning") warnings++
                failing = (outcome != "ok" && outcome != "warning")
                if (failing) failures_n++
                incomplete = (step == "-" || own == "-")
                if (incomplete || (failing && !((commit SUBSEP outcome) in resolved)))
                    unresolved[++u] = commit "\t" outcome "\t" failures
                if (pid != "-" && pid != prev) segments++
                if (pid != "-") prev = pid
            }
            print "anchor.commit", anchor
            print "last.commit", last
            print "merges", merges + 0
            print "sum.step", sstep
            print "sum.own", sown
            print "sum.a", sa
            print "sum.r_s", srs
            print "sum.a_m", sam
            print "sum.reproduction_delta", srep
            print "count.s", cs + 0
            print "count.m", cm + 0
            print "count.warnings", warnings + 0
            print "count.failures", failures_n + 0
            print "count.missing_steps", missing_steps + 0
            print "count.unattributed", unattributed + 0
            print "segments", segments + 0
            print "complete", (missing_steps + unattributed == 0) ? "yes" : "no"
            print "count.unresolved", u + 0
            for (i = 1; i <= u; i++) print "unresolved", unresolved[i]
        }
    ' "$1"
}

# sc_account_outcome ACCOUNT  ->  `clean` or `unresolved`.
sc_account_outcome() {
    if [ "$(sc_account_summary "$1" | awk -F '\t' '$1 == "count.unresolved" { print $2 }')" = 0 ]; then
        echo clean
    else
        echo unresolved
    fi
}

# The backfill is published only when the staged account has all its terms.
sc_account_backfill_complete() {
    _sabc_step=$(sc_record_get "$1" sum.step) &&
        _sabc_own=$(sc_record_get "$1" sum.own) &&
        _sabc_a=$(sc_record_get "$1" sum.a) &&
        _sabc_delta=$(sc_record_get "$1" sum.reproduction_delta) || return 1
    [ "$(sc_record_get "$1" complete)" = yes ] &&
        [ "$(sc_record_get "$1" count.unresolved)" = 0 ] &&
        [ "$(sc_record_get "$1" count.unattributed)" = 0 ] &&
        [ "$(sc_bn sub "$(sc_bn sub "$_sabc_step" "$_sabc_own")" "$_sabc_a")" = "$_sabc_delta" ]
}

# sc_account_valid ACCOUNT COMMIT  ->  succeeds for a well-formed account whose
# last merge is COMMIT.
sc_account_valid() {
    [ "$(sc_record_get "$1" schema 2>/dev/null || true)" = "$SC_ACCOUNT_SCHEMA" ] &&
        [ "$(sc_record_get "$1" last.commit 2>/dev/null || true)" = "$2" ] &&
        sc_is_sha "$(sc_record_get "$1" anchor.commit 2>/dev/null || true)"
}

# sc_chain_plan WALK  ->  how the ledger reaches a complete account for c.
# WALK lists c and then its first-parent ancestors, newest first, one per line:
#   commit<TAB>workflow<TAB>account<TAB>entry<TAB>checkpoint
# workflow: yes when the commit's tree carries the reference workflow.
# account:  complete when its ledger run produced a verified complete account.
# entry:    present, pending, zero-run (confirmed empty listing) or missing.
#           A merge whose push run was coalesced is never walked: the entry of
#           its next measured merge telescopes over it (effective_parent).
# checkpoint: yes when the reviewed checkpoint file names this commit.
# Prints `base<TAB>anchor|account|checkpoint<TAB>commit` followed by one
# `gap<TAB>commit` per merge to apply, oldest first, and an optional
# `backfill<TAB>commit` for the one gap that requires a reconstructed entry; or
# `outcome<TAB>pending|continuity-failure<TAB>detail`. The first commit lacking
# the workflow is p0, the anchor's parent: earlier history is not reconstructed.
sc_chain_plan() {
    awk -F '\t' '
        { sub(/\r$/, "") }
        NF < 5 { next }
        {
            n++
            commit[n] = $1; workflow[n] = $2; account[n] = $3; entry[n] = $4; checkpoint[n] = $5
        }
        END {
            if (n == 0) { print "outcome\tcontinuity-failure\tempty walk"; exit }
            pending = ""
            backfill = ""
            for (i = 1; i <= n; i++) {
                if (i > 1) {
                    kind = ""
                    if (workflow[i] != "yes") kind = "anchor"
                    else if (account[i] == "complete") kind = "account"
                    else if (checkpoint[i] == "yes") kind = "checkpoint"
                    if (kind != "") {
                        if (kind == "anchor" && i == 2 && workflow[1] != "yes") {
                            print "outcome\tcontinuity-failure\t" commit[1] " lacks the reference workflow"
                            exit
                        }
                        if (pending != "") { print "outcome\tpending\t" pending; exit }
                        if (kind == "anchor" && backfill != "") {
                            print "outcome\tcontinuity-failure\t" backfill " has no recorded account to extend"
                            exit
                        }
                        print "base\t" kind "\t" commit[i]
                        if (backfill != "") print "backfill\t" backfill
                        for (j = i - 1; j >= 1; j--) print "gap\t" commit[j]
                        exit
                    }
                }
                if (entry[i] == "pending") {
                    if (pending == "") pending = commit[i] " ledger entry is pending"
                } else if (entry[i] == "zero-run") {
                    if (backfill != "") {
                        print "outcome\tcontinuity-failure\t" backfill " and " commit[i] " have no push runs"
                        exit
                    }
                    backfill = commit[i]
                } else if (entry[i] != "present") {
                    print "outcome\tcontinuity-failure\t" commit[i] " has no ledger entry"
                    exit
                }
            }
            print "outcome\tcontinuity-failure\tno account, checkpoint or anchor within " n " commits"
        }
    ' "$1"
}

# --- GitHub API ----------------------------------------------------------------
# Every call goes through these two functions; --self-test replaces them with
# fixture readers. Callers set SC_API_ATTEMPTS and SC_RETRY_DELAY (seconds).

# sc_json_ok FILE  ->  succeeds when FILE holds one valid JSON document.
sc_json_ok() {
    jq -e . "$1" >/dev/null 2>&1
}

# sc_retry_delay_for ATTEMPT  ->  bounded exponential backoff (in seconds)
# from SC_RETRY_DELAY: SC_RETRY_DELAY * 2^(ATTEMPT-1), capped at 60s (or
# SC_RETRY_DELAY when larger). Zero disables sleeping (used in self-tests).
sc_retry_delay_for() {
    _srdf_delay=$SC_RETRY_DELAY
    if [ "$_srdf_delay" -le 0 ]; then
        printf '0\n'
        return 0
    fi
    _srdf_cap=60
    [ "$_srdf_delay" -le "$_srdf_cap" ] || _srdf_cap=$_srdf_delay
    _srdf_i=1
    while [ "$_srdf_i" -lt "$1" ] && [ "$_srdf_delay" -lt "$_srdf_cap" ]; do
        _srdf_delay=$((_srdf_delay * 2))
        _srdf_i=$((_srdf_i + 1))
    done
    [ "$_srdf_delay" -le "$_srdf_cap" ] || _srdf_delay=$_srdf_cap
    printf '%s\n' "$_srdf_delay"
}

sc_retry_sleep() {
    _srs_delay=$(sc_retry_delay_for "$1")
    [ "$_srs_delay" -le 0 ] || sleep "$_srs_delay"
}

sc_log_stderr_tail() {
    if [ -s "$2" ]; then
        sc_log "$1 stderr (tail):"
        tail -n 20 "$2" | sed 's/^/[self-compile]   /' >&2
    fi
}

# sc_api ENDPOINT OUT  ->  the response body in OUT, from the first successful
# attempt. Each attempt writes its own OUT.attempt-N.
sc_api() {
    _sa_try=1
    while :; do
        if gh api -H 'Accept: application/vnd.github+json' "$1" > "$2.attempt-$_sa_try" \
            2> "$2.attempt-$_sa_try.stderr" &&
            sc_json_ok "$2.attempt-$_sa_try"; then
            cp "$2.attempt-$_sa_try" "$2"
            return 0
        fi
        sc_log "gh api $1 failed (attempt $_sa_try/$SC_API_ATTEMPTS)"
        sc_log_stderr_tail "gh api $1" "$2.attempt-$_sa_try.stderr"
        [ "$_sa_try" -lt "$SC_API_ATTEMPTS" ] || return 1
        sc_retry_sleep "$_sa_try"
        _sa_try=$((_sa_try + 1))
    done
}

# sc_download_artifact ID DEST  ->  the artifact with that id, unpacked in DEST.
sc_download_artifact() {
    [ -n "$2" ] && [ "$2" != / ] || return 1
    _sda_try=1
    while :; do
        rm -rf -- "$2" "$2.zip"
        mkdir -p "$2" || return 1
        _sda_err="$2.attempt-$_sda_try.stderr"
        if gh api -H 'Accept: application/vnd.github+json' \
            "repos/$GITHUB_REPOSITORY/actions/artifacts/$1/zip" > "$2.zip" 2> "$_sda_err" &&
            unzip -q -o "$2.zip" -d "$2" 2>> "$_sda_err"; then
            return 0
        fi
        sc_log "downloading artifact $1 failed (attempt $_sda_try/$SC_API_ATTEMPTS)"
        sc_log_stderr_tail "artifact $1" "$_sda_err"
        if [ "$_sda_try" -ge "$SC_API_ATTEMPTS" ]; then
            rm -rf -- "$2" "$2.zip"
            return 1
        fi
        sc_retry_sleep "$_sda_try"
        _sda_try=$((_sda_try + 1))
    done
}


# sc_list_reference_runs COMMIT RESPONSE  ->  zero or present, or fails.
sc_list_reference_runs() {
    sc_api "repos/$GITHUB_REPOSITORY/actions/workflows/$(basename "$SC_REFERENCE_WORKFLOW")/runs?event=push&branch=main&head_sha=$1&per_page=50" "$2" &&
        sc_reference_runs_state "$2"
}

# sc_fetch_run_artifact KIND COMMIT JOB ARTIFACT DEST
#   Locate the newest push-to-main run of the reference workflow for COMMIT,
#   require JOB (in that run's latest attempt) to be completed, and download
#   ARTIFACT. Sets SC_RUN_STATUS to ok, queued, in_progress, absent, rejected or
#   api-error, SC_RUN_ID and SC_RUN_ATTEMPT, SC_RUN_COALESCED (yes when
#   sc_run_coalesced), SC_JOB_CONCLUSION, and appends reasons to DEST/reasons.
sc_fetch_run_artifact() {
    _sfra_kind=$1
    _sfra_commit=$2
    _sfra_job=$3
    _sfra_artifact=$4
    _sfra_dest=$5
    mkdir -p "$_sfra_dest"
    : > "$_sfra_dest/reasons"
    SC_RUN_ID=
    SC_RUN_ATTEMPT=
    SC_RUN_COALESCED=no
    SC_JOB_CONCLUSION=
    if ! _sfra_runs=$(sc_list_reference_runs "$_sfra_commit" "$_sfra_dest/runs.json"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing reference runs for $_sfra_commit failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! _sfra_sel=$(sc_select_reference_run "$_sfra_dest/runs.json" "$GITHUB_REPOSITORY" "$_sfra_commit"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the reference runs listing for $_sfra_commit is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    if [ -z "$_sfra_sel" ]; then
        if [ "$_sfra_runs" = zero ]; then
            SC_RUN_STATUS=absent
            echo "$_sfra_kind: no push-to-main run of $SC_REFERENCE_WORKFLOW for $_sfra_commit" >> "$_sfra_dest/reasons"
        else
            SC_RUN_STATUS=rejected
            echo "$_sfra_kind: the run listing has no matching push-to-main run for $_sfra_commit" >> "$_sfra_dest/reasons"
        fi
        return 0
    fi
    SC_RUN_ID=$(printf '%s' "$_sfra_sel" | cut -f1)
    _sfra_runstatus=$(printf '%s' "$_sfra_sel" | cut -f3)
    if ! sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$SC_RUN_ID/jobs?filter=all&per_page=100" \
        "$_sfra_dest/jobs.json"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing jobs of run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! _sfra_jobstate=$(sc_job_latest "$_sfra_dest/jobs.json" "$_sfra_job"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the jobs listing of run $SC_RUN_ID is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    if sc_run_coalesced "$(printf '%s' "$_sfra_sel" | cut -f4)" "$_sfra_dest/jobs.json"; then
        SC_RUN_COALESCED=yes
    fi
    SC_RUN_ATTEMPT=$(printf '%s' "$_sfra_jobstate" | cut -f1)
    _sfra_jobstatus=$(printf '%s' "$_sfra_jobstate" | cut -f2)
    SC_JOB_CONCLUSION=$(printf '%s' "$_sfra_jobstate" | cut -f3)
    if [ -z "$_sfra_jobstate" ] && [ "$_sfra_runstatus" = completed ]; then
        SC_RUN_STATUS=rejected
        echo "$_sfra_kind: completed run $SC_RUN_ID has no job '$_sfra_job'" >> "$_sfra_dest/reasons"
        return 0
    fi
    if [ -z "$_sfra_jobstate" ] || [ "$_sfra_jobstatus" != completed ]; then
        case "$_sfra_jobstatus" in
            in_progress) SC_RUN_STATUS=in_progress ;;
            *) SC_RUN_STATUS=queued ;;
        esac
        echo "$_sfra_kind: job '$_sfra_job' of run $SC_RUN_ID is ${_sfra_jobstatus:-not started}" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$SC_RUN_ID/artifacts?name=$_sfra_artifact&per_page=100" \
        "$_sfra_dest/artifacts.json"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing artifacts of run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! jq -e '.artifacts | type == "array"' "$_sfra_dest/artifacts.json" >/dev/null 2>&1; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the artifacts listing of run $SC_RUN_ID is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    _sfra_id=$(sc_select_artifact "$_sfra_dest/artifacts.json" "$_sfra_artifact" "$SC_RUN_ID")
    if [ -z "$_sfra_id" ]; then
        SC_RUN_STATUS=rejected
        echo "$_sfra_kind: run $SC_RUN_ID has no unexpired $_sfra_artifact artifact" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! sc_download_artifact "$_sfra_id" "$_sfra_dest/artifact"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: downloading $_sfra_artifact from run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    SC_RUN_STATUS=ok
}
