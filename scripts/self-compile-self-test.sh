# self-compile-self-test.sh - fixtures for scripts/self-compile.sh --self-test.
#
# Sourced by scripts/self-compile.sh. Drives every rule of the main-relative
# self_compile gate from fixtures: no compiler, valgrind, git history or
# network. The GitHub API and artifact downloads are replaced by fixture
# readers, so reference selection runs the same code CI runs.

st_failures=0
st_count=0

st_ok() {
    st_count=$((st_count + 1))
}

st_bad() {
    st_count=$((st_count + 1))
    st_failures=$((st_failures + 1))
    printf '[self-compile self-test] FAIL %s\n' "$*" >&2
}

st_eq() {
    if [ "$2" = "$3" ]; then
        st_ok
    else
        st_bad "$1: got '$2', want '$3'"
    fi
}

st_succeeds() {
    _sts_name=$1
    shift
    if "$@" >/dev/null 2>&1; then st_ok; else st_bad "$_sts_name: expected success"; fi
}

st_fails() {
    _stf_name=$1
    shift
    if "$@" >/dev/null 2>&1; then st_bad "$_stf_name: expected failure"; else st_ok; fi
}

ST_SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
ST_SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
ST_SHA_C=cccccccccccccccccccccccccccccccccccccccc
ST_SHA_D=dddddddddddddddddddddddddddddddddddddddd
ST_SHA_E=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
ST_SHA_F=ffffffffffffffffffffffffffffffffffffffff
ST_TREE_1=1111111111111111111111111111111111111111
ST_TREE_2=2222222222222222222222222222222222222222
ST_TREE_3=3333333333333333333333333333333333333333
ST_TREE_4=4444444444444444444444444444444444444444
ST_REPO=JoNil/typelisp
ST_REF_WORKFLOW_REF="$ST_REPO/.github/workflows/self-compile-reference.yml@refs/heads/main"

# st_record FILE [KEY=VALUE...]  ->  a valid hosted gate record with overrides.
# Overrides are literal values, including Windows path backslashes; unlike the
# former per-override awk -v invocation, they do not expand awk escape syntax.
st_record() {
    _str_file=$1
    shift
    {
        sc_record_line schema "$SC_RECORD_SCHEMA"
        sc_record_line metric "$SC_METRIC"
        sc_record_line ir_count 116113939859
        sc_record_line commit "$ST_SHA_A"
        sc_record_line tree "$ST_TREE_1"
        sc_record_line role gate
        sc_record_line argv "/home/runner/work/typelisp/typelisp/target/bootstrap-fixpoint/stage3 compile src/main.tl -o target/instruction-count-check/measure/bin/self-compile.opt1.s --target linux-x86_64 --stdlib-root stdlib --stdlib-root src --opt-level 1"
        sc_record_line argv_normalized "<compiler> compile src/main.tl -o target/instruction-count-check/measure/bin/self-compile.opt1.s --target linux-x86_64 --stdlib-root stdlib --stdlib-root src --opt-level 1"
        sc_record_line cwd /home/runner/work/typelisp/typelisp
        sc_record_line env LC_ALL=C
        sc_record_line procedure 9999999999999999999999999999999999999999999999999999999999999999
        sc_record_line compiler_sha256 7777777777777777777777777777777777777777777777777777777777777777
        sc_record_line compiler_commit "$ST_SHA_A"
        sc_record_line key.image_os ubuntu24
        sc_record_line key.valgrind valgrind-3.22.0
        sc_record_line key.as "GNU assembler (GNU Binutils for Ubuntu) 2.42"
        sc_record_line key.ld "GNU ld (GNU Binutils for Ubuntu) 2.42"
        sc_record_line key.workspace /home/runner/work/typelisp/typelisp
        sc_record_line key.arch X64
        sc_record_line info.image_version 20261012.334.1
        sc_record_line info.cpu "AMD EPYC 7763 64-Core Processor"
        sc_record_line info.kernel 6.11.0-1018-azure
        sc_record_line authority hosted
        sc_record_line run.repository "$ST_REPO"
        sc_record_line run.id 100
        sc_record_line run.attempt 1
        sc_record_line run.workflow_ref "$ST_REF_WORKFLOW_REF"
        sc_record_line run.event push
        sc_record_line run.job measure
        sc_record_line run.sha "$ST_SHA_A"
    } | awk -F '\t' '
        # Consume arguments ourselves so key=value is data, not an awk variable
        # assignment. Defaults stream on stdin; no intermediate record remains.
        BEGIN {
            argc = ARGC
            for (arg = 1; arg < argc; arg++) {
                overrides[arg] = ARGV[arg]
                ARGV[arg] = ""
            }
        }
        {
            order[++n] = $1
            values[$1] = substr($0, length($1) + 2)
            live[$1] = 1
        }
        END {
          # Apply all overrides in order, including deletion/reinsertion.
          for (arg = 1; arg < argc; arg++) {
            pos = index(overrides[arg], "=")
            key = substr(overrides[arg], 1, pos - 1)
            val = substr(overrides[arg], pos + 1)
            if (key == "compiler_commit") stamp = 1
            if (val == "<delete>") {
                if (key in live) {
                    delete live[key]
                    for (i = 1; i <= n; i++) if (order[i] == key) order[i] = ""
                }
            } else {
                if (!(key in live)) order[++n] = key
                live[key] = 1
                values[key] = val
            }
          }
            if (!stamp) values["compiler_commit"] = values["commit"]
            for (i = 1; i <= n; i++) if (order[i] != "")
                print order[i] "\t" values[order[i]]
        }' "$@" > "$_str_file"
}

st_arithmetic() {
    st_eq "bn mul" "$(sc_bn mul 116113939859 1000000)" 116113939859000000
    st_eq "bn add signs" "$(sc_bn add -5 3)" -2
    st_eq "bn sub" "$(sc_bn sub 116113939859 116113939625)" 234
    st_eq "bn negative product" "$(sc_bn mul -12 12)" -144
    # 5000 ppm of 116113939859 is 580569699.295 Ir.
    st_eq "window +edge in" "$(sc_window 580569699 116113939859 0 5000)" in
    st_eq "window +edge out" "$(sc_window 580569700 116113939859 0 5000)" out
    st_eq "window -edge in" "$(sc_window -580569699 116113939859 0 5000)" in
    st_eq "window -edge out" "$(sc_window -580569700 116113939859 0 5000)" out
    st_eq "window exact boundary" "$(sc_window 5000 1000000 0 5000)" in
    st_eq "window one past" "$(sc_window 5001 1000000 0 5000)" out
    st_eq "declared decimal in" "$(sc_window 642000 1000000 637000.5 5000)" in
    st_eq "declared decimal out" "$(sc_window 642001 1000000 637000.5 5000)" out
    st_eq "declared negative in" "$(sc_window -12000 1000000 -7000 5000)" in
    st_eq "declared malformed" "$(sc_window 1 1000000 1e3 5000 2>/dev/null || true)" malformed
    st_eq "zero declaration without a base" "$(sc_window 5000 1000000 +0.00 5000 '')" in
    st_eq "nonzero declaration without a base" "$(sc_window 5000 1000000 1 5000 '' || true)" malformed
    st_eq "ppm exceeds" "$(sc_ppm_exceeds 1001 1000000 1000)" yes
    st_eq "ppm at bound" "$(sc_ppm_exceeds -1000 1000000 1000)" no
    st_eq "abs exceeds" "$(sc_abs_exceeds -10001 10000)" yes
    st_eq "abs at bound" "$(sc_abs_exceeds 10000 10000)" no
    st_eq "decimal cmp" "$(sc_decimal_cmp 5000.0001 5000)" 1
    st_eq "decimal cmp equal" "$(sc_decimal_cmp -5000 -5000.000)" 0
}

st_records() {
    _d=$1
    st_record "$_d/r.tsv"
    st_succeeds "valid record" sc_record_validate "$_d/r.tsv" gate
    st_fails "role mismatch" sc_record_validate "$_d/r.tsv" base-fallback
    st_record "$_d/r-nokernel.tsv" info.kernel='<delete>' key.kernel=6.11.0-1018-azure
    st_succeeds "a record published before info.kernel is valid" sc_record_validate "$_d/r-nokernel.tsv" gate
    st_succeeds "a missing info.kernel is not bound" sc_records_comparable "$_d/r.tsv" "$_d/r-nokernel.tsv"
    st_record "$_d/r-schema.tsv" schema=typelisp-self-compile-record/0
    st_fails "old schema" sc_record_validate "$_d/r-schema.tsv"
    st_record "$_d/r-ir.tsv" ir_count=12x
    st_fails "malformed count" sc_record_validate "$_d/r-ir.tsv"
    st_record "$_d/r-commit.tsv" commit=abc
    st_fails "malformed commit" sc_record_validate "$_d/r-commit.tsv"
    st_record "$_d/r-metric.tsv" metric=self_compile/compile_cli_opt2
    st_fails "other metric" sc_record_validate "$_d/r-metric.tsv"

    st_record "$_d/same.tsv" commit="$ST_SHA_B" ir_count=1
    st_succeeds "comparable identity" sc_records_comparable "$_d/r.tsv" "$_d/same.tsv"
    for _k in $SC_COMPARABLE_KEYS; do
        st_record "$_d/diff.tsv" "$_k=changed"
        st_fails "cross-environment $_k" sc_records_comparable "$_d/r.tsv" "$_d/diff.tsv"
    done
    st_record "$_d/other-kernel.tsv" info.kernel=6.8.0-1036-azure
    st_succeeds "a kernel difference is recorded, not bound" sc_records_comparable "$_d/r.tsv" "$_d/other-kernel.tsv"
    st_record "$_d/local.tsv" authority=local
    st_fails "local never compares with hosted" sc_records_comparable "$_d/r.tsv" "$_d/local.tsv"
    st_record "$_d/u1.tsv" key.image_os=unknown
    st_record "$_d/u2.tsv" key.image_os=unknown
    st_fails "unknown identity never compares" sc_records_comparable "$_d/u1.tsv" "$_d/u2.tsv"
    st_record "$_d/stamp.tsv" compiler_commit="$ST_SHA_B"
    st_fails "compiler stamped with another commit" sc_record_validate "$_d/stamp.tsv"
    st_record "$_d/same-tree.tsv" commit="$ST_SHA_B" compiler_commit="$ST_SHA_B" compiler_sha256=6666666666666666666666666666666666666666666666666666666666666666
    st_eq "one tree, two commits" "$(sc_records_same_compiler "$_d/r.tsv" "$_d/same-tree.tsv")" commit-stamped
    st_record "$_d/same-commit.tsv" ir_count=1
    st_eq "one commit, same compiler" "$(sc_records_same_compiler "$_d/r.tsv" "$_d/same-commit.tsv")" identical
    st_record "$_d/other-code.tsv" compiler_sha256=6666666666666666666666666666666666666666666666666666666666666666
    st_fails "one commit, different compilers" sc_records_same_compiler "$_d/r.tsv" "$_d/other-code.tsv"
    st_record "$_d/other-tree.tsv" tree="$ST_TREE_2"
    st_fails "different trees" sc_records_same_compiler "$_d/r.tsv" "$_d/other-tree.tsv"
    st_fails "one commit, same as/ld, two binaries" sc_same_commit_binary "$_d/r.tsv" "$_d/other-code.tsv"
    st_record "$_d/other-ld.tsv" compiler_sha256=6666666666666666666666666666666666666666666666666666666666666666 key.ld="GNU ld 2.43"
    st_succeeds "one commit, another linker" sc_same_commit_binary "$_d/r.tsv" "$_d/other-ld.tsv"
    st_succeeds "two commits" sc_same_commit_binary "$_d/r.tsv" "$_d/same-tree.tsv"
    st_succeeds "one commit, one binary" sc_same_commit_binary "$_d/r.tsv" "$_d/same-commit.tsv"
    st_record "$_d/other-ws.tsv" compiler_sha256=6666666666666666666666666666666666666666666666666666666666666666 key.workspace=/elsewhere
    st_succeeds "one commit, another workspace" sc_same_commit_binary "$_d/r.tsv" "$_d/other-ws.tsv"

    # Planted failures exercise every required row independently: batching
    # must not turn a missing/empty later field into a valid record.
    for _k in $SC_RECORD_REQUIRED_KEYS; do
        st_record "$_d/missing.tsv" "$_k=<delete>"
        st_fails "missing required $_k" sc_record_validate "$_d/missing.tsv"
        st_eq "missing diagnostic $_k" "$(sc_record_validate "$_d/missing.tsv" || true)" "record $_d/missing.tsv lacks $_k"
        st_record "$_d/empty.tsv" "$_k="
        st_fails "empty required $_k" sc_record_validate "$_d/empty.tsv"
    done
    for _v in 0 01 -1 +1 1.0 1e3 1000000000000000; do
        st_record "$_d/count.tsv" "ir_count=$_v"
        st_fails "invalid count $_v" sc_record_validate "$_d/count.tsv"
    done
    st_record "$_d/tree.tsv" tree=abc
    st_fails "malformed tree" sc_record_validate "$_d/tree.tsv"
    st_fails "absent record" sc_record_validate "$_d/absent.tsv"
    st_succeeds "multiple accepted roles" sc_record_validate "$_d/r.tsv" reference gate
    st_record "$_d/duplicate.tsv"
    printf 'schema\tbad\ncommit\tbad\n' >> "$_d/duplicate.tsv"
    st_succeeds "first duplicate row wins" sc_record_validate "$_d/duplicate.tsv"
    st_record "$_d/numeric.tsv" key.valgrind=01
    st_record "$_d/numeric2.tsv" key.valgrind=1
    st_fails "identity comparison is textual" sc_records_comparable "$_d/numeric.tsv" "$_d/numeric2.tsv"
    for _k in $SC_COMPARABLE_KEYS authority; do
        st_record "$_d/missing.tsv" "$_k=<delete>"
        st_fails "missing identity $_k" sc_records_comparable "$_d/r.tsv" "$_d/missing.tsv"
        st_record "$_d/unknown.tsv" "$_k=unknown"
        st_fails "unknown identity $_k" sc_records_comparable "$_d/unknown.tsv" "$_d/unknown.tsv"
    done
    st_eq "record writer sanitizes separators" "$(sc_record_line key "$(printf 'a\tb\rc\nd')")" "$(printf 'key\ta b c d')"
    st_eq "record writer retains backslashes" "$(sc_record_line key 'a\rb')" "$(printf 'key\t%s' 'a\rb')"
    st_record "$_d/windows-path.tsv" 'key.workspace=C:\tools\typelisp'
    st_eq "fixture override retains Windows backslashes" "$(sc_record_get "$_d/windows-path.tsv" key.workspace)" 'C:\tools\typelisp'
}

st_gate() {
    _d=$1
    st_record "$_d/base.tsv" ir_count=116113939859
    _st_gate() {
        st_record "$_d/head.tsv" ir_count="$1"
        sc_gate_decide "$_d/head.tsv" "$_d/base.tsv" "$2" > "$_d/gate.tsv"
        printf '%s %s %s' "$(sc_record_get "$_d/gate.tsv" status)" \
            "$(sc_record_get "$_d/gate.tsv" routing)" \
            "$(sc_record_get "$_d/gate.tsv" within_runner_variation_bound)"
    }
    st_eq "own zero" "$(_st_gate 116113939859 none)" "ok routine yes"
    st_eq "PR gate records its own window" "$(sc_record_get "$_d/gate.tsv" tolerance_ppm)" 4000
    st_eq "own +1000 is the variation bound" "$(_st_gate 116113940859 none)" "ok routine yes"
    st_eq "own +1001" "$(_st_gate 116113940860 none)" "ok routine no"
    # 4000 ppm of 116113939859 is 464455759.436 Ir: the PR window is the
    # 5000 ppm landed window less the 1000 ppm class-M bound.
    st_eq "own at +edge" "$(_st_gate 116578395618 none)" "ok routine no"
    st_eq "own past +edge" "$(_st_gate 116578395619 none)" "REGRESSION routine no"
    st_eq "own past -edge" "$(_st_gate 115649484099 none)" "IMPROVEMENT routine no"
    st_eq "own at -edge" "$(_st_gate 115649484100 none)" "ok routine no"
    # +63.7% declared as 637000 ppm: center 116113939859 * 1.637 = 190078519549.183
    st_eq "declared large cost" "$(_st_gate 190078519549 637000)" "declared-ok non-routine no"
    st_eq "declared mismatch" "$(_st_gate 190078519549 600000)" "DECLARATION-MISMATCH non-routine no"
    st_eq "declared improvement" "$(_st_gate 108113939859 -68900)" "declared-ok explain-improvement no"
    st_eq "small declaration" "$(_st_gate 116113939859 100)" "declared-ok routine yes"
    # The declared window's own boundary, at exact counts: base 1e6, declared
    # 1000 ppm, so own 5000 Ir is exactly 4000 ppm from the declaration.
    st_record "$_d/base.tsv" ir_count=1000000
    st_eq "declared window edge" "$(_st_gate 1005000 1000)" "declared-ok routine no"
    st_eq "declared window past the edge" "$(_st_gate 1005001 1000)" "DECLARATION-MISMATCH non-routine no"
    st_eq "declared window lower edge" "$(_st_gate 997000 1000)" "declared-ok routine no"
    st_eq "declared window past the lower edge" "$(_st_gate 996999 1000)" "DECLARATION-MISMATCH routine no"
    # A PR whose own cost plus interaction A (at most 1000 ppm) would exceed
    # 5000 ppm is caught here; the landed window also allows for movement of
    # main's cost between the PR's base and the landed parent.
    st_eq "own +4500 undeclared is a regression" "$(_st_gate 1004500 none)" "REGRESSION routine no"
    st_eq "own +3900 undeclared is ok" "$(_st_gate 1003900 none)" "ok routine no"
    st_eq "own +4729 declared" "$(_st_gate 1004729 4729)" "declared-ok routine no"
    # An override that would make the PR window zero, negative or unparsable
    # is refused with its own message, before any arithmetic on it.
    st_eq "unparsable tolerance override" \
        "$(TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM=5k sh "$SC_TOOL_DIR/self-compile.sh" check 2>&1 | head -n 1)" \
        "[self-compile] TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM must be a non-negative integer: 5k"
    st_eq "tolerance override at the class-M bound" \
        "$(TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM=1000 sh "$SC_TOOL_DIR/self-compile.sh" check 2>&1 | head -n 1)" \
        "[self-compile] TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM must exceed the class-M bound ($SC_CLASS_M_FAIL_PPM ppm): 1000"
}

st_declarations() {
    _d=$1
    printf 'self_compile/compile_cli_opt1\t+637000.25\townership checking (#8449)\n' > "$_d/ok.tsv"
    st_eq "declaration parse" "$(sc_declaration_parse "$_d/ok.tsv")" +637000.25
    printf 'self_compile/compile_cli_opt1\t-12\treason\r\n' > "$_d/crlf.tsv"
    st_eq "declaration crlf" "$(sc_declaration_parse "$_d/crlf.tsv")" -12
    printf 'self_compile/compile_cli_opt1\t1\ta\nself_compile/compile_cli_opt1\t2\tb\n' > "$_d/two.tsv"
    st_fails "two declarations" sc_declaration_parse "$_d/two.tsv"
    for _v in 1e3 nan inf +-5 5. .5 0x10 ''; do
        printf 'self_compile/compile_cli_opt1\t%s\treason\n' "$_v" > "$_d/bad.tsv"
        st_fails "malformed ppm '$_v'" sc_declaration_parse "$_d/bad.tsv"
    done
    printf 'self_compile/compile_cli_opt1\t5\t   \n' > "$_d/noreason.tsv"
    st_fails "empty reason" sc_declaration_parse "$_d/noreason.tsv"
    printf 'self_compile/compile_cli_opt1\t5\n' > "$_d/twofields.tsv"
    st_fails "missing reason" sc_declaration_parse "$_d/twofields.tsv"
    printf 'self_compile/compile_cli_opt2\t5\treason\n' > "$_d/metric.tsv"
    st_fails "other metric" sc_declaration_parse "$_d/metric.tsv"
    : > "$_d/empty.tsv"
    st_fails "empty declaration" sc_declaration_parse "$_d/empty.tsv"

    _dir=$SC_DECLARATION_DIR
    : > "$_d/none.diff"
    st_succeeds "no declaration change" sc_declaration_diff_check 42 "$_d/none.diff" no
    printf 'A\t%s/pr-42.tsv\n' "$_dir" > "$_d/own.diff"
    st_succeeds "own new declaration" sc_declaration_diff_check 42 "$_d/own.diff" no
    st_fails "own declaration already in B" sc_declaration_diff_check 42 "$_d/own.diff" yes
    printf 'A\t%s/pr-43.tsv\n' "$_dir" > "$_d/squat.diff"
    st_fails "squatting another PR's declaration" sc_declaration_diff_check 42 "$_d/squat.diff" no
    printf 'M\t%s/pr-7.tsv\n' "$_dir" > "$_d/mutate.diff"
    st_fails "mutating a merged declaration" sc_declaration_diff_check 42 "$_d/mutate.diff" no
    printf 'D\t%s/pr-7.tsv\n' "$_dir" > "$_d/delete.diff"
    st_fails "deleting a merged declaration" sc_declaration_diff_check 42 "$_d/delete.diff" no
    printf 'R100\t%s/pr-7.tsv\t%s/pr-42.tsv\n' "$_dir" "$_dir" > "$_d/rename.diff"
    st_fails "renaming a merged declaration onto this PR" sc_declaration_diff_check 42 "$_d/rename.diff" no
}

st_runs_json() {
    cat <<EOF
{"total_count": 7, "workflow_runs": [
 {"id": 900, "run_number": 90, "run_attempt": 1, "event": "pull_request", "head_branch": "t3/x", "head_sha": "$ST_SHA_B", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}},
 {"id": 901, "run_number": 91, "run_attempt": 1, "event": "push", "head_branch": "feature", "head_sha": "$ST_SHA_B", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}},
 {"id": 902, "run_number": 92, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "$ST_SHA_B", "path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}},
 {"id": 903, "run_number": 93, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "$ST_SHA_B", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "someone/typelisp"}},
 {"id": 904, "run_number": 94, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "$ST_SHA_C", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}},
 {"id": 800, "run_number": 80, "run_attempt": 2, "event": "push", "head_branch": "main", "head_sha": "$ST_SHA_B", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "failure", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}},
 {"id": 850, "run_number": 85, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "$ST_SHA_B", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "$ST_REPO"}, "head_repository": {"full_name": "$ST_REPO"}}
]}
EOF
}

st_jobs_json() {
    # st_jobs_json NAME ATTEMPT STATUS CONCLUSION [ATTEMPT STATUS CONCLUSION...]
    _stj_name=$1
    shift
    printf '{"jobs": ['
    _stj_sep=
    while [ "$#" -ge 3 ]; do
        printf '%s{"name": "%s", "run_attempt": %s, "status": "%s", "conclusion": %s}' \
            "$_stj_sep" "$_stj_name" "$1" "$2" "$( [ -n "$3" ] && printf '"%s"' "$3" || printf null)"
        _stj_sep=,
        shift 3
    done
    printf '{"name": "other", "run_attempt": 1, "status": "completed", "conclusion": "success"}' |
        sed "s/^/${_stj_sep:-}/"
    printf ']}\n'
}

st_selection() {
    _d=$1
    st_runs_json > "$_d/runs.json"
    st_eq "newest valid push-to-main run" "$(sc_select_reference_run "$_d/runs.json" "$ST_REPO" "$ST_SHA_B")" \
        "$(printf '850\t1\tcompleted\tsuccess')"
    printf '{"total_count": 0, "workflow_runs": []}\n' > "$_d/empty.json"
    st_eq "no run" "$(sc_select_reference_run "$_d/empty.json" "$ST_REPO" "$ST_SHA_B")" ""
    st_eq "only an explicitly empty listing proves zero runs" "$(sc_reference_runs_state "$_d/empty.json")" zero
    st_eq "a populated runs response proves presence" "$(sc_reference_runs_state "$_d/runs.json")" present
    for _sr_bad in '{"workflow_runs":[]}' '{"total_count":1,"workflow_runs":[]}' '{"total_count":0,"workflow_runs":[{}]}' '{"total_count":0,"workflow_runs":null}'; do
        printf '%s\n' "$_sr_bad" > "$_d/bad-runs.json"
        st_fails "malformed listing cannot prove zero runs" sc_reference_runs_state "$_d/bad-runs.json"
    done
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success 2 completed failure > "$_d/jobs.json"
    st_eq "latest job attempt" "$(sc_job_latest "$_d/jobs.json" "$SC_REFERENCE_JOB_NAME")" "$(printf '2\tcompleted\tfailure')"
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success > "$_d/partial.json"
    st_eq "a single attempt" "$(sc_job_latest "$_d/partial.json" "$SC_REFERENCE_JOB_NAME")" \
        "$(printf '1\tcompleted\tsuccess')"
    # Shaped like CI run 39449486169: "Re-run failed jobs" copied the
    # successful job into attempt 2 with its original runner and times.
    cat > "$_d/copied.json" <<EOF
{"jobs": [
 {"name": "Test + Integration (windows-latest)", "id": 118720167277, "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "2026-10-20T15:33:22Z", "completed_at": "2026-10-20T16:22:11Z", "runner_name": "GitHub Actions 1000045711"},
 {"name": "Test + Integration", "id": 118720167383, "run_attempt": 1, "status": "completed", "conclusion": "cancelled", "started_at": "2026-10-20T15:33:22Z", "completed_at": "2026-10-20T17:28:08Z", "runner_name": "GitHub Actions 1000045712"},
 {"name": "Test + Integration", "id": 118779718552, "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "2026-10-20T17:30:27Z", "completed_at": "2026-10-20T18:21:37Z", "runner_name": "GitHub Actions 1000045733"},
 {"name": "Test + Integration (windows-latest)", "id": 118779721247, "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "2026-10-20T15:33:22Z", "completed_at": "2026-10-20T16:22:11Z", "runner_name": "GitHub Actions 1000045711"}
]}
EOF
    st_eq "a copied job resolves to the attempt that ran it" \
        "$(sc_job_latest "$_d/copied.json" "Test + Integration (windows-latest)")" "$(printf '1\tcompleted\tsuccess')"
    st_eq "a re-run job is its own latest attempt" \
        "$(sc_job_latest "$_d/copied.json" "Test + Integration")" "$(printf '2\tcompleted\tsuccess')"
    cat > "$_d/rerun-pending.json" <<EOF
{"jobs": [
 {"name": "j", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "2026-10-20T15:33:22Z", "completed_at": "2026-10-20T16:22:11Z", "runner_name": "r1"},
 {"name": "j", "run_attempt": 2, "status": "queued", "conclusion": null, "started_at": null, "completed_at": null, "runner_name": null}
]}
EOF
    st_eq "a queued re-run is pending" "$(sc_job_latest "$_d/rerun-pending.json" j)" "$(printf '2\tqueued\t')"

    st_record "$_d/head.tsv" commit="$ST_SHA_D" run.event=pull_request run.workflow_ref="$ST_REPO/.github/workflows/ci.yml@refs/pull/9/merge"
    st_record "$_d/ref.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1
    _st_check() {
        sc_reference_record_check "$_d/$1" "$_d/head.tsv" "$ST_REPO" 850 1 "$ST_SHA_B" gate
    }
    st_succeeds "verified reference" _st_check ref.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_C" run.id=850 run.attempt=1
    st_fails "reference for another commit" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=851 run.attempt=1
    st_fails "reference from another run" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=2
    st_fails "mismatched run attempt" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.event=pull_request
    st_fails "dry-run record" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.workflow_ref="$ST_REPO/.github/workflows/ci.yml@refs/heads/main"
    st_fails "record from another workflow" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.repository=someone/typelisp
    st_fails "record from a fork" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.repository=JoNil-Botta/typelisp \
        run.workflow_ref="JoNil-Botta/typelisp/.github/workflows/self-compile-reference.yml@refs/heads/main"
    st_succeeds "reference recorded before the repository move" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.repository=JoNil-Botta/typelisp \
        run.workflow_ref="someone/typelisp/.github/workflows/self-compile-reference.yml@refs/heads/main"
    st_fails "reference from a fork's workflow" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 run.repository=JoNil-Botta/typelisp \
        run.workflow_ref="JoNil-Botta/typelisp/.github/workflows/self-compile-reference.yml@refs/heads/dev"
    st_fails "pre-move reference from another branch" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 authority=local
    st_fails "local record" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 key.valgrind=valgrind-old
    st_fails "reference from another environment" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 procedure=5555555555555555555555555555555555555555555555555555555555555555
    st_fails "reference measured by another procedure" _st_check x.tsv
    st_record "$_d/x.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 role=base-fallback
    st_fails "fallback record offered as a reference" _st_check x.tsv
}

st_api() {
    _d=$1
    # Verify bounded exponential backoff schedule and zero-delay override.
    st_eq "api retry backoff schedule" \
        "$(SC_RETRY_DELAY=10; printf '%s %s %s %s' "$(sc_retry_delay_for 1)" "$(sc_retry_delay_for 2)" "$(sc_retry_delay_for 3)" "$(sc_retry_delay_for 6)")" \
        "10 20 40 60"
    st_eq "api retry zero delay" "$(SC_RETRY_DELAY=0; sc_retry_delay_for 3)" 0

    # sc_api: transient failures then success on attempt 3, with stderr logging.
    printf '0\n' > "$_d/api-ok.count"
    _st_rc=0
    (
        SC_API_ATTEMPTS=3
        SC_RETRY_DELAY=0
        gh() {
            _c=$(cat "$_d/api-ok.count")
            _c=$((_c + 1))
            printf '%s\n' "$_c" > "$_d/api-ok.count"
            if [ "$_c" -lt 3 ]; then
                echo "gh: Bad Gateway (HTTP 502) try=$_c" >&2
                return 1
            fi
            printf '{"ok":true}\n'
        }
        sc_api "repos/$ST_REPO/runs" "$_d/api-ok.json"
    ) 2>"$_d/api-ok.log" || _st_rc=$?
    st_eq "sc_api transient-then-success exit" "$_st_rc" 0
    st_eq "sc_api transient-then-success attempts" "$(cat "$_d/api-ok.count")" 3
    st_eq "sc_api transient-then-success body" "$(cat "$_d/api-ok.json")" '{"ok":true}'
    st_succeeds "sc_api transient failure logs stderr tail" grep -F "Bad Gateway (HTTP 502) try=2" "$_d/api-ok.log"

    # sc_api: exhausted failures log stderr tail and stop at SC_API_ATTEMPTS.
    printf '0\n' > "$_d/api-fail.count"
    _st_rc=0
    (
        SC_API_ATTEMPTS=3
        SC_RETRY_DELAY=0
        gh() {
            _c=$(cat "$_d/api-fail.count")
            _c=$((_c + 1))
            printf '%s\n' "$_c" > "$_d/api-fail.count"
            echo "gh: Service Unavailable (HTTP 503) try=$_c" >&2
            return 1
        }
        sc_api "repos/$ST_REPO/fail" "$_d/api-fail.json"
    ) 2>"$_d/api-fail.log" || _st_rc=$?
    st_eq "sc_api exhausted failure exit" "$_st_rc" 1
    st_eq "sc_api exhausted failure attempts" "$(cat "$_d/api-fail.count")" 3
    st_fails "sc_api exhausted leaves no output file" test -e "$_d/api-fail.json"
    st_succeeds "sc_api exhausted logs stderr tail" grep -F "Service Unavailable (HTTP 503) try=3" "$_d/api-fail.log"

    # sc_download_artifact: transient gh failure + partial corrupt unzip then success.
    printf '0\n' > "$_d/dl-ok.count"
    _st_rc=0
    (
        SC_API_ATTEMPTS=3
        SC_RETRY_DELAY=0
        GITHUB_REPOSITORY=$ST_REPO
        gh() {
            _c=$(cat "$_d/dl-ok.count")
            _c=$((_c + 1))
            printf '%s\n' "$_c" > "$_d/dl-ok.count"
            if [ "$_c" -eq 1 ]; then
                printf 'truncated'
                echo "gh: Bad Gateway (HTTP 502) dl=1" >&2
                return 1
            elif [ "$_c" -eq 2 ]; then
                printf 'corrupt-zip'
                return 0
            fi
            printf 'good-zip'
        }
        unzip() {
            _u_zip=
            _u_dest=
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -q | -o) shift ;;
                    -d) _u_dest=$2; shift 2 ;;
                    *) _u_zip=$1; shift ;;
                esac
            done
            if [ "$(cat "$_u_zip")" = corrupt-zip ]; then
                printf 'poison\n' > "$_u_dest/poison.txt"
                echo "unzip: End-of-central-directory signature not found" >&2
                return 1
            fi
            if [ -e "$_u_dest/poison.txt" ]; then
                echo "unzip: stale poison file survived retry cleanup" >&2
                return 1
            fi
            printf 'verified\n' > "$_u_dest/record.tsv"
        }
        sc_download_artifact 1234 "$_d/dl-ok"
    ) 2>"$_d/dl-ok.log" || _st_rc=$?
    st_eq "sc_download_artifact transient-then-success exit" "$_st_rc" 0
    st_eq "sc_download_artifact transient-then-success attempts" "$(cat "$_d/dl-ok.count")" 3
    st_eq "sc_download_artifact extracted payload" "$(cat "$_d/dl-ok/record.tsv")" verified
    st_fails "sc_download_artifact cleaned partial extraction before retry" test -e "$_d/dl-ok/poison.txt"
    st_succeeds "sc_download_artifact logs gh stderr tail" grep -F "Bad Gateway (HTTP 502) dl=1" "$_d/dl-ok.log"
    st_succeeds "sc_download_artifact logs unzip stderr tail" grep -F "End-of-central-directory signature not found" "$_d/dl-ok.log"

    # sc_download_artifact: exhausted failure cleans DEST and DEST.zip and logs stderr.
    printf '0\n' > "$_d/dl-fail.count"
    _st_rc=0
    (
        SC_API_ATTEMPTS=3
        SC_RETRY_DELAY=0
        GITHUB_REPOSITORY=$ST_REPO
        gh() {
            _c=$(cat "$_d/dl-fail.count")
            _c=$((_c + 1))
            printf '%s\n' "$_c" > "$_d/dl-fail.count"
            printf 'corrupt-zip'
        }
        unzip() {
            _u_dest=
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -d) _u_dest=$2; shift 2 ;;
                    *) shift ;;
                esac
            done
            printf 'poison\n' > "$_u_dest/poison.txt"
            echo "unzip: bad archive" >&2
            return 1
        }
        sc_download_artifact 5678 "$_d/dl-fail"
    ) 2>"$_d/dl-fail.log" || _st_rc=$?
    st_eq "sc_download_artifact exhausted exit" "$_st_rc" 1
    st_eq "sc_download_artifact exhausted attempts" "$(cat "$_d/dl-fail.count")" 3
    st_fails "sc_download_artifact exhausted cleans DEST" test -e "$_d/dl-fail"
    st_fails "sc_download_artifact exhausted cleans DEST.zip" test -e "$_d/dl-fail.zip"
    st_succeeds "sc_download_artifact exhausted logs stderr tail" grep -F "unzip: bad archive" "$_d/dl-fail.log"

    # --cached-base-only sets SC_API_ATTEMPTS=1: single-attempt behavior intact.
    printf '0\n' > "$_d/cached-api.count"
    printf '0\n' > "$_d/cached-dl.count"
    _st_rc=0
    (
        SC_API_ATTEMPTS=1
        SC_RETRY_DELAY=0
        GITHUB_REPOSITORY=$ST_REPO
        gh() {
            _c=$(cat "$_d/cached-api.count")
            printf '%s\n' "$((_c + 1))" > "$_d/cached-api.count"
            echo "gh: timeout" >&2
            return 1
        }
        sc_api "repos/$ST_REPO/runs" "$_d/cached-api.json"
    ) 2>/dev/null || _st_rc=$?
    st_eq "single-attempt sc_api exit" "$_st_rc" 1
    st_eq "single-attempt sc_api count" "$(cat "$_d/cached-api.count")" 1
    _st_rc=0
    (
        SC_API_ATTEMPTS=1
        SC_RETRY_DELAY=0
        GITHUB_REPOSITORY=$ST_REPO
        gh() {
            _c=$(cat "$_d/cached-dl.count")
            printf '%s\n' "$((_c + 1))" > "$_d/cached-dl.count"
            echo "gh: timeout" >&2
            return 1
        }
        sc_download_artifact 9999 "$_d/cached-dl"
    ) 2>/dev/null || _st_rc=$?
    st_eq "single-attempt sc_download_artifact exit" "$_st_rc" 1
    st_eq "single-attempt sc_download_artifact count" "$(cat "$_d/cached-dl.count")" 1
}

# Fixture API: endpoints map to files under $ST_API; a missing file is an
# API error. Artifacts are directories under $ST_ART/<run>/<name>.
st_api_file() {
    printf '%s' "$1" | tr '/?&=' '____'
}

st_resolve() {
    _d=$1
    ST_API=$_d/api
    ST_ART=$_d/art
    mkdir -p "$ST_API" "$ST_ART"
    sc_api() {
        _f="$ST_API/$(st_api_file "$1")"
        [ -f "$_f" ] || return 1
        sc_json_ok "$_f" || return 1
        cp "$_f" "$2"
    }
    sc_download_artifact() {
        [ -d "$ST_ART/id-$1" ] || return 1
        mkdir -p "$2"
        cp -R "$ST_ART/id-$1/." "$2/"
    }
    sc_commit_tree() {
        printf '%s\n' "$ST_TREE_1"
    }
    GITHUB_REPOSITORY=$ST_REPO
    _runs="repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$ST_SHA_B&per_page=50"
    _jobs="repos/$ST_REPO/actions/runs/850/jobs?filter=all&per_page=100"
    _arts="repos/$ST_REPO/actions/runs/850/artifacts?name=$SC_REFERENCE_ARTIFACT&per_page=100"
    st_record "$_d/head.tsv" commit="$ST_SHA_D" run.event=pull_request
    _st_n=0
    _st_scenario() {
        _st_n=$((_st_n + 1))
        sc_resolve_reference "$ST_SHA_B" "$_d/head.tsv" "$_d/out-$_st_n"
        printf '%s' "$SC_REF_STATUS"
    }
    st_eq "api error" "$(_st_scenario)" api-error
    st_runs_json > "$ST_API/$(st_api_file "$_runs")"
    st_eq "jobs api error" "$(_st_scenario)" api-error
    printf '<html>502</html>\n' > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "a non-JSON body is an api error" "$(_st_scenario)" api-error
    printf '{"jobs": []}\n' > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "completed workflow missing its reference job" "$(_st_scenario)" rejected
    st_runs_json | jq '(.workflow_runs[] | select(.id == 850) | .status) = "in_progress"' \
        > "$ST_API/$(st_api_file "$_runs")"
    st_eq "unlisted reference job in a running workflow" "$(_st_scenario)" queued
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 queued "" > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "queued reference" "$(_st_scenario)" queued
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 in_progress "" > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "running reference" "$(_st_scenario)" in_progress
    st_fails "a queued reference is not polled" sc_reference_poll_delay queued 0 1800 60
    st_eq "a running reference is polled" "$(sc_reference_poll_delay in_progress 0 1800 60)" 60
    st_eq "a running reference's poll is capped by the overall wait" "$(sc_reference_poll_delay in_progress 0 2 60)" 2
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed failure > "$ST_API/$(st_api_file "$_jobs")"
    printf '{"artifacts": []}\n' > "$ST_API/$(st_api_file "$_arts")"
    st_eq "failed producing job" "$(_st_scenario)" rejected
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "missing artifact" "$(_st_scenario)" rejected
    printf '{"artifacts": [{"id": 8501, "name": "%s", "expired": true, "workflow_run": {"id": 850}}]}\n' \
        "$SC_REFERENCE_ARTIFACT" > "$ST_API/$(st_api_file "$_arts")"
    st_eq "expired artifact" "$(_st_scenario)" rejected
    printf '{"artifacts": [{"id": 8501, "name": "%s", "expired": false, "workflow_run": {"id": 850}}]}\n' \
        "$SC_REFERENCE_ARTIFACT" > "$ST_API/$(st_api_file "$_arts")"
    st_eq "download failure" "$(_st_scenario)" api-error
    mkdir -p "$ST_ART/id-8501"
    st_record "$ST_ART/id-8501/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1
    st_eq "verified reference" "$(_st_scenario)" ok
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success 2 completed success > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "artifact from an older attempt" "$(_st_scenario)" rejected
    st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success > "$ST_API/$(st_api_file "$_jobs")"
    st_record "$ST_ART/id-8501/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 tree="$ST_TREE_2"
    st_eq "record tree is not the commit's" "$(_st_scenario)" rejected
    st_record "$ST_ART/id-8501/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1 key.valgrind=valgrind-3.24.0
    st_eq "separate-job environment mismatch" "$(_st_scenario)" rejected
    # A fully re-run reference job uploads a second artifact of the same name;
    # the newest is the latest executed attempt's.
    st_record "$ST_ART/id-8501/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1
    mkdir -p "$ST_ART/id-8502"
    st_record "$ST_ART/id-8502/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=2
    printf '{"artifacts": [{"id": 8501, "name": "%s", "expired": false, "workflow_run": {"id": 850}}, {"id": 8502, "name": "%s", "expired": false, "workflow_run": {"id": 850}}]}\n' \
        "$SC_REFERENCE_ARTIFACT" "$SC_REFERENCE_ARTIFACT" > "$ST_API/$(st_api_file "$_arts")"
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r1"}, {"name": "%s", "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "t3", "completed_at": "t4", "runner_name": "r2"}]}\n' \
        "$SC_REFERENCE_JOB_NAME" "$SC_REFERENCE_JOB_NAME" > "$ST_API/$(st_api_file "$_jobs")"
    st_eq "two attempts' artifacts: the newest is used" "$(_st_scenario)" ok
    sc_resolve_reference "$ST_SHA_B" "$_d/head.tsv" "$_d/out-two-attempts"
    st_eq "two attempts' artifacts: bound to the latest attempt" \
        "$(sc_record_get "$_d/out-two-attempts/record.tsv" run.attempt)" 2
    st_record "$ST_ART/id-8502/record.tsv" commit="$ST_SHA_B" run.id=850 run.attempt=1
    st_eq "a newest artifact from an older attempt is rejected" "$(_st_scenario)" rejected

    # PR artifact binding.
    mkdir -p "$_d/pr"
    {
        sc_record_line schema "$SC_RESULT_SCHEMA"
        sc_record_line pr 42
        sc_record_line head "$ST_SHA_E"
        sc_record_line merge "$ST_SHA_D"
        sc_record_line base "$ST_SHA_B"
        sc_record_line run.repository "$ST_REPO"
        sc_record_line run.id 700
        sc_record_line run.attempt 2
        sc_record_line run.event pull_request
    } > "$_d/pr/result.tsv"
    st_record "$_d/pr/head.tsv" commit="$ST_SHA_D" run.id=700 run.attempt=2 run.event=pull_request
    st_record "$_d/pr/base.tsv" commit="$ST_SHA_B"
    st_succeeds "PR attribution binds H, T and B" sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_E" 700 2 "$ST_REPO"
    st_fails "PR record for another head" sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_F" 700 2 "$ST_REPO"
    st_fails "PR record from a stale attempt" sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_E" 700 3 "$ST_REPO"
    st_fails "PR record for another PR" sc_pr_record_binding "$_d/pr" 43 "$ST_SHA_E" 700 2 "$ST_REPO"
    st_record "$_d/pr/base.tsv" commit="$ST_SHA_C"
    st_fails "PR base record of another commit" sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_E" 700 2 "$ST_REPO"
    st_record "$_d/pr/base.tsv" commit="$ST_SHA_B"
    # The repository moved from JoNil-Botta/typelisp (#10940): that one old
    # slug names the same repository, no other does.
    cp "$_d/pr/result.tsv" "$_d/pr/result.current"
    sed 's|^run\.repository\t.*|run.repository\tJoNil-Botta/typelisp|' "$_d/pr/result.current" > "$_d/pr/result.tsv"
    st_succeeds "a PR record from before the repository move is attributed" \
        sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_E" 700 2 JoNil/typelisp
    sed 's|^run\.repository\t.*|run.repository\tother/typelisp|' "$_d/pr/result.current" > "$_d/pr/result.tsv"
    st_fails "a PR record from another repository is refused" \
        sc_pr_record_binding "$_d/pr" 42 "$ST_SHA_E" 700 2 JoNil/typelisp
    mv "$_d/pr/result.current" "$_d/pr/result.tsv"
    st_succeeds "the old slug names the moved repository" sc_same_repository JoNil-Botta/typelisp JoNil/typelisp
    st_fails "the new slug does not name the old repository" sc_same_repository JoNil/typelisp JoNil-Botta/typelisp
    st_fails "another owner is another repository" sc_same_repository JoNil-Botta/typelisp other/typelisp
    st_fails "another repository of the old owner is refused" sc_same_repository JoNil-Botta/other JoNil/typelisp

    unset ST_API ST_ART
}

# st_entry DIR PARENT_IR COMMIT_IR [OPTIONS]  ->  ledger entry inputs.
# Options: tc= tp= tt= tb= mt= mb= own= declared= nopr pkey= ckey= tkey= tcode=
#          rmt= rmb= (a reproduction of T and B in the landed identity)
# pkey=, ckey= and tkey= set the parent, landed and PR records' key.valgrind:
# another environment is one whose comparable identity differs.
st_entry() {
    _ste=$1
    [ ! -e "$_ste" ] || sc_fail "self-test entry directory exists: $_ste"
    mkdir -p "$_ste"
    _ste_mp=$2
    _ste_mc=$3
    shift 3
    _ste_tc=$ST_TREE_2
    _ste_tp=$ST_TREE_1
    _ste_tt=$ST_TREE_2
    _ste_tb=$ST_TREE_1
    _ste_mt=$_ste_mc
    _ste_mb=$_ste_mp
    _ste_own=
    _ste_declared=none
    _ste_pr=yes
    _ste_pkey=valgrind-3.22.0
    _ste_ckey=valgrind-3.22.0
    _ste_tkey=valgrind-3.22.0
    _ste_tcode=8888888888888888888888888888888888888888888888888888888888888888
    _ste_mt_set=no
    _ste_rmt=
    _ste_rmb=
    for _ste_o in "$@"; do
        case "$_ste_o" in
            tc=*) _ste_tc=${_ste_o#tc=} ;;
            tp=*) _ste_tp=${_ste_o#tp=} ;;
            tt=*) _ste_tt=${_ste_o#tt=} ;;
            tb=*) _ste_tb=${_ste_o#tb=} ;;
            mt=*) _ste_mt=${_ste_o#mt=}; _ste_mt_set=yes ;;
            rmt=*) _ste_rmt=${_ste_o#rmt=} ;;
            rmb=*) _ste_rmb=${_ste_o#rmb=} ;;
            mb=*) _ste_mb=${_ste_o#mb=} ;;
            own=*) _ste_own=${_ste_o#own=} ;;
            declared=*) _ste_declared=${_ste_o#declared=} ;;
            nopr) _ste_pr=no ;;
            pkey=*) _ste_pkey=${_ste_o#pkey=} ;;
            ckey=*) _ste_ckey=${_ste_o#ckey=} ;;
            tkey=*) _ste_tkey=${_ste_o#tkey=} ;;
            tcode=*) _ste_tcode=${_ste_o#tcode=} ;;
        esac
    done
    if [ -n "$_ste_own" ] && [ "$_ste_mt_set" = no ]; then
        _ste_mt=$(sc_bn add "$_ste_mb" "$_ste_own")
    fi
    [ -n "$_ste_own" ] || _ste_own=$(sc_bn sub "$_ste_mt" "$_ste_mb")
    printf '%s\n' "$ST_SHA_C" > "$_ste/commit"
    printf '%s\n' "$ST_SHA_B" > "$_ste/parent"
    printf '%s\n' "$_ste_tc" > "$_ste/tree.commit"
    printf '%s\n' "$_ste_tp" > "$_ste/tree.parent"
    st_record "$_ste/parent.tsv" commit="$ST_SHA_B" tree="$_ste_tp" ir_count="$_ste_mp" key.valgrind="$_ste_pkey"
    st_record "$_ste/landed.tsv" commit="$ST_SHA_C" tree="$_ste_tc" ir_count="$_ste_mc" key.valgrind="$_ste_ckey"
    if [ "$_ste_pr" = yes ]; then
        {
            sc_record_line schema "$SC_RESULT_SCHEMA"
            sc_record_line pr 42
            sc_record_line head "$ST_SHA_E"
            sc_record_line merge "$ST_SHA_D"
            sc_record_line base "$ST_SHA_F"
            sc_record_line own "$_ste_own"
            sc_record_line declared_ppm "$_ste_declared"
        } > "$_ste/pr.tsv"
        st_record "$_ste/pr-head.tsv" commit="$ST_SHA_D" tree="$_ste_tt" ir_count="$_ste_mt" key.valgrind="$_ste_tkey" \
            compiler_sha256="$_ste_tcode" run.event=pull_request
        st_record "$_ste/pr-base.tsv" commit="$ST_SHA_F" tree="$_ste_tb" ir_count="$_ste_mb" key.valgrind="$_ste_tkey" \
            role=base-fallback run.event=pull_request
        printf '%s\n%s\n' "$ST_SHA_A" "$ST_SHA_F" > "$_ste/merges-between"
        if [ -n "$_ste_rmt" ]; then
            st_record "$_ste/rep-head.tsv" commit="$ST_SHA_E" tree="$_ste_tt" ir_count="$_ste_rmt" \
                key.valgrind="$_ste_ckey" role=head-reproduction
            st_record "$_ste/rep-base.tsv" commit="$ST_SHA_F" tree="$_ste_tb" ir_count="$_ste_rmb" \
                key.valgrind="$_ste_ckey" role=base-fallback
        fi
    fi
}

st_entry_says() {
    sc_ledger_entry "$1" > "$1/entry.tsv"
    printf '%s %s %s' "$(sc_record_get "$1/entry.tsv" class)" "$(sc_record_get "$1/entry.tsv" outcome)" \
        "$(sc_record_get "$1/entry.tsv" failures 2>/dev/null || printf -)"
}

st_ledger() {
    _d=$1
    # M(p) = 1e11 keeps the ppm thresholds readable: 1000 ppm = 1e8 Ir.
    _P=100000000000
    st_entry "$_d/s-ok" "$_P" 100000050000 mt=100000049700
    st_eq "class S within bounds" "$(st_entry_says "$_d/s-ok")" "S ok -"
    st_eq "class S residual" "$(sc_record_get "$_d/s-ok/entry.tsv" r)" 300
    st_eq "class S from the PR's own report" "$(sc_record_get "$_d/s-ok/entry.tsv" own_source)" "PR report"
    # A landed record published before the kernel was recorded as info.kernel
    # still classifies, and records an unknown kernel in the pair identity.
    st_entry "$_d/s-old-record" "$_P" 100000050000 mt=100000049700
    awk -F '\t' '$1 != "info.kernel"' "$_d/s-old-record/landed.tsv" > "$_d/s-old-record/landed-old.tsv" &&
        mv "$_d/s-old-record/landed-old.tsv" "$_d/s-old-record/landed.tsv"
    st_eq "a landed record without info.kernel still classifies" "$(st_entry_says "$_d/s-old-record")" "S ok -"
    st_eq "an unknown kernel is recorded in the pair identity" \
        "$(sc_record_get "$_d/s-old-record/entry.tsv" pair_identity | cut -d'|' -f1)" unknown
    st_entry "$_d/s-warn" "$_P" 100000050000 mt=100000048999
    st_eq "class S warning" "$(st_entry_says "$_d/s-warn")" "S warning -"
    st_entry "$_d/s-fail" "$_P" 100000050000 mt=100000039999
    st_eq "class S failure" "$(st_entry_says "$_d/s-fail")" "S numerical-failure class-s class-s-attribution"
    # A PR measured in another identity is never subtracted from the landed
    # pair: it is reproduced in the landed identity, or the entry fails closed.
    st_entry "$_d/s-xenv" "$_P" 100000050000 mt=100100049800 mb=100100000000 tkey=valgrind-old
    st_eq "class S cross-environment, not reproduced" "$(st_entry_says "$_d/s-xenv")" "none comparability-failure comparability"
    st_entry "$_d/s-xenv-rep" "$_P" 100000050000 mt=100100049800 mb=100100000000 tkey=valgrind-old \
        rmt=100000050200 rmb="$_P"
    st_eq "class S cross-environment, reproduced" "$(st_entry_says "$_d/s-xenv-rep")" "S ok -"
    st_eq "class S reproduction is marked" "$(sc_record_get "$_d/s-xenv-rep/entry.tsv" own_source)" \
        "reproduced in the landed pair's identity"
    st_eq "class S reproduced residual is the paired delta" "$(sc_record_get "$_d/s-xenv-rep/entry.tsv" r)" 400
    st_eq "class S keeps the original report" "$(sc_record_get "$_d/s-xenv-rep/entry.tsv" own_original)" 49800
    st_eq "class S accounts the PR-reported own" "$(sc_record_get "$_d/s-xenv-rep/entry.tsv" own)" 49800
    st_eq "class S records the reproduced own" "$(sc_record_get "$_d/s-xenv-rep/entry.tsv" own_reproduced)" 50200
    # A PR report that its reproduction contradicts fails class S (probe P1).
    st_entry "$_d/s-xenv-p1" "$_P" 100000050000 tkey=valgrind-old own=250100 rmt=100000050000 rmb="$_P"
    st_eq "a contradicted reproduced report fails class S" "$(st_entry_says "$_d/s-xenv-p1")" "S numerical-failure class-s"
    st_eq "the contradiction is the residual" "$(sc_record_get "$_d/s-xenv-p1/entry.tsv" r)" -200100
    st_entry "$_d/s-xenv-badrep" "$_P" 100000050000 tkey=valgrind-old rmt=100000050000 rmb="$_P"
    st_record "$_d/s-xenv-badrep/rep-base.tsv" commit="$ST_SHA_F" tree="$ST_TREE_4" ir_count="$_P"
    st_eq "a reproduction of another tree is refused" "$(st_entry_says "$_d/s-xenv-badrep")" \
        "none comparability-failure comparability"
    st_entry "$_d/s-code" "$_P" 100000050000 tcode=6666666666666666666666666666666666666666666666666666666666666666
    st_eq "class S across commit-stamped builds" "$(st_entry_says "$_d/s-code")" "S ok -"
    st_eq "class S notes the commit stamp" "$(sc_record_get "$_d/s-code/entry.tsv" r_compiler)" commit-stamped
    # Equal final trees, different parents: reproduction is class S, attribution class M.
    st_entry "$_d/s-moved" "$_P" 100000050000 mt=100000050100 tb="$ST_TREE_3" mb=99999990000
    st_eq "equal final trees, different parents" "$(st_entry_says "$_d/s-moved")" "S warning -"
    st_eq "equal final trees, different parents warns" "$(sc_record_get "$_d/s-moved/entry.tsv" warnings)" class-m
    st_eq "equal final trees attribute under M" "$(sc_record_get "$_d/s-moved/entry.tsv" a_class)" M
    st_eq "equal final trees list the B..p merges" "$(sc_record_get "$_d/s-moved/entry.tsv" merges_between)" "$ST_SHA_A $ST_SHA_F"
    st_entry "$_d/m-ok" "$_P" 100000050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=45000
    st_eq "class M within bounds" "$(st_entry_says "$_d/m-ok")" "M ok -"
    st_entry "$_d/m-warn" "$_P" 100000050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=39999
    st_eq "class M warning" "$(st_entry_says "$_d/m-warn")" "M warning -"
    st_eq "class M warning warns" "$(sc_record_get "$_d/m-warn/entry.tsv" warnings)" class-m
    st_entry "$_d/m-edge" "$_P" 100100050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=50000
    st_eq "class M at 1000 ppm" "$(st_entry_says "$_d/m-edge")" "M warning -"
    st_eq "class M at 1000 ppm warns" "$(sc_record_get "$_d/m-edge/entry.tsv" warnings)" class-m
    st_entry "$_d/m-fail" "$_P" 100100050001 tt="$ST_TREE_3" tb="$ST_TREE_4" own=50000
    st_eq "class M failure" "$(st_entry_says "$_d/m-fail")" "M numerical-failure class-m"
    st_entry "$_d/m-xenv" "$_P" 100000050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=50000 tkey=valgrind-old
    st_eq "class M cross-environment, not reproduced" "$(st_entry_says "$_d/m-xenv")" "none comparability-failure comparability"
    st_entry "$_d/m-xenv-rep" "$_P" 100000050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=50000 tkey=valgrind-old \
        rmt=100000047000 rmb=99999999000
    st_eq "class M cross-environment, reproduced" "$(st_entry_says "$_d/m-xenv-rep")" "M ok -"
    st_eq "class M reproduced own cost" "$(sc_record_get "$_d/m-xenv-rep/entry.tsv" own_reproduced)" 48000
    st_eq "class M accounts the PR-reported own" "$(sc_record_get "$_d/m-xenv-rep/entry.tsv" own)" 50000
    st_entry "$_d/pair-xenv" "$_P" 100000050000 pkey=valgrind-old
    st_eq "incomparable pair" "$(st_entry_says "$_d/pair-xenv")" "none comparability-failure comparability"
    st_entry "$_d/window" "$_P" 100500000001 mt=100500000001 mb="$_P"
    st_eq "landed gate window breach" "$(st_entry_says "$_d/window")" "S numerical-failure landed-gate-window"
    st_eq "landed cost above +5000 ppm is non-routine" "$(sc_record_get "$_d/window/entry.tsv" routing)" non-routine
    # The landed window is unchanged: it still accepts +4999 and +5000 ppm,
    # while the PR gate now stops at +4000 ppm.
    st_entry "$_d/window-in" "$_P" 100499900000
    st_eq "landed gate window accepts +4999 ppm" "$(st_entry_says "$_d/window-in")" "S ok -"
    st_entry "$_d/window-edge" "$_P" 100500000000
    st_eq "landed gate window accepts +5000 ppm" "$(st_entry_says "$_d/window-edge")" "S ok -"
    st_entry "$_d/window-over" "$_P" 100500100000
    st_eq "landed gate window rejects +5001 ppm" "$(st_entry_says "$_d/window-over")" "S numerical-failure landed-gate-window"
    st_entry "$_d/window-declared" "$_P" 100700000000 mt=100700000000 mb="$_P" declared=7000
    st_eq "declared landed cost within its window" "$(st_entry_says "$_d/window-declared")" "S ok -"
    # #9843: +637000 ppm on B = 1e11 Ir declares a cost of 63.7e9 Ir.
    st_entry "$_d/window-main-grew" 101000000000 164700000000 \
        tt="$ST_TREE_3" tb="$ST_TREE_4" mb="$_P" own=63700000000 declared=637000
    st_eq "large declaration lands after main grows 1%" "$(st_entry_says "$_d/window-main-grew")" "M ok -"
    # With main down 1%, the parent-based tolerance is 495000000 Ir. The
    # reported own cost passes the PR gate, and the interaction is under 1000 ppm.
    st_entry "$_d/window-moved-edge" 99000000000 162205000000 \
        tt="$ST_TREE_3" tb="$ST_TREE_4" mb="$_P" own=63301000000 declared=637000
    st_eq "moved main accepts the exact landed tolerance" "$(st_entry_says "$_d/window-moved-edge")" "M warning -"
    st_entry "$_d/window-moved-over" 99000000000 162204999999 \
        tt="$ST_TREE_3" tb="$ST_TREE_4" mb="$_P" own=63301000000 declared=637000
    st_eq "moved main rejects one Ir outside the landed tolerance" "$(st_entry_says "$_d/window-moved-over")" \
        "M numerical-failure landed-gate-window"
    st_entry "$_d/binary" "$_P" 100000050000
    echo "commit X built with the same as/ld measured two different compilers" > "$_d/binary/binary-problem"
    st_eq "a same-commit binary mismatch fails the entry" "$(st_entry_says "$_d/binary")" \
        "S comparability-failure comparability"
    st_entry "$_d/nopr" "$_P" 100000050000 nopr
    st_eq "missing attribution" "$(st_entry_says "$_d/nopr")" "none attribution-failure attribution"
    st_entry "$_d/nopr-window" "$_P" 101000000000 nopr
    st_eq "the landed window is checked without attribution" "$(st_entry_says "$_d/nopr-window")" \
        "none attribution-failure+numerical-failure landed-gate-window attribution"
    st_eq "an unattributed landed cost is routed" "$(sc_record_get "$_d/nopr-window/entry.tsv" routing)" non-routine
    st_entry "$_d/xenv-window" "$_P" 101000000000 tkey=valgrind-old
    st_eq "the landed window is checked without a comparable PR report" "$(st_entry_says "$_d/xenv-window")" \
        "none comparability-failure+numerical-failure landed-gate-window comparability"
    st_entry "$_d/m-diff" "$_P" 100000050000 tt="$ST_TREE_3" tb="$ST_TREE_4" own=50000 tkey=valgrind-old \
        rmt=100000047000 rmb=99999999000
    st_eq "a reproduced PR report keeps its identity differences" \
        "$(st_entry_says "$_d/m-diff" >/dev/null; sc_record_get "$_d/m-diff/entry.tsv" pr_identity_differences | cut -d: -f1)" key.valgrind
}

st_account() {
    _d=$1
    sc_account_seed "$ST_SHA_D" "$ST_SHA_F" 100000000000 > "$_d/acc0.tsv"
    # _st_entry_file NAME COMMIT STEP OWN R OUTCOME FAILURES PAIR_IDENTITY
    _st_entry_file() {
        {
            sc_record_line commit "$2"
            sc_record_line class S
            sc_record_line a_class S
            [ "$3" = - ] || sc_record_line step "$3"
            [ "$4" = - ] || sc_record_line own "$4"
            if [ "$3" != - ] && [ "$4" != - ]; then
                sc_record_line a "$(sc_bn sub "$3" "$4")"
            fi
            [ "$5" = - ] || sc_record_line r "$5"
            sc_record_line outcome "$6"
            sc_record_line failures "$7"
            sc_record_line pair_identity "$8"
        } > "$_d/e-$1.tsv"
    }
    _st_sum() {
        sc_account_summary "$1" | awk -F '\t' -v k="$2" '$1 == k { print $2 }'
    }
    _st_entry_file a "$ST_SHA_A" 1500 1000 500 ok - k1
    _st_entry_file b "$ST_SHA_B" 1500 1000 500 ok - k1
    _st_entry_file c "$ST_SHA_C" 1500 1000 500 ok - k2
    sc_account_apply "$_d/acc0.tsv" "$_d/e-a.tsv" > "$_d/acc1.tsv"
    sc_account_apply "$_d/acc1.tsv" "$_d/e-b.tsv" > "$_d/acc2.tsv"
    sc_account_apply "$_d/acc2.tsv" "$_d/e-c.tsv" > "$_d/acc3.tsv"
    st_eq "subthreshold steps accumulate" "$(_st_sum "$_d/acc3.tsv" sum.step)" 4500
    st_eq "subthreshold reported costs accumulate" "$(_st_sum "$_d/acc3.tsv" sum.own)" 3000
    st_eq "subthreshold A accumulates" "$(_st_sum "$_d/acc3.tsv" sum.a)" 1500
    st_eq "subthreshold class S residuals accumulate" "$(_st_sum "$_d/acc3.tsv" sum.r_s)" 1500
    st_eq "merge count" "$(_st_sum "$_d/acc3.tsv" merges)" 3
    st_eq "identity segments" "$(_st_sum "$_d/acc3.tsv" segments)" 2
    st_eq "complete account" "$(_st_sum "$_d/acc3.tsv" complete)" yes
    st_eq "last merge" "$(sc_record_get "$_d/acc3.tsv" last.commit)" "$ST_SHA_C"
    st_eq "clean account" "$(sc_account_outcome "$_d/acc3.tsv")" clean
    st_succeeds "account names its last merge" sc_account_valid "$_d/acc3.tsv" "$ST_SHA_C"
    st_fails "account is not another merge's" sc_account_valid "$_d/acc3.tsv" "$ST_SHA_B"
    _st_entry_file e "$ST_SHA_E" 20000 1000 19000 numerical-failure class-s k2
    sc_account_apply "$_d/acc3.tsv" "$_d/e-e.tsv" > "$_d/acc4.tsv"
    st_eq "failure is unresolved" "$(sc_account_outcome "$_d/acc4.tsv")" unresolved
    _st_entry_file f "$ST_SHA_F" 100 100 0 ok - k2
    sc_account_apply "$_d/acc4.tsv" "$_d/e-f.tsv" > "$_d/acc5.tsv"
    st_eq "a later clean merge clears nothing" "$(sc_account_outcome "$_d/acc5.tsv")" unresolved
    st_eq "failures count" "$(_st_sum "$_d/acc5.tsv" count.failures)" 1
    printf '%s\tnumerical-failure\thttps://example.invalid/diagnosis\n' "$ST_SHA_A" > "$_d/resolutions-other.tsv"
    : > "$_d/resolutions-empty.tsv"
    sc_account_resolve "$_d/acc5.tsv" "$_d/resolutions-empty.tsv" > "$_d/acc5e.tsv"
    st_eq "an empty resolutions file keeps the account" "$(_st_sum "$_d/acc5e.tsv" merges)" 5
    st_eq "an empty resolutions file clears nothing" "$(sc_account_outcome "$_d/acc5e.tsv")" unresolved
    printf '# only a comment\n' > "$_d/resolutions-comment.tsv"
    sc_account_resolve "$_d/acc5.tsv" "$_d/resolutions-comment.tsv" > "$_d/acc5c.tsv"
    st_eq "a comment-only resolutions file keeps the account" "$(_st_sum "$_d/acc5c.tsv" merges)" 5
    sc_account_resolve "$_d/acc5.tsv" "$_d/resolutions-other.tsv" > "$_d/acc6.tsv"
    st_eq "a resolution for another merge clears nothing" "$(sc_account_outcome "$_d/acc6.tsv")" unresolved
    printf '# commit\toutcome\treference\n%s\tnumerical-failure\thttps://example.invalid/diagnosis\n' \
        "$ST_SHA_E" > "$_d/resolutions.tsv"
    sc_account_resolve "$_d/acc5.tsv" "$_d/resolutions.tsv" > "$_d/acc7.tsv"
    st_eq "reviewed resolution" "$(sc_account_outcome "$_d/acc7.tsv")" clean
    st_eq "resolution stays on record" "$(sc_record_get "$_d/acc7.tsv" resolved | cut -f1)" "$ST_SHA_E"
    st_eq "resolved failures stay counted" "$(_st_sum "$_d/acc7.tsv" count.failures)" 1
    # A merge whose step was never measured keeps the totals incomplete; a
    # resolution cannot clear it, only a repaired entry can.
    _st_g=1234567890123456789012345678901234567890
    _st_entry_file g "$_st_g" - - - comparability-failure comparability -
    sc_account_apply "$_d/acc7.tsv" "$_d/e-g.tsv" > "$_d/acc8.tsv"
    st_eq "a merge without a comparable step is counted" "$(_st_sum "$_d/acc8.tsv" count.missing_steps)" 1
    st_eq "an unmeasured step makes the account incomplete" "$(_st_sum "$_d/acc8.tsv" complete)" no
    st_eq "missing quantities are not summed as zero" "$(_st_sum "$_d/acc8.tsv" sum.step)" 24600
    printf '%s\tcomparability-failure\thttps://example.invalid/x\n' "$_st_g" > "$_d/resolutions-nostep.tsv"
    sc_account_resolve "$_d/acc8.tsv" "$_d/resolutions-nostep.tsv" > "$_d/acc9.tsv"
    st_eq "a resolution without an accounted step is refused" "$(sc_account_outcome "$_d/acc9.tsv")" unresolved
    st_eq "the refusal is recorded" "$(sc_record_get "$_d/acc9.tsv" resolution_refused | cut -f1)" "$_st_g"
    _st_entry_file g2 "$_st_g" 700 600 100 ok - k2
    sc_account_apply "$_d/acc9.tsv" "$_d/e-g2.tsv" > "$_d/acc10.tsv"
    st_eq "a repaired entry replaces its line" "$(grep -c "^entry	$_st_g" "$_d/acc10.tsv" | tr -d ' ')" 1
    st_eq "the repair completes the totals" "$(_st_sum "$_d/acc10.tsv" complete)" yes
    st_eq "the repair re-folds the sums" "$(_st_sum "$_d/acc10.tsv" sum.step)" 25300
    st_eq "a repair does not move the last merge" "$(sc_record_get "$_d/acc10.tsv" last.commit)" "$_st_g"
    st_eq "the repaired account is clean" "$(sc_account_outcome "$_d/acc10.tsv")" clean
    # A reproduced comparison: the account keeps the PR-reported own, A uses
    # the reproduced own, and the reproduction delta makes the totals add up.
    sc_account_seed "$ST_SHA_D" "$ST_SHA_F" 100000000000 > "$_d/rep0.tsv"
    {
        sc_record_line commit "$ST_SHA_A"
        sc_record_line class M
        sc_record_line a_class M
        sc_record_line step 50000
        sc_record_line own 50000
        sc_record_line own_reproduced 48000
        sc_record_line a 2000
        sc_record_line outcome ok
        sc_record_line failures -
        sc_record_line pair_identity k1
    } > "$_d/e-rep.tsv"
    sc_account_apply "$_d/rep0.tsv" "$_d/e-rep.tsv" > "$_d/rep1.tsv"
    st_eq "a reproduced own is carried in the account" \
        "$(awk -F '\t' '$1 == "entry" { print $12 }' "$_d/rep1.tsv")" 48000
    st_eq "the reproduction delta is summed" "$(_st_sum "$_d/rep1.tsv" sum.reproduction_delta)" -2000
    st_eq "the totals add up after a reproduction" \
        "$(sc_bn sub "$(sc_bn sub "$(_st_sum "$_d/rep1.tsv" sum.step)" "$(_st_sum "$_d/rep1.tsv" sum.own)")" "$(_st_sum "$_d/rep1.tsv" sum.a)")" \
        "$(_st_sum "$_d/rep1.tsv" sum.reproduction_delta)"
    _st_entry_file h "$ST_SHA_D" 100 - - attribution-failure attribution k2
    sc_account_apply "$_d/acc10.tsv" "$_d/e-h.tsv" > "$_d/acc11.tsv"
    st_eq "an unattributed merge is counted" "$(_st_sum "$_d/acc11.tsv" count.unattributed)" 1
    st_eq "an unattributed merge keeps the totals incomplete" "$(_st_sum "$_d/acc11.tsv" complete)" no
    printf '%s\tattribution-failure\thttps://example.invalid/y\n' "$ST_SHA_D" > "$_d/resolutions-unattributed.tsv"
    sc_account_resolve "$_d/acc11.tsv" "$_d/resolutions-unattributed.tsv" > "$_d/acc12.tsv"
    st_eq "a resolution cannot clear a merge without attribution" "$(sc_account_outcome "$_d/acc12.tsv")" unresolved
    st_eq "the unattributed refusal is recorded" \
        "$(awk -F '\t' -v c="$ST_SHA_D" '$1 == "resolution_refused" && $2 == c { print $3 }' "$_d/acc12.tsv")" \
        attribution-failure
    st_eq "an unresolved failure keeps its reason" \
        "$(sc_account_summary "$_d/acc12.tsv" | awk -F '\t' '$1 == "unresolved" { print $4 }')" attribution
    # Identities that differ only in valgrind are two segments.
    sc_account_seed "$ST_SHA_D" "$ST_SHA_F" 100000000000 > "$_d/seg0.tsv"
    _st_entry_file s1 "$ST_SHA_A" 10 10 0 ok - "6.11|valgrind-3.22.0|as|p"
    _st_entry_file s2 "$ST_SHA_B" 10 10 0 ok - "6.11|valgrind-3.24.0|as|p"
    sc_account_apply "$_d/seg0.tsv" "$_d/e-s1.tsv" > "$_d/seg1.tsv"
    sc_account_apply "$_d/seg1.tsv" "$_d/e-s2.tsv" > "$_d/seg2.tsv"
    st_eq "identity segments use the whole pair identity" "$(_st_sum "$_d/seg2.tsv" segments)" 2
}

st_chain() {
    _d=$1
    _st_plan() {
        printf '%b' "$1" > "$_d/walk.tsv"
        sc_chain_plan "$_d/walk.tsv" | tr '\t\n' ' |'
    }
    _c="$ST_SHA_C\tyes\tself\tpresent\tno\n"
    st_eq "anchor" "$(_st_plan "$_c$ST_SHA_B\tno\tnone\tnone\tno\n")" "base anchor $ST_SHA_B|gap $ST_SHA_C|"
    st_eq "anchor with a gap" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpresent\tno\n$ST_SHA_B\tno\tnone\tnone\tno\n")" \
        "base anchor $ST_SHA_B|gap $ST_SHA_A|gap $ST_SHA_C|"
    st_eq "parent account" "$(_st_plan "$_c$ST_SHA_B\tyes\tcomplete\tpresent\tno\n")" "base account $ST_SHA_B|gap $ST_SHA_C|"
    st_eq "bridged gap" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpresent\tno\n$ST_SHA_B\tyes\tcomplete\tpresent\tno\n")" \
        "base account $ST_SHA_B|gap $ST_SHA_A|gap $ST_SHA_C|"
    st_eq "continuity gap" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tmissing\tno\n$ST_SHA_B\tyes\tcomplete\tpresent\tno\n")" \
        "outcome continuity-failure $ST_SHA_A has no ledger entry|"
    st_eq "pending predecessor" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpending\tno\n$ST_SHA_B\tyes\tcomplete\tpresent\tno\n")" \
        "outcome pending $ST_SHA_A ledger entry is pending|"
    st_eq "expired chain without a checkpoint" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpresent\tno\n$ST_SHA_B\tyes\tnone\tmissing\tno\n")" \
        "outcome continuity-failure $ST_SHA_B has no ledger entry|"
    st_eq "checkpoint recovery past retention" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpresent\tno\n$ST_SHA_B\tyes\tnone\tmissing\tyes\n")" \
        "base checkpoint $ST_SHA_B|gap $ST_SHA_A|gap $ST_SHA_C|"
    _zero="$ST_SHA_A\tyes\tnone\tzero-run\tno\n"
    st_eq "one zero-run ancestor is replayable" "$(_st_plan "$_c$_zero$ST_SHA_B\tyes\tcomplete\tpresent\tno\n")" \
        "base account $ST_SHA_B|backfill $ST_SHA_A|gap $ST_SHA_A|gap $ST_SHA_C|"
    st_eq "a checkpoint accounts for its own zero-run commit" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tzero-run\tyes\n")" \
        "base checkpoint $ST_SHA_A|gap $ST_SHA_C|"
    st_eq "two zero-run ancestors are refused" "$(_st_plan "$_c$_zero$ST_SHA_B\tyes\tnone\tzero-run\tno\n")" \
        "outcome continuity-failure $ST_SHA_A and $ST_SHA_B have no push runs|"
    st_eq "backfill needs a recorded base" "$(_st_plan "$_c$_zero$ST_SHA_B\tno\tnone\tnone\tno\n")" \
        "outcome continuity-failure $ST_SHA_A has no recorded account to extend|"
    st_eq "no base within the walk" "$(_st_plan "$_c$ST_SHA_A\tyes\tnone\tpresent\tno\n")" \
        "outcome continuity-failure no account, checkpoint or anchor within 2 commits|"
    _listed="$ST_SHA_A\tyes\tnone\tlisted\tno\n$ST_SHA_B\tyes\tnone\tlisted\tno\n"
    st_eq "listed merges are reconstructed in order" \
        "$(_st_plan "$_c$ST_SHA_D\tyes\tnone\tpresent\tno\n$_listed$ST_SHA_E\tyes\tcomplete\tpresent\tno\n")" \
        "base account $ST_SHA_E|listed $ST_SHA_B|listed $ST_SHA_A|gap $ST_SHA_D|gap $ST_SHA_C|"
    st_eq "a pending merge after listed ones stays pending" \
        "$(_st_plan "$_c$ST_SHA_D\tyes\tnone\tpending\tno\n$_listed$ST_SHA_E\tyes\tcomplete\tpresent\tno\n")" \
        "outcome pending $ST_SHA_D ledger entry is pending|"
}

# --- end-to-end orchestration ---------------------------------------------------
# sc_cmd_check and sc_cmd_ledger run for real in throwaway git repositories;
# only the GitHub API, artifact downloads and the expensive measurements are
# replaced. Both commands are Linux-only, so these run on Linux.

st_git() {
    git -c user.email=self-test@invalid -c user.name=self-test -c commit.gpgsign=false "$@"
}

# st_e2e_env  ->  the GitHub Actions environment the commands require.
st_e2e_env() {
    GITHUB_ACTIONS=true
    RUNNER_ENVIRONMENT=github-hosted
    GITHUB_REPOSITORY=$ST_REPO
    GITHUB_RUN_ATTEMPT=1
    GITHUB_STEP_SUMMARY=
    export GITHUB_ACTIONS RUNNER_ENVIRONMENT GITHUB_REPOSITORY GITHUB_RUN_ATTEMPT GITHUB_STEP_SUMMARY
}

# st_e2e_mocks API ART  ->  fixture readers for the API and artifacts. An
# endpoint staged as FILE.1, FILE.2, ... answers successive calls in turn, the
# last one repeating.
st_e2e_mocks() {
    ST_API=$1
    ST_ART=$2
    mkdir -p "$ST_API" "$ST_ART"
    sc_api() {
        _f="$ST_API/$(st_api_file "$1")"
        if [ -f "$_f.1" ]; then
            _n=$(($(cat "$_f.calls" 2>/dev/null || echo 0) + 1))
            echo "$_n" > "$_f.calls"
            while [ ! -f "$_f.$_n" ]; do _n=$((_n - 1)); done
            _f=$_f.$_n
        fi
        [ -f "$_f" ] || return 1
        sc_json_ok "$_f" || return 1
        cp "$_f" "$2"
    }
    sc_download_artifact() {
        [ -d "$ST_ART/id-$1" ] || return 1
        mkdir -p "$2"
        cp -R "$ST_ART/id-$1/." "$2/"
    }
}

st_api_put() {
    cat > "$ST_API/$(st_api_file "$1")"
}

# st_reference_api COMMIT RUN RECORD  ->  a push-to-main reference run.
st_reference_api() {
    printf '{"total_count": 1, "workflow_runs": [{"id": %s, "run_number": %s, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "%s", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "%s"}, "head_repository": {"full_name": "%s"}}]}\n' \
        "$2" "$2" "$1" "$ST_REPO" "$ST_REPO" |
        st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$1&per_page=50"
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t3", "completed_at": "t4", "runner_name": "r2"}]}\n' \
        "$SC_REFERENCE_JOB_NAME" "$SC_LEDGER_JOB_NAME" |
        st_api_put "repos/$ST_REPO/actions/runs/$2/jobs?filter=all&per_page=100"
    printf '{"artifacts": [{"id": %s1, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$2" "$SC_REFERENCE_ARTIFACT" "$2" |
        st_api_put "repos/$ST_REPO/actions/runs/$2/artifacts?name=$SC_REFERENCE_ARTIFACT&per_page=100"
    mkdir -p "$ST_ART/id-${2}1"
    cp "$3" "$ST_ART/id-${2}1/record.tsv"
}

st_tree() {
    git rev-parse "$1^{tree}"
}

# Exercise the real copied fallback tool and checkout/target restoration. Only
# the bootstrap compiler and measurement payload are tiny fixture programs.
st_fallback() {
    case "$(uname -s)" in Linux*) ;; *) return 0 ;; esac
    _sfb_dir=$1
    mkdir -p "$_sfb_dir/repo/scripts" "$_sfb_dir/bin" "$_sfb_dir/tmp" "$_sfb_dir/seed"
    cp "$SC_TOOL_DIR/self-compile.sh" "$SC_TOOL_DIR/lib-self-compile.sh" \
        "$SC_TOOL_DIR/self-compile-self-test.sh" "$_sfb_dir/repo/scripts/"
    # The seed is fetched from the newest permanent stage0 release at or before
    # the base: a newer non-ancestor, then two ancestors. Only the ancestors
    # are downloadable, so choosing the newest release over all fails.
    printf 'permanent stage0 fixture\n' > "$_sfb_dir/seed/typelisp-stage0-linux"
    sha256sum "$_sfb_dir/seed/typelisp-stage0-linux" | cut -d ' ' -f 1 |
        awk '{ print $1 "  typelisp-stage0-linux" }' > "$_sfb_dir/seed/SHA256SUMS"
    _sfb_assets='[{"name":"typelisp-stage0-linux","state":"uploaded","size":10},{"name":"typelisp-stage0-windows.exe","state":"uploaded","size":10},{"name":"SHA256SUMS","state":"uploaded","size":100}]'
    jq -n --argjson assets "$_sfb_assets" '
        [{tag_name:"stage0-20261019-120000-r101", target_commitish:"1111111111111111111111111111111111111111", published_at:"2026-10-19T12:00:00Z"},
         {tag_name:"stage0-20261018-120000-r100", target_commitish:"2222222222222222222222222222222222222222", published_at:"2026-10-18T12:00:00Z"},
         {tag_name:"stage0-20261017-120000-r99", target_commitish:"3333333333333333333333333333333333333333", published_at:"2026-10-17T12:00:00Z"}] |
        map(. + {draft:false, prerelease:false, assets:$assets})' > "$_sfb_dir/seed/releases.json"
    printf '{"base_commit":{"sha":"0000000000000000000000000000000000000000"},"status":"diverged"}\n' \
        > "$_sfb_dir/seed/compare-stage0-20261019-120000-r101.json"
    printf '{"base_commit":{"sha":"2222222222222222222222222222222222222222"},"status":"ahead"}\n' \
        > "$_sfb_dir/seed/compare-stage0-20261018-120000-r100.json"
    printf '{"base_commit":{"sha":"3333333333333333333333333333333333333333"},"status":"ahead"}\n' \
        > "$_sfb_dir/seed/compare-stage0-20261017-120000-r99.json"
    cat > "$_sfb_dir/bin/curl" <<'EOF'
#!/bin/sh
set -eu
output=
fmt=
url=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output=$2; shift ;;
        -w) fmt=$2; shift ;;
        -*) ;;
        https://*) url=$1 ;;
    esac
    shift
done
printf '%s\n' "$url" >> "$ST_SEED/calls"
case "$url" in
    */releases\?per_page=100\&page=1) file=$ST_SEED/releases.json ;;
    */compare/*)
        tag=${url##*/compare/}
        tag=${tag%%...*}
        file=$ST_SEED/compare-$tag.json
        ;;
    */releases/download/stage0-20261019-120000-r101/*) file= ;;
    */releases/download/*/SHA256SUMS) file=$ST_SEED/SHA256SUMS ;;
    */releases/download/*) file=$ST_SEED/typelisp-stage0-linux ;;
    *) file= ;;
esac
status=200
if [ -z "$file" ] || [ ! -f "$file" ]; then
    status=404
fi
[ -z "$fmt" ] || printf '%s' "$status"
[ "$status" = 200 ] || exit 22
cp "$file" "$output"
EOF
    chmod +x "$_sfb_dir/bin/curl"
    cat > "$_sfb_dir/repo/scripts/ci-verify.sh" <<'EOF'
#!/bin/sh
set -eu
[ -x "${TYPELISP_BIN:-}" ] || { echo "no executable seed: ${TYPELISP_BIN:-<unset>}" >&2; exit 19; }
printf '%s\n' "$TYPELISP_BIN" > "$RUNNER_TEMP/seed.txt"
[ "${ST_BOOTSTRAP_FAIL:-no}" != yes ] || exit 17
mkdir -p target/mock
printf '#!/bin/sh\necho typelisp %s built fixture\n' "$(git rev-parse HEAD)" > target/mock/compiler
chmod +x target/mock/compiler
echo target/mock/compiler > target/ci-verify-stage2.path
EOF
    cat > "$_sfb_dir/repo/scripts/measure-instruction-counts.sh" <<'EOF'
#!/bin/sh
set -eu
# env -i LC_ALL=C "$VALGRIND"
[ ! -f fail-measurement ] || exit 18
mkdir -p target/instruction-count-check/measure/logs
printf 'self_compile\tcompile_cli_opt1\t116000000000\n' > target/instruction-count-check/measure/summary.tsv
printf 'cmd: compiler compile src/main.tl -o target/instruction-count-check/measure/bin/self-compile.opt1.s\n' > target/instruction-count-check/measure/logs/self_compile-compile_cli_opt1-1.cachegrind.out
EOF
    chmod +x "$_sfb_dir/repo/scripts/measure-instruction-counts.sh"
    echo fixture > "$_sfb_dir/repo/scripts/lib-benchmark.sh"
    printf '#!/bin/sh\necho valgrind-fixture\n' > "$_sfb_dir/bin/valgrind"
    chmod +x "$_sfb_dir/bin/valgrind"
    (
        cd "$_sfb_dir/repo"
        git init -q
        st_git add -A
        st_git commit -qm base
        _sfb_base=$(git rev-parse HEAD)
        echo head > README
        st_git add README
        st_git commit -qm head
        _sfb_head=$(git rev-parse HEAD)
        ROOT=$PWD
        RUNNER_TEMP=$_sfb_dir/tmp
        PATH=$_sfb_dir/bin:$PATH
        ST_SEED=$_sfb_dir/seed
        TYPELISP_STAGE0_FETCH_ATTEMPTS=1
        TYPELISP_STAGE0_FETCH_RETRY_DELAY=0
        export RUNNER_TEMP PATH ST_SEED TYPELISP_STAGE0_FETCH_ATTEMPTS TYPELISP_STAGE0_FETCH_RETRY_DELAY
        mkdir target
        echo preserved > target/sentinel
        st_succeeds "copied fallback measures parent" sc_run_fallback "$_sfb_base" "$_sfb_head" target/records/parent.tsv parent-fallback
        st_eq "the base bootstrap is seeded with the newest stage0 ancestor" \
            "$(cat "$_sfb_dir/tmp/seed.txt")" "$PWD/target/stage0/typelisp"
        st_eq "the seed downloads the newest ancestor, not the newer release" \
            "$(grep -c 'download/stage0-20261018-120000-r100/typelisp-stage0-linux' "$_sfb_dir/seed/calls" | tr -d ' ')|$(grep -c 'download/stage0-20261019-120000-r101/' "$_sfb_dir/seed/calls" | tr -d ' ')" "1|0"
        st_eq "the seed never downloads the older ancestor or stage0-latest" \
            "$(grep -c 'download/stage0-20261017-120000-r99/' "$_sfb_dir/seed/calls" | tr -d ' ')|$(grep -c 'download/stage0-latest/' "$_sfb_dir/seed/calls" | tr -d ' ')" "0|0"
        st_eq "fallback parent provenance" "$(sc_record_get target/records/parent.tsv commit)" "$_sfb_base"
        st_succeeds "second copied fallback measures PR base" sc_run_fallback "$_sfb_base" "$_sfb_head" target/records/base.tsv base-fallback
        # A local synthetic merge commit is unknown to GitHub: passing its
        # pushed base parent as SEED_COMMIT seeds fetch-stage0.sh from that
        # parent while checking out, building and validating the synthetic commit.
        _sfb_synth=$(GIT_AUTHOR_NAME=self-compile GIT_AUTHOR_EMAIL=self-compile@invalid \
            GIT_COMMITTER_NAME=self-compile GIT_COMMITTER_EMAIL=self-compile@invalid \
            git commit-tree "$(git rev-parse "$_sfb_base^{tree}")" -p "$_sfb_base" -p "$_sfb_head" -m synthetic)
        : > "$_sfb_dir/seed/calls"
        st_succeeds "copied fallback seeds a synthetic merge from SEED_COMMIT and accepts absolute record paths" \
            sc_run_fallback "$_sfb_synth" "$_sfb_head" "$_sfb_dir/abs-synth.tsv" head-reproduction "$_sfb_base"
        st_eq "synthetic merge seeds from SEED_COMMIT, not the synthetic commit" \
            "$(grep -c "compare/stage0-20261018-120000-r100\.\.\.$_sfb_base" "$_sfb_dir/seed/calls" | tr -d ' ')|$(grep -c "$_sfb_synth" "$_sfb_dir/seed/calls" | tr -d ' ')" "1|0"
        st_eq "synthetic merge record measures the synthetic commit" \
            "$(sc_record_get "$_sfb_dir/abs-synth.tsv" commit)" "$_sfb_synth"
        st_fails "fallback rejects a malformed SEED_COMMIT" \
            env TYPELISP_SELF_COMPILE_ROOT="$PWD" \
            sh "$SC_TOOL_DIR/self-compile.sh" fallback "$_sfb_synth" "$_sfb_head" "$_sfb_dir/bad-seed.tsv" head-reproduction not-a-sha
        st_fails "fallback rejects an empty SEED_COMMIT" \
            env TYPELISP_SELF_COMPILE_ROOT="$PWD" \
            sh "$SC_TOOL_DIR/self-compile.sh" fallback "$_sfb_synth" "$_sfb_head" "$_sfb_dir/empty-seed.tsv" head-reproduction ""
        st_eq "fallback restores checkout" "$(git rev-parse HEAD)" "$_sfb_head"
        st_eq "fallback restores target" "$(cat target/sentinel)" preserved
        st_fails "bootstrap failure propagates" env ST_BOOTSTRAP_FAIL=yes TYPELISP_SELF_COMPILE_ROOT="$PWD" \
            sh "$SC_TOOL_DIR/self-compile.sh" fallback "$_sfb_base" "$_sfb_head" "$_sfb_dir/failure.tsv" parent-fallback
        st_eq "failed bootstrap restores checkout" "$(git rev-parse HEAD)" "$_sfb_head"
        st_eq "failed bootstrap restores target" "$(cat target/sentinel)" preserved
        : > fail-measurement
        st_fails "measurement failure propagates" sc_run_fallback "$_sfb_base" "$_sfb_head" target/records/failed.tsv base-fallback
        st_eq "failed measurement restores checkout" "$(git rev-parse HEAD)" "$_sfb_head"
        st_eq "failed measurement restores target" "$(cat target/sentinel)" preserved
        # Return counters explicitly because the fixture changes directory in
        # a subshell, while its diagnostics still name individual assertions.
        printf '%s %s\n' "$st_count" "$st_failures" > "$_sfb_dir/counts"
    )
    read -r st_count st_failures < "$_sfb_dir/counts"
}

# st_e2e_check_repo DIR [DECLARATION]  ->  B, H and the tested merge T.
st_e2e_check_repo() {
    mkdir -p "$1"
    (
        cd "$1"
        git init -q
        mkdir -p scripts perf/self-compile-declarations
        printf 'harness\n' > scripts/measure-instruction-counts.sh
        printf 'lib\n' > scripts/lib-benchmark.sh
        printf 'self_compile/compile_cli_opt1\t+9000\tmerged\n' > perf/self-compile-declarations/pr-7.tsv
        printf 'base\n' > README
        st_git add -A
        st_git commit -qm base
        git branch -q base-branch
        git checkout -q -b head
        printf 'head\n' > README
        if [ -n "${2:-}" ]; then
            printf '%s' "$2" > perf/self-compile-declarations/pr-42.tsv
        fi
        st_git add -A
        st_git commit -qm head
        git checkout -q --detach base-branch
        st_git merge -q --no-ff -m merge head
    )
}

# st_e2e_check NAME HEAD_IR BASE_SOURCE [DECLARATION [MODE]] -> `rc status own`
# BASE_SOURCE: reference (B's verified reference), fallback (no reference;
# the in-place measurement is replaced by a fixture record), or badstamp
# (a fallback record stamped with another commit). In in_progress mode the
# reference is still running. Queued and running modes exercise polling.
# MODE can exercise the cached or resume path.
st_e2e_check() {
    _sec_dir=$ST_E2E/check-$1
    st_e2e_check_repo "$_sec_dir/repo" "${4:-}"
    (
        cd "$_sec_dir/repo"
        st_e2e_env
        st_e2e_mocks "$_sec_dir/api" "$_sec_dir/art"
        _sec_t=$(git rev-parse HEAD)
        _sec_b=$(git rev-parse HEAD^1)
        _sec_h=$(git rev-parse HEAD^2)
        GITHUB_SHA=$_sec_t
        GITHUB_EVENT_NAME=pull_request
        GITHUB_RUN_ID=700
        GITHUB_WORKFLOW_REF="$ST_REPO/.github/workflows/ci.yml@refs/pull/42/merge"
        TYPELISP_SELF_COMPILE_PR_NUMBER=42
        TYPELISP_SELF_COMPILE_PR_HEAD=$_sec_h
        export GITHUB_SHA GITHUB_EVENT_NAME GITHUB_RUN_ID GITHUB_WORKFLOW_REF \
            TYPELISP_SELF_COMPILE_PR_NUMBER TYPELISP_SELF_COMPILE_PR_HEAD
        mkdir -p target/self-compile/measurement
        st_record target/self-compile/measurement/record.tsv commit="$_sec_t" tree="$(st_tree "$_sec_t")" \
            ir_count="$2" run.id=700 run.event=pull_request
        st_record "$_sec_dir/base.tsv" commit="$_sec_b" tree="$(st_tree "$_sec_b")" ir_count=116113939859 run.id=850
        case "$3" in
            reference | in_progress | queued | running) st_reference_api "$_sec_b" 850 "$_sec_dir/base.tsv" ;;
        esac
        case "$3" in
            fallback | queued)
                st_record "$_sec_dir/fallback.tsv" commit="$_sec_b" tree="$(st_tree "$_sec_b")" \
                    ir_count=116113939859 role=base-fallback run.id=700 run.event=pull_request
                ;;
            badstamp)
                st_record "$_sec_dir/fallback.tsv" commit="$_sec_b" tree="$(st_tree "$_sec_b")" \
                    ir_count=116113939859 role=base-fallback compiler_commit="$_sec_h" run.id=700 run.event=pull_request
                ;;
        esac
        printf '{"total_count": 0, "workflow_runs": []}\n' > "$_sec_dir/no-runs.json"
        case "$3" in
            reference) ;;
            in_progress | queued | running)
                _sec_job_endpoint="repos/$ST_REPO/actions/runs/850/jobs?filter=all&per_page=100"
                _sec_status=$3
                [ "$3" != running ] || _sec_status=in_progress
                st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 "$_sec_status" "" | st_api_put "$_sec_job_endpoint"
                ;;
            *)
                st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_sec_b&per_page=50" \
                    < "$_sec_dir/no-runs.json"
                ;;
        esac
        sc_run_fallback() {
            cp "$_sec_dir/fallback.tsv" "$3"
        }
        case "$3" in
            queued | running)
                SC_WAIT_SECONDS=60
                SC_POLL_SECONDS=3
                _sec_scenario=$3
                _sec_sleeps=0
                : > "$_sec_dir/sleeps"
                sleep() {
                    _sec_sleeps=$((_sec_sleeps + 1))
                    case "$_sec_scenario/$_sec_sleeps/$1" in
                        running/1/3) st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed success | st_api_put "$_sec_job_endpoint" ;;
                        *) sc_fail "unexpected reference sleep $_sec_scenario/$_sec_sleeps/$1" ;;
                    esac
                    printf '%s\n' "$1" >> "$_sec_dir/sleeps"
                }
                ;;
        esac
        _sec_rc=0
        _sec_out=target/self-compile/pr
        _sec_mode=${5:-full}
        if [ "$_sec_mode" != full ]; then
            (
                sleep() { sc_fail "cached check waited"; }
                sc_fetch_commit() { sc_fail "cached check fetched a commit"; }
                sc_run_fallback() { sc_fail "cached check attempted an in-place fallback"; }
                sc_cmd_check --cached-base-only
            ) > "$_sec_dir/cached.log" 2>&1 || _sec_rc=$?
        fi
        case "$_sec_mode" in
            full) (sc_cmd_check) > "$_sec_dir/check.log" 2>&1 || _sec_rc=$? ;;
            cached)
                if [ -f "$_sec_out/deferred.tsv" ]; then
                    [ ! -e "$_sec_out/result.tsv" ] || sc_fail "deferred check wrote a result"
                    printf '%s deferred %s' "$_sec_rc" "$(sc_record_get "$_sec_out/deferred.tsv" reference_status)"
                    return
                fi
                ;;
            resume | resume-invalid)
                [ "$_sec_rc" -eq 0 ] && [ -f "$_sec_out/result.tsv" ] || sc_fail "missing passing cached result"
                if [ "$_sec_mode" = resume-invalid ]; then
                    GITHUB_RUN_ATTEMPT=2
                fi
                (
                    sc_api() { sc_fail "completed check repeated an API request"; }
                    sc_run_fallback() { sc_fail "completed check attempted an in-place fallback"; }
                    sc_cmd_check
                ) > "$_sec_dir/check.log" 2>&1 || _sec_rc=$?
                ;;
            resume-deferred)
                [ "$_sec_rc" -eq 0 ] && [ ! -e "$_sec_out/result.tsv" ] &&
                    [ "$(sc_record_get "$_sec_out/deferred.tsv" reference_status)" = absent ] ||
                    sc_fail "missing deferred marker"
                (sc_cmd_check) > "$_sec_dir/check.log" 2>&1 || _sec_rc=$?
                [ ! -e "$_sec_out/deferred.tsv" ] || sc_fail "deferred marker survived full check"
                ;;
        esac
        printf '%s %s %s' "$_sec_rc" \
            "$(sc_record_get "$_sec_out/result.tsv" status 2>/dev/null || echo none)" \
            "$(sc_record_get "$_sec_out/result.tsv" own 2>/dev/null || echo none)"
    )
}

# st_e2e_ledger_repo DIR [empty-resolutions]  ->  p0 (no reference
# workflow), c0 (adds it), c1 (optionally adding an empty resolutions file).
st_e2e_ledger_repo() {
    mkdir -p "$1"
    (
        cd "$1"
        git init -q
        mkdir -p scripts
        printf 'harness\n' > scripts/measure-instruction-counts.sh
        printf 'lib\n' > scripts/lib-benchmark.sh
        printf 'p0\n' > README
        st_git add -A
        st_git commit -qm p0
        mkdir -p .github/workflows
        printf 'name: Self-Compile Reference\n' > .github/workflows/self-compile-reference.yml
        st_git add -A
        st_git commit -qm c0
        printf 'c1\n' > README
        if [ "${2:-}" = empty-resolutions ]; then
            mkdir -p perf
            : > perf/self-compile-ledger-resolutions.tsv
            st_git add -A
        fi
        st_git commit -qam c1
    )
}

# st_e2e_pr_api C PR HEAD RUN T_IR B_IR B [OVERRIDES]  ->  the merged PR of
# C and its CI; OVERRIDES (space-separated key=value) apply to its T and B.
st_e2e_pr_api() {
    printf '[{"number": %s, "merge_commit_sha": "%s", "merged_at": "2026-10-26T00:00:00Z", "base": {"ref": "main"}, "head": {"sha": "%s"}}]\n' \
        "$2" "$1" "$3" | st_api_put "repos/$ST_REPO/commits/$1/pulls"
    printf '{"workflow_runs": [{"id": %s, "run_number": %s, "run_attempt": 1, "event": "pull_request", "head_sha": "%s", "path": ".github/workflows/ci.yml", "status": "completed", "conclusion": "success", "repository": {"full_name": "%s"}}]}\n' \
        "$4" "$4" "$3" "$ST_REPO" |
        st_api_put "repos/$ST_REPO/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$3&per_page=50"
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}]}\n' \
        "$SC_CI_JOB_NAME" | st_api_put "repos/$ST_REPO/actions/runs/$4/jobs?filter=all&per_page=100"
    printf '{"artifacts": [{"id": %s3, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$4" "$SC_MEASUREMENT_ARTIFACT" "$4" |
        st_api_put "repos/$ST_REPO/actions/runs/$4/artifacts?name=$SC_MEASUREMENT_ARTIFACT&per_page=100"
    _sepa=$ST_ART/id-${4}3
    mkdir -p "$_sepa"
    # The tested merge is the landed tree (class S) on base B.
    # shellcheck disable=SC2086
    st_record "$_sepa/head.tsv" commit="$ST_SHA_D" tree="$(st_tree "$1")" ir_count="$5" run.id="$4" run.event=pull_request \
        ${8:-}
    # shellcheck disable=SC2086
    st_record "$_sepa/base.tsv" commit="$7" tree="$(st_tree "$7")" ir_count="$6" ${8:-}
    {
        sc_record_line schema "$SC_RESULT_SCHEMA"
        sc_record_line pr "$2"
        sc_record_line head "$3"
        sc_record_line merge "$ST_SHA_D"
        sc_record_line base "$7"
        sc_record_line own "$(sc_bn sub "$5" "$6")"
        sc_record_line declared_ppm none
        sc_record_line declaration_problems -
        sc_record_line status "$(sc_gate_decide "$_sepa/head.tsv" "$_sepa/base.tsv" none | awk -F '\t' '$1 == "status" { print $2 }')"
        sc_record_line run.repository "$ST_REPO"
        sc_record_line run.id "$4"
        sc_record_line run.attempt 1
        sc_record_line run.event pull_request
    } > "$_sepa/result.tsv"
}

# st_e2e_ledger NAME COMMIT RUN [SET]  ->  runs sc_cmd_ledger at COMMIT of a
# clone of SET's repository (default `ledger`) with SET's API and artifact
# fixtures, and prints `rc outcome complete account merges`.
st_e2e_ledger() {
    _sel_set=${4:-ledger}
    _sel_dir=$ST_E2E/$_sel_set-$1
    git clone -q "$ST_E2E/$_sel_set-repo" "$_sel_dir/repo"
    (
        cd "$_sel_dir/repo"
        git checkout -q --detach "$2"
        st_e2e_env
        ST_API=$ST_E2E/$_sel_set-api
        ST_ART=$ST_E2E/$_sel_set-art
        st_e2e_mocks "$ST_API" "$ST_ART"
        GITHUB_SHA=$2
        GITHUB_EVENT_NAME=push
        GITHUB_RUN_ID=$3
        GITHUB_WORKFLOW_REF="$ST_REPO/.github/workflows/self-compile-reference.yml@refs/heads/main"
        export GITHUB_SHA GITHUB_EVENT_NAME GITHUB_RUN_ID GITHUB_WORKFLOW_REF
        TYPELISP_SELF_COMPILE_TOOLS_READY=
        GITHUB_OUTPUT=$_sel_dir/outputs
        export TYPELISP_SELF_COMPILE_TOOLS_READY GITHUB_OUTPUT
        : > "$_sel_dir/events"
        # Waits are recorded, not slept.
        sleep() {
            echo "$1" >> "$_sel_dir/sleeps"
        }
        # This runner's identity is the fixture identity plus these knobs, and
        # the parent measured here is a fixture record.
        st_runner_record() {
            _strr_dest=$1
            shift
            st_record "$_strr_dest" "$@" \
                "info.kernel=${ST_RUNNER_KERNEL:-6.11.0-1018-azure}" \
                "key.valgrind=${ST_RUNNER_VALGRIND:-valgrind-3.22.0}"
        }
        sc_this_runner_record() {
            [ "$TYPELISP_SELF_COMPILE_TOOLS_READY" = true ] || return 1
            echo identity >> "$_sel_dir/events"
            st_runner_record "$1"
        }
        sc_run_fallback() {
            [ "$TYPELISP_SELF_COMPILE_TOOLS_READY" = true ] || return 1
            echo "$4" >> "$_sel_dir/events"
            printf '%s %s %s %s\n' "$1" "$2" "$4" "${5:-}" >> "$_sel_dir/fallback-args"
            # The real fallback prints its stage0 fetch and build log on stdout.
            echo "[stub] fallback build log for $1"
            if [ -n "${ST_FAIL_FALLBACK_COMMIT:-}" ] && [ "$1" = "$ST_FAIL_FALLBACK_COMMIT" ]; then
                return 1
            fi
            if [ "$4" = head-reproduction ] && [ "${ST_FAIL_HEAD_REPRO:-no}" = yes ]; then
                return 1
            fi
            _self_sha=${ST_FALLBACK_SHA:-7777777777777777777777777777777777777777777777777777777777777777}
            if [ "$4" = base-fallback ] && [ -n "${ST_FALLBACK_BASE_SHA:-}" ]; then
                _self_sha=$ST_FALLBACK_BASE_SHA
            fi
            _self_ir=116000000000
            if [ -f "${ST_FALLBACK_IR_DIR:-/nonexistent}/$1" ]; then
                _self_ir=$(cat "$ST_FALLBACK_IR_DIR/$1")
            elif [ "$4" = parent-fallback ] && [ -n "${ST_FALLBACK_PARENT_IR:-}" ]; then
                _self_ir=$ST_FALLBACK_PARENT_IR
            elif [ "$4" = head-reproduction ] && [ -n "${ST_FALLBACK_HEAD_IR:-}" ]; then
                _self_ir=$ST_FALLBACK_HEAD_IR
            elif [ "$4" = base-fallback ] && [ -n "${ST_FALLBACK_BASE_IR:-}" ]; then
                _self_ir=$ST_FALLBACK_BASE_IR
            fi
            st_runner_record "$3" commit="$1" tree="$(st_tree "$1")" ir_count="$_self_ir" role="$4" \
                run.id="$GITHUB_RUN_ID" run.attempt=1 compiler_sha256="$_self_sha"
        }
        sc_ledger_measure_pair_here() {
            [ "$TYPELISP_SELF_COMPILE_TOOLS_READY" = true ] || return 3
            echo pair >> "$_sel_dir/events"
            cp "$3/landed.tsv" "$3/landed-reference.tsv"
            if [ -f "$3/parent.tsv" ]; then
                cp "$3/parent.tsv" "$3/parent-reference.tsv"
            fi
            if [ "${ST_FAIL_PAIR_LANDED:-no}" = yes ]; then
                echo "measuring $1 on the ledger runner failed" > "$3/measurement-problem"
                return 3
            fi
            st_runner_record "$3/landed.tsv" commit="$1" tree="$(st_tree "$1")" ir_count="${ST_PAIR_LANDED_IR:-116000050000}"
            sc_run_fallback "$2" "$1" "$3/parent.tsv" parent-fallback ||
                { echo "measuring $2 on the ledger runner failed" > "$3/measurement-problem"; return 3; }
        }
        _sel_rc=0
        (sc_cmd_ledger_prepare) > "$_sel_dir/prepare.log" 2>&1 || _sel_rc=$?
        # Preparation must never probe identity or measure, even on a miss.
        [ ! -s "$_sel_dir/events" ] || exit 99
        GITHUB_RUN_ATTEMPT=${ST_COMPLETION_ATTEMPT:-1}
        if [ "$(sc_record_get target/self-compile/ledger-work/preparation.tsv needs_tools)" = yes ] &&
            [ "${ST_TOOLS_FAILURE:-no}" = no ]; then
            echo install >> "$_sel_dir/events"
            TYPELISP_SELF_COMPILE_TOOLS_READY=true
        fi
        (sc_cmd_ledger) > "$_sel_dir/ledger.log" 2>&1 || _sel_rc=$?
        _sel_o=target/self-compile/ledger/outcome.tsv
        printf '%s %s %s %s %s' "$_sel_rc" \
            "$(sc_record_get "$_sel_o" outcome 2>/dev/null || echo none)" \
            "$(sc_record_get "$_sel_o" complete 2>/dev/null || echo none)" \
            "$(sc_record_get "$_sel_o" account 2>/dev/null || echo none)" \
            "$(sc_record_get target/self-compile/ledger/summary.tsv merges 2>/dev/null || echo none)"
        # Publish this run's ledger as its artifact for the next merge.
        rm -rf -- "$ST_ART/id-${3}2"
        cp -R target/self-compile/ledger "$ST_ART/id-${3}2"
    )
}

# st_e2e_ledger_set SET REPO_OPTION C0_T_IR [PR_KERNEL]  ->  a fresh
# repository and fixtures for st_e2e_ledger: c0's PR measured its tested tree
# at C0_T_IR (M(c0) is 116000050000), c1's PR at 116000060300.
st_e2e_ledger_set() {
    st_e2e_ledger_repo "$ST_E2E/$1-repo" "$2"
    ST_API=$ST_E2E/$1-api
    ST_ART=$ST_E2E/$1-art
    mkdir -p "$ST_API" "$ST_ART"
    _sels_p0=$(git -C "$ST_E2E/$1-repo" rev-parse HEAD~2)
    _sels_c0=$(git -C "$ST_E2E/$1-repo" rev-parse HEAD~1)
    _sels_c1=$(git -C "$ST_E2E/$1-repo" rev-parse HEAD)
    ST_SET_C0=$_sels_c0
    ST_SET_C1=$_sels_c1
    (cd "$ST_E2E/$1-repo" &&
        st_record "$ST_E2E/$1-c0.tsv" commit="$_sels_c0" tree="$(st_tree "$_sels_c0")" ir_count=116000050000 run.id=900 &&
        st_record "$ST_E2E/$1-c1.tsv" commit="$_sels_c1" tree="$(st_tree "$_sels_c1")" ir_count=116000060000 run.id=901 &&
        st_reference_api "$_sels_c0" 900 "$ST_E2E/$1-c0.tsv" &&
        st_reference_api "$_sels_c1" 901 "$ST_E2E/$1-c1.tsv" &&
        st_e2e_pr_api "$_sels_c0" 50 "$ST_SHA_E" 7050 "$3" 116000000000 "$_sels_p0" "${4:-}" &&
        st_e2e_pr_api "$_sels_c1" 51 "$ST_SHA_F" 7051 116000060300 116000050000 "$_sels_c0")
    printf '{"total_count": 0, "workflow_runs": []}\n' |
        st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_sels_p0&per_page=50"
    for _sels_run in 900 901; do
        printf '{"artifacts": [{"id": %s2, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$_sels_run" "$SC_LEDGER_ARTIFACT" "$_sels_run" |
            st_api_put "repos/$ST_REPO/actions/runs/$_sels_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done
}

# st_closed_prs PAGE PER_PAGE [PR...]  ->  that page of closed PRs into main,
# newest-updated first; each PR is `number:merge_commit:head[:merged[:base]]`
# (merged `yes` by default, base `main`), last updated now.
st_closed_prs() {
    _scp_page=$1
    _scp_per=$2
    shift 2
    _scp_now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    for _scp_pr in "$@"; do
        printf '%s\n' "$_scp_pr"
    done | jq -R -s -c --arg now "$_scp_now" '
        split("\n") | map(select(length > 0) | split(":")
            | {number: (.[0] | tonumber), merge_commit_sha: .[1], head: {sha: .[2]},
               merged_at: (if (.[3] // "yes") == "yes" then "2026-10-26T00:00:00Z" else null end),
               base: {ref: (.[4] // "main")}, updated_at: $now})' |
        st_api_put "repos/$ST_REPO/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=$_scp_per&page=$_scp_page"
}

# GitHub lost the commit-to-PR association of a merge (#7851, c418b1041): the
# ledger finds the PR by its recorded merge commit, and a later ledger run
# re-attributes an entry whose PR was not found then.
st_e2e_lost_association() {
    # 1793664000 is 2026-11-03T00:00:00Z.
    printf '[{"updated_at": "2026-11-04T10:00:00Z"}, {"updated_at": "2026-11-03T00:00:01Z"}]\n' > "$ST_E2E/page-recent.json"
    printf '[{"updated_at": "2026-11-04T10:00:00Z"}, {"updated_at": "2026-11-02T23:59:59Z"}]\n' > "$ST_E2E/page-older.json"
    st_fails "a full page of PRs updated since the bound continues" sc_pr_page_ends "$ST_E2E/page-recent.json" 2 1793664000
    st_succeeds "a page reaching a PR updated before the bound ends" sc_pr_page_ends "$ST_E2E/page-older.json" 2 1793664000
    st_succeeds "a short page ends" sc_pr_page_ends "$ST_E2E/page-recent.json" 3 1793664000

    st_e2e_ledger_set lost - 116000050100
    ST_API=$ST_E2E/lost-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_closed_prs 1 100 "52:$ST_SET_C0:$ST_SHA_F:no" "53:$ST_SET_C0:$ST_SHA_F:yes:release" \
        "50:$ST_SET_C0:$ST_SHA_E" "49:$ST_SHA_A:$ST_SHA_B"
    st_eq "e2e ledger finds a PR whose association is lost by its merge commit" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lost)" "0 ok yes clean 1"
    st_eq "the found PR is the merged one into main" \
        "$(sc_record_get "$ST_E2E/lost-c0/repo/target/self-compile/ledger/entry.tsv" pr)" 50

    st_e2e_ledger_set lost-two - 116000050100
    ST_API=$ST_E2E/lost-two-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_closed_prs 1 100 "50:$ST_SET_C0:$ST_SHA_E" "54:$ST_SET_C0:$ST_SHA_F"
    st_eq "e2e ledger refuses two merged PRs with one merge commit" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lost-two | cut -d' ' -f1-2)" "1 attribution-failure"

    st_e2e_ledger_set lost-far - 116000050100
    ST_API=$ST_E2E/lost-far-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_closed_prs 1 1 "48:$ST_SHA_A:$ST_SHA_B"
    st_closed_prs 2 1 "47:$ST_SHA_A:$ST_SHA_B"
    st_closed_prs 3 1 "50:$ST_SET_C0:$ST_SHA_E"
    st_closed_prs 4 1
    st_eq "e2e ledger bounds the closed-PR scan" \
        "$(SC_PR_SCAN_PAGES=2; SC_PR_SCAN_PER_PAGE=1; st_e2e_ledger c0 "$ST_SET_C0" 900 lost-far | cut -d' ' -f1-2)" \
        "1 attribution-failure"
    st_eq "a bounded scan names its bound" \
        "$(sc_record_get "$ST_E2E/lost-far-c0/repo/target/self-compile/ledger/entry.tsv" attribution_problem | grep -c 'within 2 pages' | tr -d ' ')" 1
    st_eq "e2e ledger scans closed PRs page by page" \
        "$(SC_PR_SCAN_PAGES=4; SC_PR_SCAN_PER_PAGE=1; st_e2e_ledger c0b "$ST_SET_C0" 900 lost-far)" "0 ok yes clean 1"

    st_e2e_ledger_set lost-api - 116000050100
    ST_API=$ST_E2E/lost-api-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_eq "an API error in the closed-PR scan is an infrastructure failure" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lost-api | cut -d' ' -f1-2)" "1 infrastructure-failure"

    # Neither listing names c0's PR when its ledger runs; by c1's ledger the
    # closed-PR listing does, and c1's ledger repairs c0's entry.
    st_e2e_ledger_set reattr - 116000050100
    ST_API=$ST_E2E/reattr-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_closed_prs 1 100
    st_eq "e2e ledger without any PR for c0" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 reattr)" \
        "1 attribution-failure no unresolved 1"
    st_closed_prs 1 100 "50:$ST_SET_C0:$ST_SHA_E"
    st_eq "a later ledger re-attributes the earlier entry" "$(st_e2e_ledger c1 "$ST_SET_C1" 901 reattr)" "0 ok yes clean 2"
    _st_acc=$ST_E2E/reattr-c1/repo/target/self-compile/ledger/account.tsv
    st_eq "the re-attributed entry carries the PR's own" \
        "$(awk -F '\t' -v c="$ST_SET_C0" '$1 == "entry" && $2 == c { print $3, $5, $6, $7 }' "$_st_acc")" "S ok 50000 50100"
    st_eq "the re-attribution is logged" \
        "$(grep -c "repaired the ledger entry of $ST_SET_C0 by re-attributing its PR" "$ST_E2E/reattr-c1/ledger.log" | tr -d ' ')" 1

    # A PR measured in another identity would need a reproduction: the repair
    # step never measures, so the entry stays unattributed.
    st_e2e_ledger_set reattr-id - 116000050100 key.valgrind=valgrind-old
    ST_API=$ST_E2E/reattr-id-api
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$ST_SET_C0/pulls"
    st_closed_prs 1 100
    st_eq "e2e ledger without any PR for c0 (other identity)" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 reattr-id | cut -d' ' -f1-2)" "1 attribution-failure"
    st_closed_prs 1 100 "50:$ST_SET_C0:$ST_SHA_E"
    st_eq "re-attribution never reproduces a PR comparison" \
        "$(st_e2e_ledger c1 "$ST_SET_C1" 901 reattr-id)" "1 ok no unresolved 2"
    st_eq "the refused re-attribution says why" \
        "$(grep -c "cannot re-attribute $ST_SET_C0: its PR's measurement identity differs" "$ST_E2E/reattr-id-c1/ledger.log" | tr -d ' ')" 1
}

# GitHub's jobs listing can lag this run's just-completed measurement job
# (#9620): the ledger re-lists it for a bounded time before judging it.
st_e2e_settle() {
    _ses_jobs="repos/$ST_REPO/actions/runs/900/jobs?filter=all&per_page=100"
    # st_e2e_settle_case NAME [STATUS:CONCLUSION...]  ->  c0's ledger result
    # when its run's listings report those states in turn.
    st_e2e_settle_case() {
        st_e2e_ledger_set "settle-$1" - 116000050100
        ST_API=$ST_E2E/settle-$1-api
        _sesc_name=$1
        shift
        _sesc_n=0
        for _sesc_state in "$@"; do
            _sesc_n=$((_sesc_n + 1))
            printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "%s", "conclusion": %s, "started_at": "t1", "completed_at": "t2", "runner_name": "r"}]}\n' \
                "$SC_REFERENCE_JOB_NAME" "${_sesc_state%%:*}" \
                "$( [ -n "${_sesc_state#*:}" ] && printf '"%s"' "${_sesc_state#*:}" || printf null)" |
                st_api_put "$_ses_jobs.$_sesc_n"
        done
        st_e2e_ledger c0 "$ST_SET_C0" 900 "settle-$_sesc_name"
    }
    _ses_problem() {
        sc_record_get "$ST_E2E/settle-$1-c0/repo/target/self-compile/ledger/outcome.tsv" detail
    }
    _ses_sleeps() {
        cat "$ST_E2E/settle-$1-c0/sleeps" 2>/dev/null | tr '\n' ' '
    }
    st_eq "a stale listing of this run's measurement job settles" \
        "$(st_e2e_settle_case stale in_progress: completed: completed:success)" "0 ok yes clean 1"
    st_eq "the stale listing was re-listed at the poll interval" "$(_ses_sleeps stale)" "60 60 "
    st_eq "a listed failure of this run's measurement job is a provenance failure at once" \
        "$(st_e2e_settle_case failed completed:failure | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "a listed failure is not re-listed" "$(_ses_sleeps failed)" ""
    st_eq "the provenance failure names the listed state" "$(_ses_problem failed)" \
        "this run's '$SC_REFERENCE_JOB_NAME' job did not succeed (last listed after 0s: status completed, conclusion failure)"
    st_eq "a listing that never completes is a provenance failure" \
        "$(st_e2e_settle_case never in_progress: | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "the unsettled listing is bounded" "$(_ses_sleeps never)" "60 60 "
    st_eq "the timeout names the last listed state" "$(_ses_problem never)" \
        "this run's '$SC_REFERENCE_JOB_NAME' job did not succeed (last listed after 120s: status in_progress, conclusion none)"
    # Any accepted interval keeps the 120 s bound: waits are capped to the time
    # left, and a zero interval waits one second rather than spinning.
    st_eq "a poll interval that does not divide the bound times out" \
        "$(SC_POLL_SECONDS=100; st_e2e_settle_case slow in_progress: | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "its last wait is capped to the time left" "$(_ses_sleeps slow)" "100 20 "
    st_eq "a zero poll interval times out" \
        "$(SC_POLL_SECONDS=0; st_e2e_settle_case zero in_progress: | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "a zero poll interval waits one second at a time, up to the bound" \
        "$(awk '{ n++; s += $1 } END { print n, s }' "$ST_E2E/settle-zero-c0/sleeps")" "120 120"
    st_eq "the zero-interval timeout names the bound" "$(_ses_problem zero)" \
        "this run's '$SC_REFERENCE_JOB_NAME' job did not succeed (last listed after 120s: status in_progress, conclusion none)"
    # Intervals with leading zeros are read as decimal, as sleep reads them.
    st_eq "a zero-padded interval is decimal" "$(sc_decimal 060)" 60
    st_eq "a zero-padded interval need not be octal" "$(sc_decimal 08)" 8
    st_eq "an all-zero interval is zero" "$(sc_decimal 000)" 0
    st_eq "an interval of 060 keeps the bound" \
        "$(SC_POLL_SECONDS=$(sc_decimal 060); st_e2e_settle_case pad60 in_progress: | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "an interval of 060 waits 60 s twice" "$(_ses_sleeps pad60)" "60 60 "
    st_eq "an interval of 08 keeps the bound" \
        "$(SC_POLL_SECONDS=$(sc_decimal 08); st_e2e_settle_case pad8 in_progress: | cut -d' ' -f1-2)" "1 provenance-failure"
    st_eq "an interval of 08 waits 8 s at a time, up to the bound" \
        "$(awk '{ n++; s += $1 } END { print n, s }' "$ST_E2E/settle-pad8-c0/sleeps")" "15 120"
    st_e2e_ledger_set settle-api - 116000050100
    ST_API=$ST_E2E/settle-api-api
    printf '<html>502</html>\n' | st_api_put "$_ses_jobs"
    st_eq "an API error listing this run's jobs is an infrastructure failure" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 settle-api | cut -d' ' -f1-2)" "1 infrastructure-failure"
}

# Synthetic merge reproduction (SEED_COMMIT + refs/pull/<PR>/head fallback)
# and comparability-failure repair on a subsequent merge.
st_e2e_repro_repair() {
    # Set up a 3-commit history p0 -> c0 -> c1 plus a PR head commit on p0
    # reachable only via refs/pull/50/head, whose merge with p0 produces a
    # tested tree distinct from c0's tree (class M).
    st_e2e_repro_setup() {
        _sers_set=$1
        st_e2e_ledger_set "$_sers_set" - 116000050100 key.valgrind=valgrind-old
        _sers_repo=$ST_E2E/$_sers_set-repo
        _sers_p0=$(git -C "$_sers_repo" rev-parse HEAD~2)
        _sers_c0=$(git -C "$_sers_repo" rev-parse HEAD~1)
        _sers_c1=$(git -C "$_sers_repo" rev-parse HEAD)
        (
            cd "$_sers_repo"
            git config uploadpack.allowAnySHA1InWant false
            git config uploadpack.allowReachableSHA1InWant false
            git checkout -q --detach "$_sers_p0"
            printf 'pr-head\n' > pr-change.txt
            st_git add pr-change.txt
            st_git commit -qm pr50-head
            _sers_h=$(git rev-parse HEAD)
            git update-ref refs/pull/50/head "$_sers_h"
            _sers_tt=$(git merge-tree --write-tree "$_sers_p0" "$_sers_h" | sed -n 1p)
            git checkout -q "$_sers_c1"
            printf '%s\n%s\n' "$_sers_h" "$_sers_tt" > "$ST_E2E/$_sers_set-pr.info"
            ST_API=$ST_E2E/$_sers_set-api
            ST_ART=$ST_E2E/$_sers_set-art
            st_e2e_pr_api "$_sers_c0" 50 "$_sers_h" 7050 116000050100 116000000000 "$_sers_p0" key.valgrind=valgrind-old
            # Override the tested head tree to the distinct class-M merge tree.
            st_record "$ST_ART/id-70503/head.tsv" commit="$ST_SHA_D" tree="$_sers_tt" ir_count=116000050100 \
                run.id=7050 run.event=pull_request key.valgrind=valgrind-old
        )
        ST_REPRO_P0=$_sers_p0
        ST_REPRO_C0=$_sers_c0
        ST_REPRO_C1=$_sers_c1
    }

    # 1. sc_ledger_reproduce fetches PR head via refs/pull/50/head and passes
    #    B (p0) as SEED_COMMIT for the synthetic merge commit.
    st_e2e_repro_setup repro-synth
    st_eq "e2e ledger reproduces a synthetic class-M merge via refs/pull/<PR>/head" \
        "$(ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c0 "$ST_REPRO_C0" 900 repro-synth)" "0 ok yes clean 1"
    st_eq "synthetic merge reproduction passes PR base as SEED_COMMIT" \
        "$(awk '$3 == "head-reproduction" { print $2, $4 }' "$ST_E2E/repro-synth-c0/fallback-args")" \
        "$ST_REPRO_C0 $ST_REPRO_P0"

    # 2. When c0 fails head-reproduction (leaving comparability-failure with
    #    rep-base.tsv uploaded and own=-), c1's ledger --prepare requests tools
    #    and c1's ledger repairs c0 reusing rep-base.tsv with HEAD=c1 and
    #    SEED_COMMIT=p0.
    st_e2e_repro_setup repro-repair
    st_eq "e2e ledger records comparability-failure when synthetic head reproduction fails" \
        "$(ST_FAIL_HEAD_REPRO=yes st_e2e_ledger c0 "$ST_REPRO_C0" 900 repro-repair)" \
        "1 comparability-failure no unresolved 1"
    st_eq "failed reproduction leaves rep-base.tsv in uploaded entry-inputs" \
        "$( [ -f "$ST_E2E/repro-repair-art/id-9002/entry-inputs/rep-base.tsv" ] && echo yes || echo no )" yes
    st_eq "later ledger repairs comparability-failure and clears the account" \
        "$(ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c1 "$ST_REPRO_C1" 901 repro-repair)" \
        "0 ok yes clean 2"
    st_eq "ledger --prepare sets needs-tools=yes for parent's repairable comparability-failure" \
        "$(cat "$ST_E2E/repro-repair-c1/outputs")" needs-tools=yes
    st_eq "repair reuses uploaded rep-base.tsv instead of re-measuring base-fallback" \
        "$(tr '\n' ' ' < "$ST_E2E/repro-repair-c1/events")" "install identity head-reproduction "
    st_eq "repair passes current HEAD and PR base SEED_COMMIT to head-reproduction" \
        "$(awk '$3 == "head-reproduction" { print $2, $4 }' "$ST_E2E/repro-repair-c1/fallback-args")" \
        "$ST_REPRO_C1 $ST_REPRO_P0"
    _serr_acc=$ST_E2E/repro-repair-c1/repo/target/self-compile/ledger/account.tsv
    st_eq "repaired entry preserves step and populates own and own_reproduced" \
        "$(awk -F '\t' -v c="$ST_REPRO_C0" '$1 == "entry" && $2 == c { print $3, $5, $6, $7, $12 }' "$_serr_acc")" \
        "M ok 50000 50100 50000"
    st_eq "repaired entry records reproduced provenance" \
        "$(sc_record_get "$ST_E2E/repro-repair-c1/repo/target/self-compile/ledger-work/repair/repair-$ST_REPRO_C0/reproduced/entry.tsv" reproduced)" \
        "ledger run 901 attempt 1"

    # 3. Without an uploaded rep-base.tsv, repair measures both base-fallback
    #    and head-reproduction.
    rm -f "$ST_E2E/repro-repair-art/id-9002/entry-inputs/rep-base.tsv"
    st_eq "repair without rep-base.tsv measures base and head" \
        "$(ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c1-nobase "$ST_REPRO_C1" 901 repro-repair)" \
        "0 ok yes clean 2"
    st_eq "repair without rep-base.tsv runs base-fallback then head-reproduction" \
        "$(tr '\n' ' ' < "$ST_E2E/repro-repair-c1-nobase/events")" "install identity base-fallback head-reproduction "

    # 4. Repair refuses when this runner's identity differs from uploaded landed.tsv
    #    (never overwriting landed.tsv/parent.tsv).
    st_eq "repair refuses when runner identity differs from uploaded landed.tsv" \
        "$(ST_RUNNER_VALGRIND=other-valgrind ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c1-badrunner "$ST_REPRO_C1" 901 repro-repair)" \
        "1 ok no unresolved 2"
    st_eq "refused repair logs runner identity mismatch" \
        "$(grep -c "cannot repair $ST_REPRO_C0: this runner's measurement identity differs" "$ST_E2E/repro-repair-c1-badrunner/ledger.log" | tr -d ' ')" 1

    # 5. When parent's ledger is pending during --prepare and completes with a
    #    repairable comparability-failure, --prepare requests tools conservatively
    #    so completion waits for parent's ledger and repairs the failure.
    st_e2e_repro_setup repro-pending
    st_eq "pending-parent test seeds c0 with comparability-failure" \
        "$(ST_FAIL_HEAD_REPRO=yes st_e2e_ledger c0 "$ST_REPRO_C0" 900 repro-pending)" \
        "1 comparability-failure no unresolved 1"
    ST_API=$ST_E2E/repro-pending-api
    _serp_jobs="repos/$ST_REPO/actions/runs/900/jobs?filter=all&per_page=100"
    _serp_pending=$(printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 1, "status": "in_progress", "conclusion": null, "started_at": "t3", "completed_at": null, "runner_name": "r2"}]}\n' \
        "$SC_REFERENCE_JOB_NAME" "$SC_LEDGER_JOB_NAME")
    _serp_done=$(printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t3", "completed_at": "t4", "runner_name": "r2"}]}\n' \
        "$SC_REFERENCE_JOB_NAME" "$SC_LEDGER_JOB_NAME")
    printf '%s\n' "$_serp_pending" | st_api_put "$_serp_jobs.1"
    printf '%s\n' "$_serp_pending" | st_api_put "$_serp_jobs.2"
    printf '%s\n' "$_serp_pending" | st_api_put "$_serp_jobs.3"
    printf '%s\n' "$_serp_done" | st_api_put "$_serp_jobs.4"
    st_eq "ledger repairs parent comparability-failure when parent ledger was pending at prepare" \
        "$(ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c1 "$ST_REPRO_C1" 901 repro-pending)" \
        "0 ok yes clean 2"
    st_eq "ledger --prepare sets needs-tools=yes when parent ledger is pending" \
        "$(cat "$ST_E2E/repro-pending-c1/outputs")" needs-tools=yes

    # 6. When parent's ledger artifact lacks a valid account.tsv (so completion
    #    walks back to a checkpoint carrying a comparability-failure), --prepare
    #    requests tools conservatively and completion repairs via the checkpoint.
    st_e2e_repro_setup repro-checkpoint
    st_eq "checkpoint test seeds c0 with comparability-failure" \
        "$(ST_FAIL_HEAD_REPRO=yes st_e2e_ledger c0 "$ST_REPRO_C0" 900 repro-checkpoint)" \
        "1 comparability-failure no unresolved 1"
    (
        cd "$ST_E2E/repro-checkpoint-repo"
        git checkout -q --detach "$ST_REPRO_C0"
        mkdir -p perf
        cp "$ST_E2E/repro-checkpoint-art/id-9002/account.tsv" "$SC_CHECKPOINT_FILE"
        st_git add "$SC_CHECKPOINT_FILE"
        st_git commit -qm c1-checkpoint
        _serc_c1=$(git rev-parse HEAD)
        printf '%s\n' "$_serc_c1" > "$ST_E2E/repro-checkpoint-c1.sha"
        ST_API=$ST_E2E/repro-checkpoint-api
        ST_ART=$ST_E2E/repro-checkpoint-art
        st_record "$ST_E2E/repro-checkpoint-c1.tsv" commit="$_serc_c1" tree="$(st_tree "$_serc_c1")" ir_count=116000060000 run.id=902
        st_reference_api "$_serc_c1" 902 "$ST_E2E/repro-checkpoint-c1.tsv"
        st_e2e_pr_api "$_serc_c1" 52 "$ST_SHA_F" 7052 116000060300 116000050000 "$ST_REPRO_C0"
    )
    _serc_c1=$(cat "$ST_E2E/repro-checkpoint-c1.sha")
    rm -f "$ST_E2E/repro-checkpoint-art/id-9002/account.tsv"
    st_eq "ledger repairs comparability-failure via checkpoint when parent lacks account.tsv" \
        "$(ST_FALLBACK_HEAD_IR=116000050000 st_e2e_ledger c1cp "$_serc_c1" 902 repro-checkpoint)" \
        "0 ok yes clean 2"
    st_eq "ledger --prepare sets needs-tools=yes when parent lacks account.tsv" \
        "$(cat "$ST_E2E/repro-checkpoint-c1cp/outputs")" needs-tools=yes

    # 7. When parent predates the reference workflow (anchor commit c0) and its
    #    reference is already available, --prepare keeps needs-tools=no.
    st_e2e_ledger_set repro-anchor - 116000050100
    _sera_p0=$(git -C "$ST_E2E/repro-anchor-repo" rev-parse HEAD~2)
    (
        cd "$ST_E2E/repro-anchor-repo"
        ST_API=$ST_E2E/repro-anchor-api
        ST_ART=$ST_E2E/repro-anchor-art
        st_record "$ST_E2E/repro-anchor-p0.tsv" commit="$_sera_p0" tree="$(st_tree "$_sera_p0")" ir_count=116000000000 run.id=899
        st_reference_api "$_sera_p0" 899 "$ST_E2E/repro-anchor-p0.tsv"
    )
    st_eq "anchor commit with parent reference succeeds without tools" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 repro-anchor)" "0 ok yes clean 1"
    st_eq "anchor commit keeps needs-tools=no when parent predates reference workflow" \
        "$(cat "$ST_E2E/repro-anchor-c0/outputs")" needs-tools=no
    st_eq "anchor commit installs and probes nothing when parent reference exists" \
        "$(cat "$ST_E2E/repro-anchor-c0/events")" ""

    # 8. Compound outcome comparability-failure+numerical-failure (landed-gate-window
    #    exceeded AND PR reproduction failed) is detected by --prepare and repaired
    #    on the next merge, leaving numerical-failure with complete quantities.
    st_e2e_repro_setup repro-compound
    _serm_h=$(sed -n 1p "$ST_E2E/repro-compound-pr.info")
    _serm_tt=$(sed -n 2p "$ST_E2E/repro-compound-pr.info")
    (
        cd "$ST_E2E/repro-compound-repo"
        ST_API=$ST_E2E/repro-compound-api
        ST_ART=$ST_E2E/repro-compound-art
        st_record "$ST_E2E/repro-compound-c0.tsv" commit="$ST_REPRO_C0" tree="$(st_tree "$ST_REPRO_C0")" ir_count=116700000000 run.id=900
        st_record "$ST_E2E/repro-compound-c1.tsv" commit="$ST_REPRO_C1" tree="$(st_tree "$ST_REPRO_C1")" ir_count=116710000000 run.id=901
        st_reference_api "$ST_REPRO_C0" 900 "$ST_E2E/repro-compound-c0.tsv"
        st_reference_api "$ST_REPRO_C1" 901 "$ST_E2E/repro-compound-c1.tsv"
        st_e2e_pr_api "$ST_REPRO_C0" 50 "$_serm_h" 7050 116700000100 116000000000 "$ST_REPRO_P0" key.valgrind=valgrind-old
        st_record "$ST_ART/id-70503/head.tsv" commit="$ST_SHA_D" tree="$_serm_tt" ir_count=116700000100 \
            run.id=7050 run.event=pull_request key.valgrind=valgrind-old
        st_e2e_pr_api "$ST_REPRO_C1" 51 "$ST_SHA_F" 7051 116710000300 116700000000 "$ST_REPRO_C0"
    )
    st_eq "e2e ledger records comparability-failure+numerical-failure when gate window and reproduction both fail" \
        "$(ST_FAIL_HEAD_REPRO=yes st_e2e_ledger c0 "$ST_REPRO_C0" 900 repro-compound)" \
        "1 comparability-failure+numerical-failure no unresolved 1"
    st_eq "later ledger repairs compound comparability-failure+numerical-failure into complete numerical-failure" \
        "$(ST_FALLBACK_HEAD_IR=116700000000 st_e2e_ledger c1 "$ST_REPRO_C1" 901 repro-compound)" \
        "1 ok yes unresolved 2"
    st_eq "ledger --prepare sets needs-tools=yes for compound comparability-failure+numerical-failure" \
        "$(cat "$ST_E2E/repro-compound-c1/outputs")" needs-tools=yes
    st_eq "compound repair reuses uploaded rep-base.tsv" \
        "$(tr '\n' ' ' < "$ST_E2E/repro-compound-c1/events")" "install identity head-reproduction "
    _serm_acc=$ST_E2E/repro-compound-c1/repo/target/self-compile/ledger/account.tsv
    st_eq "repaired compound entry preserves step, populates own, and clears comparability-failure" \
        "$(awk -F '\t' -v c="$ST_REPRO_C0" '$1 == "entry" && $2 == c { print $3, $5, $6, $7, $12 }' "$_serm_acc")" \
        "M numerical-failure 700000000 700000100 700000000"
}

# Unbuildable-base first-parent ancestor fallback: PR check (pass, regression,
# api-error fail-closed, walk-bound exhaustion) and ledger + cumulative account
# telescoping across an unbuildable parent P to P^1 = A, followed by c2
# resuming normal 1-step accounting.
st_e2e_unbuildable_base() {
    _seub_dir=$ST_E2E/unbuildable
    mkdir -p "$_seub_dir/repo" "$_seub_dir/api" "$_seub_dir/art"
    (
        cd "$_seub_dir/repo"
        git init -q
        mkdir -p scripts .github/workflows
        printf 'harness\n' > scripts/measure-instruction-counts.sh
        printf 'lib\n' > scripts/lib-benchmark.sh
        printf 'p0\n' > README
        st_git add -A
        st_git commit -qm p0
        printf 'name: Self-Compile Reference\n' > .github/workflows/self-compile-reference.yml
        st_git add -A
        st_git commit -qm c0
        printf 'bad1\n' > README
        st_git commit -qam bad1
        printf 'bad2\n' > README
        st_git commit -qam bad2
        printf 'bad3\n' > README
        st_git commit -qam bad3
    )
    _seub_p0=$(git -C "$_seub_dir/repo" rev-parse HEAD~4)
    _seub_c0=$(git -C "$_seub_dir/repo" rev-parse HEAD~3)
    _seub_bad1=$(git -C "$_seub_dir/repo" rev-parse HEAD~2)
    _seub_bad2=$(git -C "$_seub_dir/repo" rev-parse HEAD~1)
    _seub_bad3=$(git -C "$_seub_dir/repo" rev-parse HEAD)

    # Helper to run sc_cmd_check against an unbuildable base in an isolated clone.
    _seub_run_check() {
        _surc_name=$1; _surc_base=$2; _surc_ir=$3; _surc_mode=$4; _surc_limit=${5:-5}
        _surc_d=$_seub_dir/check-$_surc_name
        git clone -q "$_seub_dir/repo" "$_surc_d/repo"
        (
            cd "$_surc_d/repo"
            git checkout -q --detach "$_surc_base"
            git checkout -q -b pr
            printf 'fix %s\n' "$_surc_name" > README
            st_git commit -qam pr
            _surc_h=$(git rev-parse HEAD)
            git checkout -q --detach "$_surc_base"
            st_git merge -q --no-ff --no-edit "$_surc_h"
            _surc_t=$(git rev-parse HEAD)
            st_e2e_env
            ST_API=$_surc_d/api
            ST_ART=$_surc_d/art
            mkdir -p "$ST_API" "$ST_ART" target/self-compile/measurement
            st_e2e_mocks "$ST_API" "$ST_ART"
            GITHUB_SHA=$_surc_t
            TYPELISP_SELF_COMPILE_PR_NUMBER=88
            TYPELISP_SELF_COMPILE_PR_HEAD=$_surc_h
            SC_UNBUILDABLE_BASE_WALK_LIMIT=$_surc_limit
            export GITHUB_SHA TYPELISP_SELF_COMPILE_PR_NUMBER TYPELISP_SELF_COMPILE_PR_HEAD SC_UNBUILDABLE_BASE_WALK_LIMIT
            st_record target/self-compile/measurement/record.tsv commit="$_surc_t" tree="$(st_tree "$_surc_t")" \
                ir_count="$_surc_ir" run.id=788 run.event=pull_request
            # c0 has a verified hosted reference; bad1 has a failed reference job (or identity-incompatible valid reference); bad2/bad3 have absent references.
            st_record "$_surc_d/c0.tsv" commit="$_seub_c0" tree="$(st_tree "$_seub_c0")" ir_count=116000050000 run.id=900
            st_reference_api "$_seub_c0" 900 "$_surc_d/c0.tsv"
            if [ "$_surc_mode" = bad1-identity-mismatch ] || [ "$_surc_mode" = bad1-identity-mismatch-fb-ok ]; then
                st_record "$_surc_d/bad1.tsv" commit="$_seub_bad1" tree="$(st_tree "$_seub_bad1")" ir_count=116000050000 run.id=910 key.valgrind=valgrind-old
                st_reference_api "$_seub_bad1" 910 "$_surc_d/bad1.tsv"
                printf '{"total_count": 0, "workflow_runs": []}\n' | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad2&per_page=50"
                printf '{"total_count": 0, "workflow_runs": []}\n' | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad3&per_page=50"
            elif [ "$_surc_mode" != base-api-error ]; then
                st_runs_json 910 "$_seub_bad1" | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad1&per_page=50"
                st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed failure | st_api_put "repos/$ST_REPO/actions/runs/910/jobs?filter=all&per_page=100"
                printf '{"total_count": 0, "workflow_runs": []}\n' | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad2&per_page=50"
                printf '{"total_count": 0, "workflow_runs": []}\n' | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad3&per_page=50"
            fi
            : > "$_surc_d/fallbacks"
            sc_run_fallback() {
                printf '%s\n' "$1" >> "$_surc_d/fallbacks"
                if [ "$_surc_mode" = bad1-identity-mismatch-fb-ok ] && [ "$1" = "$_seub_bad1" ]; then
                    st_record "$3" commit="$1" tree="$(st_tree "$1")" ir_count=116000050000 role="$4" run.id=788 run.event=pull_request
                    return 0
                fi
                return 1
            }
            _surc_rc=0
            (sc_cmd_check) > "$_surc_d/check.log" 2>&1 || _surc_rc=$?
            printf '%s %s %s %s %s' "$_surc_rc" \
                "$(sc_record_get target/self-compile/pr/result.tsv status 2>/dev/null || echo none)" \
                "$(sc_record_get target/self-compile/pr/result.tsv base 2>/dev/null || echo none)" \
                "$(sc_record_get target/self-compile/pr/result.tsv merge_base 2>/dev/null || echo none)" \
                "$(wc -l < "$_surc_d/fallbacks" | tr -d ' ')"
        )
    }

    st_eq "pr check walks past unbuildable base bad1 to valid ancestor c0" \
        "$(_seub_run_check ok "$_seub_bad1" 116000051000 normal)" "0 ok $_seub_c0 $_seub_bad1 1"
    st_eq "pr check catches regression against effective ancestor c0" \
        "$(_seub_run_check reg "$_seub_bad1" 116600000000 normal)" "1 REGRESSION $_seub_c0 $_seub_bad1 1"
    st_eq "pr check fails closed on base api-error without fallback or walk" \
        "$(_seub_run_check apierr "$_seub_bad1" 116000051000 base-api-error)" "1 none none none 0"
    st_eq "pr check fails closed when ancestor walk bound is exhausted" \
        "$(_seub_run_check bound "$_seub_bad3" 116000051000 normal 2)" "1 none none none 3"
    st_eq "pr check refuses to walk past identity-incompatible valid reference on bad1" \
        "$(_seub_run_check id-mismatch "$_seub_bad1" 116000051000 bad1-identity-mismatch)" "1 none none none 1"
    st_eq "pr check refuses to skip intermediate buildable ancestor bad1 with identity-incompatible reference" \
        "$(_seub_run_check id-mismatch-mid "$_seub_bad2" 116000051000 bad1-identity-mismatch)" "1 none none none 2"
    st_eq "pr check uses intermediate buildable ancestor bad1 when fallback succeeds" \
        "$(_seub_run_check id-mismatch-mid-ok "$_seub_bad2" 116000051000 bad1-identity-mismatch-fb-ok)" "0 ok $_seub_bad1 $_seub_bad2 2"

    # Full ledger + cumulative account telescoping across unbuildable bad1:
    # p0 -> c0 (normal) -> bad1 (unbuildable, no reference, no ledger) -> c1 (repair) -> c2 (normal).
    _seub_lset=unbuildable-ledger
    git clone -q "$_seub_dir/repo" "$ST_E2E/$_seub_lset-repo"
    (
        cd "$ST_E2E/$_seub_lset-repo"
        git checkout -q --detach "$_seub_bad1"
        printf 'c1 repair\n' > README
        st_git commit -qam c1
        printf 'c2 normal\n' > README
        st_git commit -qam c2
    )
    _seub_c1=$(git -C "$ST_E2E/$_seub_lset-repo" rev-parse HEAD~1)
    _seub_c2=$(git -C "$ST_E2E/$_seub_lset-repo" rev-parse HEAD)
    ST_API=$ST_E2E/$_seub_lset-api
    ST_ART=$ST_E2E/$_seub_lset-art
    mkdir -p "$ST_API" "$ST_ART"
    (
        cd "$ST_E2E/$_seub_lset-repo"
        st_record "$ST_E2E/$_seub_lset-c0.tsv" commit="$_seub_c0" tree="$(st_tree "$_seub_c0")" ir_count=116000050000 run.id=900
        st_record "$ST_E2E/$_seub_lset-c1.tsv" commit="$_seub_c1" tree="$(st_tree "$_seub_c1")" ir_count=116000060000 run.id=901
        st_record "$ST_E2E/$_seub_lset-c2.tsv" commit="$_seub_c2" tree="$(st_tree "$_seub_c2")" ir_count=116000065000 run.id=902
        st_reference_api "$_seub_c0" 900 "$ST_E2E/$_seub_lset-c0.tsv"
        st_reference_api "$_seub_c1" 901 "$ST_E2E/$_seub_lset-c1.tsv"
        st_reference_api "$_seub_c2" 902 "$ST_E2E/$_seub_lset-c2.tsv"
        # p0 has no reference (anchor parent); bad1's reference job failed and has no ledger.
        printf '{"total_count": 0, "workflow_runs": []}\n' | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_p0&per_page=50"
        st_runs_json 910 "$_seub_bad1" | st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_seub_bad1&per_page=50"
        st_jobs_json "$SC_REFERENCE_JOB_NAME" 1 completed failure | st_api_put "repos/$ST_REPO/actions/runs/910/jobs?filter=all&per_page=100"
        printf '{"artifacts": []}\n' | st_api_put "repos/$ST_REPO/actions/runs/910/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
        # PR records: c0 tested on p0, c1 tested on effective base c0 (with merge_base bad1), c2 tested on c1.
        st_e2e_pr_api "$_seub_c0" 50 "$ST_SHA_E" 7050 116000050100 116000000000 "$_seub_p0"
        st_e2e_pr_api "$_seub_c1" 51 "$ST_SHA_F" 7051 116000060200 116000050000 "$_seub_c0"
        sc_record_line merge_base "$_seub_bad1" >> "$ST_ART/id-70513/result.tsv"
        st_e2e_pr_api "$_seub_c2" 52 "$ST_SHA_A" 7052 116000065100 116000060000 "$_seub_c1"
    )
    for _seub_run in 900 901 902; do
        printf '{"artifacts": [{"id": %s2, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$_seub_run" "$SC_LEDGER_ARTIFACT" "$_seub_run" |
            st_api_put "repos/$ST_REPO/actions/runs/$_seub_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done

    st_eq "unbuildable ledger seeds c0 cleanly" "$(st_e2e_ledger c0 "$_seub_c0" 900 "$_seub_lset")" "0 ok yes clean 1"
    # Run c1 with sc_run_fallback failing on bad1.
    _seub_c1_res=$(
        ST_FAIL_FALLBACK_COMMIT=$_seub_bad1 st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_lset"
    )
    st_eq "ledger telescopes c1 across unbuildable bad1 to c0" "$_seub_c1_res" "0 ok yes clean 2"
    st_eq "c1 entry records git_parent bad1 and effective_parent c0" \
        "$(sc_record_get "$ST_E2E/$_seub_lset-c1/repo/target/self-compile/ledger/entry.tsv" git_parent)|$(sc_record_get "$ST_E2E/$_seub_lset-c1/repo/target/self-compile/ledger/entry.tsv" effective_parent)|$(sc_record_get "$ST_E2E/$_seub_lset-c1/repo/target/self-compile/ledger/entry.tsv" class)" \
        "$_seub_bad1|$_seub_c0|S"
    st_eq "c1 cumulative sum.step telescopes exactly to M(c1) - M(p0)" \
        "$(sc_record_get "$ST_E2E/$_seub_lset-c1/repo/target/self-compile/ledger/summary.tsv" sum.step)" 60000
    st_eq "c2 after c1 resumes normal 1-step accounting" \
        "$(st_e2e_ledger c2 "$_seub_c2" 902 "$_seub_lset")" "0 ok yes clean 3"
    st_eq "c2 needs no tools and sums M(c2) - M(p0)" \
        "$(cat "$ST_E2E/$_seub_lset-c2/outputs")|$(sc_record_get "$ST_E2E/$_seub_lset-c2/repo/target/self-compile/ledger/summary.tsv" sum.step)" \
        "needs-tools=no|65000"

    # Finding 3 (ledger): an identity-incompatible valid hosted reference on bad1
    # proves bad1 is buildable; when fallback fails on bad1, ledger MUST fail closed
    # with measurement-failure and MUST NOT walk past bad1 to c0.
    _seub_idset=unbuildable-ledger-idmismatch
    cp -R "$ST_E2E/$_seub_lset-repo" "$ST_E2E/$_seub_idset-repo"
    cp -R "$ST_E2E/$_seub_lset-api" "$ST_E2E/$_seub_idset-api"
    cp -R "$ST_E2E/$_seub_lset-art" "$ST_E2E/$_seub_idset-art"
    rm -rf -- "$ST_E2E/$_seub_idset-art/id-9012" "$ST_E2E/$_seub_idset-art/id-9022"
    ST_API=$ST_E2E/$_seub_idset-api
    ST_ART=$ST_E2E/$_seub_idset-art
    (
        cd "$ST_E2E/$_seub_idset-repo"
        st_record "$ST_E2E/$_seub_idset-bad1.tsv" commit="$_seub_bad1" tree="$(st_tree "$_seub_bad1")" ir_count=116000055000 run.id=910 key.valgrind=valgrind-old
        st_reference_api "$_seub_bad1" 910 "$ST_E2E/$_seub_idset-bad1.tsv"
    )
    st_eq "ledger refuses to walk past buildable parent with identity-incompatible reference" \
        "$(ST_FAIL_FALLBACK_COMMIT=$_seub_bad1 st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_idset" | cut -d' ' -f1-2)" \
        "1 measurement-failure"
    st_eq "refused walk records no effective_parent on c1" \
        "$(sc_record_get "$ST_E2E/$_seub_idset-c1/repo/target/self-compile/ledger/entry.tsv" effective_parent 2>/dev/null || echo none)" \
        none

    # Finding 1 (ledger else branch): when runner identity differs from landed.tsv
    # and re-measuring C fails, sc_ledger_pair_measure MUST NOT walk past P.
    _seub_pfail=unbuildable-ledger-pairfail
    cp -R "$ST_E2E/$_seub_lset-repo" "$ST_E2E/$_seub_pfail-repo"
    cp -R "$ST_E2E/$_seub_lset-api" "$ST_E2E/$_seub_pfail-api"
    cp -R "$ST_E2E/$_seub_lset-art" "$ST_E2E/$_seub_pfail-art"
    rm -rf -- "$ST_E2E/$_seub_pfail-art/id-9012" "$ST_E2E/$_seub_pfail-art/id-9022"
    st_eq "ledger else branch fails closed without walking when C re-measurement fails" \
        "$(ST_RUNNER_VALGRIND=other-valgrind ST_FAIL_PAIR_LANDED=yes st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_pfail" | cut -d' ' -f1-2)" \
        "1 measurement-failure"
    st_eq "failed C re-measurement attempts no parent fallback or ancestor walk" \
        "$(tr '\n' ' ' < "$ST_E2E/$_seub_pfail-c1/events")" "install identity pair "
    # Contrast: when C re-measurement SUCCEEDS on other-valgrind and P (bad1) fails fallback,
    # sc_ledger_pair_measure DOES walk to c0 and completes on other-valgrind.
    _seub_pok=unbuildable-ledger-pairok
    cp -R "$ST_E2E/$_seub_lset-repo" "$ST_E2E/$_seub_pok-repo"
    cp -R "$ST_E2E/$_seub_lset-api" "$ST_E2E/$_seub_pok-api"
    cp -R "$ST_E2E/$_seub_lset-art" "$ST_E2E/$_seub_pok-art"
    rm -rf -- "$ST_E2E/$_seub_pok-art/id-9012" "$ST_E2E/$_seub_pok-art/id-9022"
    st_eq "ledger else branch walks to c0 once C re-measures on this runner and P fails" \
        "$(ST_RUNNER_VALGRIND=other-valgrind ST_PAIR_LANDED_IR=116000060000 ST_FALLBACK_PARENT_IR=116000050000 ST_FALLBACK_BASE_IR=116000050000 ST_FAIL_FALLBACK_COMMIT=$_seub_bad1 st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_pok")" \
        "0 ok yes clean 2"
    st_eq "ledger else branch walk records effective_parent c0 and git_parent bad1" \
        "$(sc_record_get "$ST_E2E/$_seub_pok-c1/repo/target/self-compile/ledger/entry.tsv" git_parent)|$(sc_record_get "$ST_E2E/$_seub_pok-c1/repo/target/self-compile/ledger/entry.tsv" effective_parent)" \
        "$_seub_bad1|$_seub_c0"

    # Finding 2a (sc_ledger_reattribute): telescoped c1 (effective_parent=c0, git_parent=bad1)
    # initially lands with attribution missing; on c2, sc_ledger_reattribute honors verified
    # effective_parent and preserves git_parent/effective_parent.
    _seub_reat=unbuildable-reattrib
    cp -R "$ST_E2E/$_seub_lset-repo" "$ST_E2E/$_seub_reat-repo"
    cp -R "$ST_E2E/$_seub_lset-api" "$ST_E2E/$_seub_reat-api"
    cp -R "$ST_E2E/$_seub_lset-art" "$ST_E2E/$_seub_reat-art"
    rm -rf -- "$ST_E2E/$_seub_reat-art/id-9012" "$ST_E2E/$_seub_reat-art/id-9022"
    ST_API=$ST_E2E/$_seub_reat-api
    ST_ART=$ST_E2E/$_seub_reat-art
    printf '[]\n' | st_api_put "repos/$ST_REPO/commits/$_seub_c1/pulls"
    printf '[]\n' | st_api_put "repos/$ST_REPO/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=$SC_PR_SCAN_PER_PAGE&page=1"
    st_eq "telescoped c1 with missing PR records attribution-failure" \
        "$(ST_FAIL_FALLBACK_COMMIT=$_seub_bad1 st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_reat")" \
        "1 attribution-failure no unresolved 2"
    (
        cd "$ST_E2E/$_seub_reat-repo"
        st_e2e_pr_api "$_seub_c1" 51 "$ST_SHA_F" 7051 116000060200 116000050000 "$_seub_c0"
        sc_record_line merge_base "$_seub_bad1" >> "$ST_ART/id-70513/result.tsv"
    )
    st_eq "c2 reattributes telescoped c1 cleanly via verified effective_parent" \
        "$(st_e2e_ledger c2 "$_seub_c2" 902 "$_seub_reat")" \
        "0 ok yes clean 3"
    _seub_reat_e="$ST_E2E/$_seub_reat-c2/repo/target/self-compile/ledger-work/repair/repair-$_seub_c1/reattributed/entry.tsv"
    st_eq "reattributed telescoped c1 preserves parent, git_parent, effective_parent, step, and own" \
        "$(sc_record_get "$_seub_reat_e" parent)|$(sc_record_get "$_seub_reat_e" git_parent)|$(sc_record_get "$_seub_reat_e" effective_parent)|$(sc_record_get "$_seub_reat_e" step)|$(sc_record_get "$_seub_reat_e" own)" \
        "$_seub_c0|$_seub_bad1|$_seub_c0|10000|10200"

    # Finding 2b (sc_ledger_reproduce_repair): telescoped class-M c1 (effective_parent=c0,
    # git_parent=bad1, PR base=c0, PR merge_base=bad1, tree(T) != tree(c1) AND
    # merge-tree(bad1, H) != merge-tree(c0, H)) initially fails head-reproduction; on c2,
    # sc_ledger_reproduce_repair honors verified effective_parent and passes merge_base
    # (bad1) to sc_ledger_reproduce_head.
    _seub_repro=unbuildable-repro
    cp -R "$ST_E2E/$_seub_lset-repo" "$ST_E2E/$_seub_repro-repo"
    cp -R "$ST_E2E/$_seub_lset-api" "$ST_E2E/$_seub_repro-api"
    cp -R "$ST_E2E/$_seub_lset-art" "$ST_E2E/$_seub_repro-art"
    rm -rf -- "$ST_E2E/$_seub_repro-art/id-9012" "$ST_E2E/$_seub_repro-art/id-9022"
    ST_API=$ST_E2E/$_seub_repro-api
    ST_ART=$ST_E2E/$_seub_repro-art
    (
        cd "$ST_E2E/$_seub_repro-repo"
        git config uploadpack.allowAnySHA1InWant false
        git config uploadpack.allowReachableSHA1InWant false
        # Branch PR head H off c0 adding pr51.txt so merge-tree(bad1, H) carries
        # bad1's README + pr51.txt (distinct from both tree(c1) and merge-tree(c0, H)).
        git -c advice.detachedHead=false checkout -q --detach "$_seub_c0"
        printf 'pr51\n' > pr51.txt
        st_git add pr51.txt
        st_git commit -qm pr51-head
        _srp_h=$(git rev-parse HEAD)
        git update-ref refs/pull/51/head "$_srp_h"
        _srp_tt=$(git merge-tree --write-tree "$_seub_bad1" "$_srp_h" | sed -n 1p)
        git -c advice.detachedHead=false checkout -q --detach "$_seub_c2"
        st_e2e_pr_api "$_seub_c1" 51 "$_srp_h" 7051 116000060200 116000050000 "$_seub_c0" key.valgrind=valgrind-old
        sc_record_line merge_base "$_seub_bad1" >> "$ST_ART/id-70513/result.tsv"
        st_record "$ST_ART/id-70513/head.tsv" commit="$ST_SHA_D" tree="$_srp_tt" ir_count=116000060200 \
            run.id=7051 run.event=pull_request key.valgrind=valgrind-old
    )
    st_eq "telescoped class-M c1 records comparability-failure when head-reproduction fails" \
        "$(ST_FAIL_FALLBACK_COMMIT=$_seub_bad1 ST_FAIL_HEAD_REPRO=yes ST_FALLBACK_BASE_IR=116000050000 st_e2e_ledger c1 "$_seub_c1" 901 "$_seub_repro")" \
        "1 comparability-failure no unresolved 2"
    st_eq "c2 repairs telescoped class-M c1 using effective_parent and merge_base" \
        "$(ST_FALLBACK_HEAD_IR=116000060000 st_e2e_ledger c2 "$_seub_c2" 902 "$_seub_repro")" \
        "0 ok yes clean 3"
    st_eq "telescoped reproduce-repair passes merge_base (bad1) as SEED_COMMIT to head-reproduction" \
        "$(awk '$3 == "head-reproduction" { print $2, $4 }' "$ST_E2E/$_seub_repro-c2/fallback-args")" \
        "$_seub_c2 $_seub_bad1"
    _seub_repro_e="$ST_E2E/$_seub_repro-c2/repo/target/self-compile/ledger-work/repair/repair-$_seub_c1/reproduced/entry.tsv"
    st_eq "reproduced telescoped c1 preserves parent, git_parent, effective_parent, class, step, own, and own_reproduced" \
        "$(sc_record_get "$_seub_repro_e" parent)|$(sc_record_get "$_seub_repro_e" git_parent)|$(sc_record_get "$_seub_repro_e" effective_parent)|$(sc_record_get "$_seub_repro_e" class)|$(sc_record_get "$_seub_repro_e" step)|$(sc_record_get "$_seub_repro_e" own)|$(sc_record_get "$_seub_repro_e" own_reproduced)" \
        "$_seub_c0|$_seub_bad1|$_seub_c0|M|10000|10200|10000"
}

st_e2e_dropped_push() {
    st_e2e_ledger_set dropped - 116000050100
    _sdp_here=$PWD
    cd "$ST_E2E/dropped-repo"
    for _sdp_n in 2 3; do
        printf 'c%s\n' "$_sdp_n" > README
        st_git commit -qam "c$_sdp_n"
        _sdp_c=$(git rev-parse HEAD)
        _sdp_p=$(git rev-parse HEAD^1)
        _sdp_run=$((900 + _sdp_n))
        _sdp_ir=$((116000050000 + 10000 * _sdp_n))
        st_record "$ST_E2E/dropped-c$_sdp_n.tsv" commit="$_sdp_c" tree="$(st_tree "$_sdp_c")" ir_count="$_sdp_ir" run.id="$_sdp_run"
        st_reference_api "$_sdp_c" "$_sdp_run" "$ST_E2E/dropped-c$_sdp_n.tsv"
        st_e2e_pr_api "$_sdp_c" "$((50 + _sdp_n))" "$(printf '%040d' "$_sdp_n")" "$((7050 + _sdp_n))" \
            "$((_sdp_ir + 100))" "$((_sdp_ir - 10000))" "$_sdp_p"
        printf '{"artifacts":[{"id":%s2,"name":"%s","expired":false,"workflow_run":{"id":%s}}]}\n' \
            "$_sdp_run" "$SC_LEDGER_ARTIFACT" "$_sdp_run" |
            st_api_put "repos/$ST_REPO/actions/runs/$_sdp_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done
    _sdp_h=$(git rev-parse HEAD^1)
    _sdp_next=$(git rev-parse HEAD)
    cd "$_sdp_here"
    _sdp_endpoint="repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main"
    _sdp_base="$ST_API/$(st_api_file "$_sdp_endpoint&head_sha=$ST_SET_C0&per_page=50")"
    _sdp_m="$ST_API/$(st_api_file "$_sdp_endpoint&head_sha=$ST_SET_C1&per_page=50")"
    _sdp_zero='{"total_count":0,"workflow_runs":[]}'
    cp "$_sdp_base" "$_sdp_base.present"
    cp "$_sdp_m" "$_sdp_m.present"
    printf '%s\n' "$_sdp_zero" > "$_sdp_m"

    _sdp_run_head() {
        SC_WAIT_SECONDS=1 ST_FALLBACK_PARENT_IR=116000060000 st_e2e_ledger "$1" "$_sdp_h" 902 dropped
    }
    _sdp_out() {
        printf '%s/dropped-%s/repo/target/self-compile/ledger' "$ST_E2E" "$1"
    }
    st_eq "dropped push starts from a recorded account" "$(st_e2e_ledger base "$ST_SET_C0" 900 dropped)" "0 ok yes clean 1"
    st_eq "zero-run commit is backfilled and charged before its child" "$(_sdp_run_head success)" "0 ok yes clean 3"
    _sdp_out_dir=$(_sdp_out success)
    st_eq "backfill order follows first parents" "$(awk -F '\t' '$1 == "entry" { print $2 }' "$_sdp_out_dir/account.tsv" | paste -sd ' ' -)" \
        "$ST_SET_C0 $ST_SET_C1 $_sdp_h"
    st_eq "the backfill uses the child's exact measured parent" \
        "$(sc_record_get "$_sdp_out_dir/backfill/entry.tsv" m_commit)|$(sc_record_get "$_sdp_out_dir/entry.tsv" m_parent)" \
        "116000060000|116000060000"
    st_eq "backfill telescopes and attributes every instruction" \
        "$(sc_record_get "$_sdp_out_dir/summary.tsv" sum.step)|$(sc_record_get "$_sdp_out_dir/summary.tsv" sum.own)|$(sc_record_get "$_sdp_out_dir/summary.tsv" sum.a)|$(sc_record_get "$_sdp_out_dir/summary.tsv" count.unattributed)" \
        "70000|70500|-500|0"
    st_eq "the next run carries the backfilled account once" "$(st_e2e_ledger next "$_sdp_next" 903 dropped)" "0 ok yes clean 4"

    printf '%s\n' "$_sdp_zero" > "$_sdp_base"
    st_eq "two consecutive dropped pushes fail closed" "$(_sdp_run_head two)" "1 continuity-failure no pending none"
    cp "$_sdp_base.present" "$_sdp_base"

    cp "$_sdp_m.present" "$_sdp_m"
    _sdp_jobs="$ST_API/$(st_api_file "repos/$ST_REPO/actions/runs/901/jobs?filter=all&per_page=100")"
    cp "$_sdp_jobs" "$_sdp_jobs.success"
    st_jobs_json "$SC_LEDGER_JOB_NAME" 1 completed failure > "$_sdp_jobs"
    printf '{"artifacts":[]}\n' | st_api_put "repos/$ST_REPO/actions/runs/901/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    st_eq "an existing failed run is not backfilled" "$(_sdp_run_head failed)" "1 continuity-failure no pending none"
    st_jobs_json "$SC_LEDGER_JOB_NAME" 1 in_progress "" > "$_sdp_jobs"
    st_eq "an existing in-progress run stays pending" "$(_sdp_run_head pending)" "0 pending no pending none"
    cp "$_sdp_jobs.success" "$_sdp_jobs"
    st_eq "an expired ledger artifact is not a dropped push" "$(_sdp_run_head expired)" "1 continuity-failure no pending none"

    printf '{"total_count":1,"workflow_runs":[]}\n' > "$_sdp_m"
    st_eq "inconsistent run evidence fails closed" "$(_sdp_run_head malformed)" "1 infrastructure-failure no pending none"
    rm "$_sdp_m"
    st_eq "an unavailable runs API fails closed" "$(_sdp_run_head api)" "1 infrastructure-failure no pending none"
    printf '%s\n' "$_sdp_zero" > "$_sdp_m"
    for _sdp_poll in 1 2 3; do cp "$_sdp_m" "$_sdp_m.$_sdp_poll"; done
    cp "$_sdp_m.present" "$_sdp_m.4"
    st_eq "a run appearing before publication blocks backfill" "$(_sdp_run_head late)" "1 continuity-failure no pending none"
    printf '<html>502</html>\n' > "$_sdp_m.4"
    rm "$_sdp_m.calls"
    st_eq "a publication-time API error blocks backfill" "$(_sdp_run_head late-api)" "1 infrastructure-failure no pending none"
    rm "$_sdp_m.1" "$_sdp_m.2" "$_sdp_m.3" "$_sdp_m.4" "$_sdp_m.calls"

    _sdp_pr="$ST_ART/id-70513"
    cp "$_sdp_pr/result.tsv" "$_sdp_pr/result.original"
    sed 's/^declared_ppm.*/declared_ppm\t9000/; s/^status.*/status\tdeclared-ok/' "$_sdp_pr/result.original" > "$_sdp_pr/result.tsv"
    st_eq "a declaration mismatch blocks backfill" "$(_sdp_run_head declaration)" "1 continuity-failure no pending none"
    st_eq "the original PR window is rechecked" \
        "$(sc_record_get "$(_sdp_out declaration)/outcome.tsv" chain | awk '/DECLARATION-MISMATCH/ { print "matched" }')" matched
    cp "$_sdp_pr/head.tsv" "$_sdp_pr/head.original"
    sed 's/^ir_count.*/ir_count\t116000100000/' "$_sdp_pr/head.original" > "$_sdp_pr/head.tsv"
    sed 's/^own.*/own\t50000/' "$_sdp_pr/result.original" > "$_sdp_pr/result.tsv"
    st_eq "the backfilled entry is held to the landed residual bound" "$(_sdp_run_head residual)" "1 continuity-failure no pending none"
    st_eq "the residual failure comes from the ordinary ledger entry" \
        "$(sc_record_get "$(_sdp_out residual)/outcome.tsv" chain | awk '/numerical-failure.*class-s/ { print "matched" }')" matched
    mv "$_sdp_pr/head.original" "$_sdp_pr/head.tsv"
    mv "$_sdp_pr/result.original" "$_sdp_pr/result.tsv"
    mv "$_sdp_pr/result.tsv" "$_sdp_pr/result.hold"
    st_eq "a missing PR artifact cannot be replaced by measurement alone" "$(_sdp_run_head no-pr)" "1 continuity-failure no pending none"
    mv "$_sdp_pr/result.hold" "$_sdp_pr/result.tsv"
    cp "$ST_ART/id-9022/entry-inputs/parent.tsv" "$ST_E2E/dropped-parent.tsv"
    sed -i 's/^ir_count.*/ir_count\t116000060001/' "$ST_ART/id-9022/entry-inputs/parent.tsv"
    st_eq "a mismatched shared boundary prevents replay" "$(st_e2e_ledger boundary "$_sdp_next" 903 dropped)" \
        "1 continuity-failure no pending none"
    rm "$ST_ART/id-9022/entry-inputs/parent.tsv"
    st_eq "a missing child record can be remeasured at the exact shared boundary" \
        "$(ST_FALLBACK_PARENT_IR=116000060000 st_e2e_ledger remeasure "$_sdp_next" 903 dropped)" "0 ok yes clean 4"
    st_eq "a remeasured boundary that disagrees fails closed" \
        "$(ST_FALLBACK_PARENT_IR=116000060001 st_e2e_ledger remeasure-off "$_sdp_next" 903 dropped)" \
        "1 continuity-failure no pending none"
    st_eq "the backfill reason carries no measurement log" \
        "$(sc_record_get "$(_sdp_out remeasure-off)/outcome.tsv" chain | awk '/\[stub\]/ { print "leaked" }')" ""
    cp "$ST_E2E/dropped-parent.tsv" "$ST_ART/id-9022/entry-inputs/parent.tsv"
    st_eq "an older gap reuses its child's run-bound input" "$(st_e2e_ledger older "$_sdp_next" 903 dropped)" "0 ok yes clean 4"
}

# The push runs of c1..c4 can no longer produce ledger entries: c1 and c4
# published references, c2 and c3 were never measured. The reviewed gap list
# lets later ledger runs rebuild their entries, measuring only c2 and c3, at
# most SC_LISTED_MEASURE_LIMIT per run.
st_e2e_listed_gap() {
    st_e2e_ledger_set listed - 116000050100
    _selg_here=$PWD
    cd "$ST_E2E/listed-repo"
    mkdir -p "$ST_E2E/listed-ir"
    for _selg_n in 2 3 4 5 6; do
        printf 'c%s\n' "$_selg_n" > README
        st_git commit -qam "c$_selg_n"
        _selg_c=$(git rev-parse HEAD)
        _selg_p=$(git rev-parse HEAD^1)
        _selg_run=$((900 + _selg_n))
        _selg_ir=$((116000050000 + 10000 * _selg_n))
        eval "_selg_c$_selg_n=\$_selg_c"
        st_e2e_pr_api "$_selg_c" "$((50 + _selg_n))" "$(printf '%040d' "$_selg_n")" "$((7050 + _selg_n))" \
            "$((_selg_ir + 100))" "$((_selg_ir - 10000))" "$_selg_p"
        case "$_selg_n" in
            2 | 3)
                printf '{"total_count":0,"workflow_runs":[]}\n' |
                    st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_selg_c&per_page=50"
                echo "$_selg_ir" > "$ST_E2E/listed-ir/$_selg_c"
                ;;
            *)
                st_record "$ST_E2E/listed-c$_selg_n.tsv" commit="$_selg_c" tree="$(st_tree "$_selg_c")" ir_count="$_selg_ir" run.id="$_selg_run"
                st_reference_api "$_selg_c" "$_selg_run" "$ST_E2E/listed-c$_selg_n.tsv"
                printf '{"artifacts":[{"id":%s2,"name":"%s","expired":false,"workflow_run":{"id":%s}}]}\n' \
                    "$_selg_run" "$SC_LEDGER_ARTIFACT" "$_selg_run" |
                    st_api_put "repos/$ST_REPO/actions/runs/$_selg_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
                ;;
        esac
    done
    cd "$_selg_here"
    st_eq "listed: the account before the gap" "$(st_e2e_ledger base "$ST_SET_C0" 900 listed)" "0 ok yes clean 1"
    for _selg_run in 901 904; do
        printf '{"artifacts":[]}\n' |
            st_api_put "repos/$ST_REPO/actions/runs/$_selg_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done
    _selg_list() {
        for _selg_x in "$@"; do
            printf 'gap\t%s\thttps://example.invalid/gap\n' "$_selg_x"
        done > "$ST_E2E/listed-checkpoint.tsv"
    }
    _selg_run() {
        SC_CHECKPOINT_FILE=$ST_E2E/listed-checkpoint.tsv ST_FALLBACK_IR_DIR=$ST_E2E/listed-ir st_e2e_ledger "$@" listed
    }
    _selg_out() {
        printf '%s/listed-%s/repo/target/self-compile/ledger' "$ST_E2E" "$1"
    }
    _selg_measured() {
        cut -d ' ' -f1 "$ST_E2E/listed-$1/fallback-args" 2>/dev/null | paste -sd ' ' -
    }

    _selg_list "$_selg_c2" "$_selg_c3" "$_selg_c4"
    st_eq "listed: an unlisted merge without an entry is refused" \
        "$(_selg_run unlisted "$_selg_c5" 905)" "1 continuity-failure no pending none"
    st_eq "listed: the refusal names the unlisted merge" \
        "$(sc_record_get "$(_selg_out unlisted)/outcome.tsv" chain)" \
        "continuity-failure: $ST_SET_C1 has no ledger entry"
    st_eq "listed: nothing unlisted is measured" "$(_selg_measured unlisted)" ""

    _selg_list "$ST_SET_C1" "$_selg_c2" "$_selg_c3" "$_selg_c4"
    st_eq "listed: a run stops at its measurement budget and stays pending" \
        "$(SC_LISTED_MEASURE_LIMIT=1 _selg_run first "$_selg_c5" 905)" "0 pending no pending none"
    st_eq "listed: the budget measured one merge" "$(_selg_measured first)" "$_selg_c2"
    st_eq "listed: the pending reason carries no measurement log" \
        "$(sc_record_get "$(_selg_out first)/outcome.tsv" chain)" \
        "pending: listed gap: 4 listed merges; the measurement budget of this run stopped at $_selg_c3"
    st_eq "listed: a listed merge with its own reference is not measured" \
        "$(sc_record_get "$(_selg_out first)/listed/$ST_SET_C1/entry.tsv" pair_source)" \
        "listed gap: M(m) reference (run 901); M(p) reference (run 900)"
    st_eq "listed: the rebuilt entries are uploaded for the next run" \
        "$(ls "$(_selg_out first)/listed" | paste -sd ' ' -)" \
        "$(printf '%s\n' "$ST_SET_C1" "$_selg_c2" | sort | paste -sd ' ' -)"

    # An artifact the walk rejects (another run attempt produced it) carries
    # none of its listed entries.
    _selg_art=$ST_E2E/listed-art/id-9052
    cp "$_selg_art/producer.tsv" "$ST_E2E/listed-producer.tsv"
    awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "run.attempt" { $2 = 2 } { print }' \
        "$ST_E2E/listed-producer.tsv" > "$_selg_art/producer.tsv"
    _selg_list "$ST_SET_C1" "$_selg_c2" "$_selg_c3" "$_selg_c4" "$_selg_c5"
    st_eq "listed: a rejected artifact's listed entries are not carried" \
        "$(_selg_run rejected "$_selg_c6" 906 | cut -d ' ' -f1-2) $(_selg_measured rejected)" \
        "0 ok $_selg_c2 $_selg_c3"
    cp "$ST_E2E/listed-producer.tsv" "$_selg_art/producer.tsv"

    _selg_list "$ST_SET_C1" "$_selg_c2" "$_selg_c3" "$_selg_c4"
    st_eq "listed: the next run resumes and completes the account" \
        "$(_selg_run second "$_selg_c6" 906)" "0 ok yes clean 7"
    st_eq "listed: the next run measures only what remains" "$(_selg_measured second)" "$_selg_c3"
    st_succeeds "listed: a carried entry keeps its M(p) record" \
        cmp "$(_selg_out first)/listed/$_selg_c2/parent.tsv" "$(_selg_out second)/listed/$_selg_c2/parent.tsv"
    st_eq "listed: every merge is accounted in order" \
        "$(awk -F '\t' '$1 == "entry" { print $2 }' "$(_selg_out second)/account.tsv" | paste -sd ' ' -)" \
        "$ST_SET_C0 $ST_SET_C1 $_selg_c2 $_selg_c3 $_selg_c4 $_selg_c5 $_selg_c6"
    st_eq "listed: measured merges chain their records" \
        "$(sc_record_get "$(_selg_out second)/listed/$_selg_c4/entry.tsv" pair_source)" \
        "listed gap: M(m) reference (run 904); M(p) record of the previous merge"
    st_eq "listed: steps telescope and every merge is attributed" \
        "$(sc_record_get "$(_selg_out second)/summary.tsv" sum.step)|$(sc_record_get "$(_selg_out second)/summary.tsv" count.unattributed)" \
        "110000|0"
}

# A merge burst cancelled c2's pending push run (`measure` coalesces to the
# newest main commit): c3's ledger rebuilds c2's entry, measuring c2 once,
# while a failed run still breaks continuity.
st_e2e_coalesced() {
    st_e2e_ledger_set coal - 116000050100
    _sec_here=$PWD
    cd "$ST_E2E/coal-repo"
    for _sec_n in 2 3; do
        printf 'c%s\n' "$_sec_n" > README
        st_git commit -qam "c$_sec_n"
        _sec_c=$(git rev-parse HEAD)
        _sec_ir=$((116000050000 + 10000 * _sec_n))
        eval "_sec_c$_sec_n=\$_sec_c"
        st_e2e_pr_api "$_sec_c" "$((50 + _sec_n))" "$(printf '%040d' "$_sec_n")" "$((7050 + _sec_n))" \
            "$((_sec_ir + 100))" "$((_sec_ir - 10000))" "$(git rev-parse HEAD^1)"
        st_record "$ST_E2E/coal-c$_sec_n.tsv" commit="$_sec_c" tree="$(st_tree "$_sec_c")" ir_count="$_sec_ir" run.id="90$_sec_n"
        st_reference_api "$_sec_c" "90$_sec_n" "$ST_E2E/coal-c$_sec_n.tsv"
    done
    cd "$_sec_here"
    mkdir -p "$ST_E2E/coal-ir"
    echo 116000070000 > "$ST_E2E/coal-ir/$_sec_c2"
    # c2's run never started its jobs: no reference, no ledger.
    _sec_drop() {
        printf '{"total_count": 1, "workflow_runs": [{"id": 902, "run_number": 902, "run_attempt": 1, "event": "push", "head_branch": "main", "head_sha": "%s", "path": ".github/workflows/self-compile-reference.yml", "status": "completed", "conclusion": "%s", "repository": {"full_name": "%s"}, "head_repository": {"full_name": "%s"}}]}\n' \
            "$_sec_c2" "$1" "$ST_REPO" "$ST_REPO" |
            st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_sec_c2&per_page=50"
    }
    printf '{"jobs": []}\n' | st_api_put "repos/$ST_REPO/actions/runs/902/jobs?filter=all&per_page=100"
    for _sec_run in 902 903; do
        printf '{"artifacts": [{"id": %s2, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$_sec_run" "$SC_LEDGER_ARTIFACT" "$_sec_run" |
            st_api_put "repos/$ST_REPO/actions/runs/$_sec_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done
    st_eq "coalesced: the account before the burst" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 coal) $(st_e2e_ledger c1 "$ST_SET_C1" 901 coal)" "0 ok yes clean 1 0 ok yes clean 2"
    _sec_drop failure
    st_eq "coalesced: a failed run's merge is not rebuilt" \
        "$(ST_FALLBACK_IR_DIR=$ST_E2E/coal-ir st_e2e_ledger failed "$_sec_c3" 903 coal | cut -d ' ' -f1-2)" "1 continuity-failure"
    _sec_drop cancelled
    printf '{"jobs": [{"run_attempt": 1, "name": "%s", "status": "completed", "conclusion": "cancelled", "started_at": "t", "steps": [{"name": "Set up job"}]}]}\n' \
        "$SC_REFERENCE_JOB_NAME" | st_api_put "repos/$ST_REPO/actions/runs/902/jobs?filter=all&per_page=100"
    st_eq "coalesced: a started-then-cancelled measurement is not rebuilt" \
        "$(ST_FALLBACK_IR_DIR=$ST_E2E/coal-ir st_e2e_ledger started "$_sec_c3" 903 coal | cut -d ' ' -f1-2)" "1 continuity-failure"
    printf '{"jobs": []}\n' | st_api_put "repos/$ST_REPO/actions/runs/902/jobs?filter=all&per_page=100"
    st_eq "coalesced: the next ledger rebuilds a cancelled run's merge" \
        "$(ST_FALLBACK_IR_DIR=$ST_E2E/coal-ir st_e2e_ledger burst "$_sec_c3" 903 coal)" "0 ok yes clean 4"
    st_eq "coalesced: the skipped merge is measured once" \
        "$(cut -d ' ' -f1 "$ST_E2E/coal-burst/fallback-args" | paste -sd ' ' -)" "$_sec_c2"
    st_eq "coalesced: the rebuilt entry is attributed from exact records" \
        "$(sc_record_get "$ST_E2E/coal-burst/repo/target/self-compile/ledger/listed/$_sec_c2/entry.tsv" pr) $(sc_record_get "$ST_E2E/coal-burst/repo/target/self-compile/ledger/listed/$_sec_c2/entry.tsv" pair_source)" \
        "52 listed gap: M(m) parent record of $_sec_c3; M(p) reference (run 901)"
}

st_e2e() {
    case "$(uname -s)" in
        Linux*) ;;
        *)
            echo "[self-compile self-test] end-to-end check and ledger fixtures run on Linux, where those commands run"
            return 0
            ;;
    esac
    command -v git >/dev/null 2>&1 || sc_fail "the self-test requires git"
    # Earlier parts replace these with fixture readers; the e2e repositories
    # are real, so trees come from git.
    sc_commit_tree() {
        git rev-parse "$1^{tree}"
    }
    ST_E2E=$1
    st_eq "e2e check against a verified reference" "$(st_e2e_check ref 116113940859 reference)" "0 ok 1000"
    st_eq "e2e check through the in-place fallback" "$(st_e2e_check fb 116113940859 fallback)" "0 ok 1000"
    st_eq "queued reference falls back in place at once" \
        "$(st_e2e_check queued 116113940859 queued)" "0 ok 1000"
    st_eq "queued check never sleeps" "$(cat "$ST_E2E/check-queued/sleeps")" ""
    st_eq "running reference is polled until it publishes" \
        "$(st_e2e_check running 116113940859 running)" "0 ok 1000"
    st_eq "running reference polls each interval" "$(cat "$ST_E2E/check-running/sleeps")" 3
    st_eq "e2e check fails a regression" "$(st_e2e_check reg 116694509559 reference)" "1 REGRESSION 580569700"
    st_eq "e2e check honours the PR's new declaration" \
        "$(st_e2e_check decl 116694509559 reference "$(printf 'self_compile/compile_cli_opt1\t+5000\tacknowledged\n')")" \
        "0 declared-ok 580569700"
    st_eq "e2e check refuses a fallback stamped with another commit" "$(st_e2e_check stamp 116113940859 badstamp)" \
        "1 none none"
    st_eq "cached check passes with a verified reference" "$(st_e2e_check cached-ok 116113940859 reference '' cached)" \
        "0 ok 1000"
    st_eq "cached check fails a regression" "$(st_e2e_check cached-reg 116694509559 reference '' cached)" \
        "1 REGRESSION 580569700"
    st_eq "cached check defers a running reference" "$(st_e2e_check cached-pending 116113940859 in_progress '' cached)" \
        "0 deferred in_progress"
    st_eq "cached check defers a missing reference" "$(st_e2e_check cached-absent 116113940859 fallback '' cached)" \
        "0 deferred absent"
    st_eq "full check reuses a passing cached result" "$(st_e2e_check resume 116113940859 reference '' resume)" \
        "0 ok 1000"
    st_eq "full check rejects a cached result from another attempt" \
        "$(st_e2e_check resume-invalid 116113940859 reference '' resume-invalid)" "1 ok 1000"
    st_eq "full check resumes a deferred comparison through fallback" \
        "$(st_e2e_check resume-deferred 116113940859 fallback '' resume-deferred)" "0 ok 1000"

    st_e2e_ledger_repo "$ST_E2E/ledger-repo"
    _st_p0=$(git -C "$ST_E2E/ledger-repo" rev-parse HEAD~2)
    _st_c0=$(git -C "$ST_E2E/ledger-repo" rev-parse HEAD~1)
    _st_c1=$(git -C "$ST_E2E/ledger-repo" rev-parse HEAD)
    ST_API=$ST_E2E/ledger-api
    ST_ART=$ST_E2E/ledger-art
    mkdir -p "$ST_API" "$ST_ART"
    # c0's reference (run 900): the landed value of the anchor merge.
    (cd "$ST_E2E/ledger-repo" &&
        st_record "$ST_E2E/c0.tsv" commit="$_st_c0" tree="$(st_tree "$_st_c0")" ir_count=116000050000 run.id=900 &&
        st_record "$ST_E2E/c1.tsv" commit="$_st_c1" tree="$(st_tree "$_st_c1")" ir_count=116000060000 run.id=901 &&
        st_reference_api "$_st_c0" 900 "$ST_E2E/c0.tsv" &&
        st_reference_api "$_st_c1" 901 "$ST_E2E/c1.tsv" &&
        st_e2e_pr_api "$_st_c0" 50 "$ST_SHA_E" 7050 116000050100 116000000000 "$_st_p0" &&
        st_e2e_pr_api "$_st_c1" 51 "$ST_SHA_F" 7051 116000060300 116000050000 "$_st_c0")
    printf '{"total_count": 0, "workflow_runs": []}\n' |
        st_api_put "repos/$ST_REPO/actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_st_p0&per_page=50"
    for _st_run in 900 901; do
        printf '{"artifacts": [{"id": %s2, "name": "%s", "expired": false, "workflow_run": {"id": %s}}]}\n' "$_st_run" "$SC_LEDGER_ARTIFACT" "$_st_run" |
            st_api_put "repos/$ST_REPO/actions/runs/$_st_run/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    done
    st_eq "e2e ledger seeds the anchor at the first merge" "$(st_e2e_ledger c0 "$_st_c0" 900)" "0 ok yes clean 1"
    st_eq "e2e ledger anchor parent" "$(sc_record_get "$ST_E2E/ledger-c0/repo/target/self-compile/ledger/account.tsv" anchor.parent)" "$_st_p0"
    st_eq "e2e ledger carries the account forward" "$(st_e2e_ledger c1 "$_st_c1" 901)" "0 ok yes clean 2"
    st_eq "record-only ledger requests no tools" "$(cat "$ST_E2E/ledger-c1/outputs")" needs-tools=no
    st_eq "record-only ledger installs and probes nothing" "$(cat "$ST_E2E/ledger-c1/events")" ""
    st_eq "missing parent installs before runner identity and fallback" \
        "$(tr '\n' ' ' < "$ST_E2E/ledger-c0/events")" "install identity parent-fallback "
    st_eq "e2e ledger sums both merges" \
        "$(sc_record_get "$ST_E2E/ledger-c1/repo/target/self-compile/ledger/summary.tsv" sum.step)" 60000
    st_eq "e2e ledger uploads compact records only" \
        "$(find "$ST_E2E/ledger-c1/repo/target/self-compile/ledger" -name '*.json' | wc -l | tr -d ' ')" 0
    # Without c0's ledger entry, c1's account has a continuity gap.
    printf '{"artifacts": []}\n' |
        st_api_put "repos/$ST_REPO/actions/runs/900/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    mkdir -p "$ST_E2E/twice"
    (
        cd "$ST_E2E/ledger-repo"
        RUNNER_TEMP=$ST_E2E/twice
        export RUNNER_TEMP
        _st_head=$(git rev-parse HEAD)
        (sc_run_fallback "$_st_head" "$ST_SHA_A" "$ST_E2E/twice/one.tsv" base-fallback) > "$ST_E2E/twice/one.log" 2>&1 || true
        (sc_run_fallback "$_st_head" "$ST_SHA_A" "$ST_E2E/twice/two.tsv" base-fallback) > "$ST_E2E/twice/two.log" 2>&1 || true
    )
    st_eq "a second fallback in one process gets its own tool copy" \
        "$(grep -c 'tool copy path exists' "$ST_E2E/twice/two.log" | tr -d ' ')|$(grep -c 'checkout is not at' "$ST_E2E/twice/two.log" | tr -d ' ')" "0|1"
    st_eq "e2e ledger fails closed on a continuity gap" "$(st_e2e_ledger gap "$_st_c1" 901)" "1 continuity-failure no pending none"

    # An unresolved failure survives a later clean merge that commits an empty
    # resolutions file.
    st_e2e_ledger_set e2 empty-resolutions 116000070000
    st_eq "e2e ledger failure at c0" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 e2)" "1 numerical-failure yes unresolved 1"
    st_eq "e2e ledger with an empty resolutions file" "$(st_e2e_ledger c1 "$ST_SET_C1" 901 e2)" "1 ok yes unresolved 2"
    # A PR measured in another environment is reproduced; a reproduced base
    # whose compiler bytes differ from the PR's base (same commit, as/ld and
    # workspace) fails the entry.
    st_e2e_ledger_set e3 - 116000050100 key.valgrind=valgrind-old
    st_eq "e2e ledger reproduces a PR from another environment" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 e3)" "0 ok yes clean 1"
    st_eq "e2e ledger records the reproduction" \
        "$(sc_record_get "$ST_E2E/e3-c0/repo/target/self-compile/ledger/entry.tsv" own_source)" \
        "reproduced in the landed pair's identity"
    st_e2e_ledger_set e4 - 116000050100 key.valgrind=valgrind-old
    st_eq "e2e ledger fails a reproduced base with other compiler bytes" \
        "$(ST_FALLBACK_SHA=5555555555555555555555555555555555555555555555555555555555555555 st_e2e_ledger c0 "$ST_SET_C0" 900 e4)" \
        "1 comparability-failure yes unresolved 1"
    # The PR's B is the landed parent but was built with an older assembler:
    # neither PR comparison applies, so the ledger's own measurements of that
    # one commit (the parent and the reproduced B) must still agree.
    st_e2e_ledger_set e5 - 116000050100 "key.valgrind=valgrind-old key.as=GNU-assembler-2.41"
    st_eq "e2e ledger compares the parent with the reproduced base" \
        "$(ST_FALLBACK_BASE_SHA=5555555555555555555555555555555555555555555555555555555555555555 st_e2e_ledger c0 "$ST_SET_C0" 900 e5)" \
        "1 comparability-failure yes unresolved 1"
    st_eq "e2e ledger names the disagreeing pair" \
        "$(sc_record_get "$ST_E2E/e5-c0/repo/target/self-compile/ledger/entry.tsv" binary_problem | cut -d: -f1)" parent/rep-base
    # A ledger re-run ("re-run failed jobs") uploads a second ledger artifact;
    # the next merge's ledger uses the newest, bound to the attempt that ran.
    st_e2e_ledger_set e7 - 116000050100
    st_eq "e2e ledger before the re-run" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 e7)" "0 ok yes clean 1"
    cp -R "$ST_E2E/e7-art/id-9002" "$ST_E2E/e7-art/id-9003"
    awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "run.attempt" { $2 = 2 } { print }' \
        "$ST_E2E/e7-art/id-9002/producer.tsv" > "$ST_E2E/e7-art/id-9003/producer.tsv"
    ST_API=$ST_E2E/e7-api
    printf '{"artifacts": [{"id": 9002, "name": "%s", "expired": false, "workflow_run": {"id": 900}}, {"id": 9003, "name": "%s", "expired": false, "workflow_run": {"id": 900}}]}\n' \
        "$SC_LEDGER_ARTIFACT" "$SC_LEDGER_ARTIFACT" |
        st_api_put "repos/$ST_REPO/actions/runs/900/artifacts?name=$SC_LEDGER_ARTIFACT&per_page=100"
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "failure", "started_at": "t3", "completed_at": "t4", "runner_name": "r2"}, {"name": "%s", "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "t5", "completed_at": "t6", "runner_name": "r3"}]}\n' \
        "$SC_REFERENCE_JOB_NAME" "$SC_LEDGER_JOB_NAME" "$SC_REFERENCE_JOB_NAME" "$SC_LEDGER_JOB_NAME" |
        st_api_put "repos/$ST_REPO/actions/runs/900/jobs?filter=all&per_page=100"
    st_eq "e2e ledger uses a re-run ledger artifact" "$(st_e2e_ledger c1 "$ST_SET_C1" 901 e7)" "0 ok yes clean 2"
    # A PR whose CI job ran twice uploaded two measurement artifacts; the
    # ledger attributes the merge to the newest, bound to the attempt that ran.
    st_e2e_ledger_set e8 - 116000050100
    cp -R "$ST_E2E/e8-art/id-70503" "$ST_E2E/e8-art/id-70504"
    for _st_f in result.tsv head.tsv; do
        awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "run.attempt" { $2 = 2 } { print }' \
            "$ST_E2E/e8-art/id-70503/$_st_f" > "$ST_E2E/e8-art/id-70504/$_st_f"
    done
    ST_API=$ST_E2E/e8-api
    printf '{"artifacts": [{"id": 70503, "name": "%s", "expired": false, "workflow_run": {"id": 7050}}, {"id": 70504, "name": "%s", "expired": false, "workflow_run": {"id": 7050}}]}\n' \
        "$SC_MEASUREMENT_ARTIFACT" "$SC_MEASUREMENT_ARTIFACT" |
        st_api_put "repos/$ST_REPO/actions/runs/7050/artifacts?name=$SC_MEASUREMENT_ARTIFACT&per_page=100"
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}, {"name": "%s", "run_attempt": 2, "status": "completed", "conclusion": "success", "started_at": "t3", "completed_at": "t4", "runner_name": "r2"}]}\n' \
        "$SC_CI_JOB_NAME" "$SC_CI_JOB_NAME" |
        st_api_put "repos/$ST_REPO/actions/runs/7050/jobs?filter=all&per_page=100"
    st_eq "e2e ledger attributes a PR whose CI job ran twice" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 e8)" "0 ok yes clean 1"
    # Lane-shaped CI (#7767 slice 2): the measurement lane ran in attempt 1
    # and was copied into attempt 2, which re-ran another lane and both
    # required-check aggregators. The record binds to the lane's attempt.
    st_e2e_ledger_set lanes - 116000050100
    ST_API=$ST_E2E/lanes-api
    jq -n --arg lane "$SC_CI_JOB_NAME" --arg aggregate "$SC_CI_LEGACY_JOB_NAME" '
        def job(n; a; c; s; e; r): {name: n, run_attempt: a, status: "completed", conclusion: c, started_at: s, completed_at: e, runner_name: r};
        {jobs: [job($lane; 1; "success"; "t1"; "t2"; "r"), job("CI lane windows-1"; 1; "failure"; "t1"; "t3"; "w"),
                job($aggregate; 1; "failure"; "t3"; "t4"; "a"), job($lane; 2; "success"; "t1"; "t2"; "r"),
                job("CI lane windows-1"; 2; "success"; "t5"; "t6"; "w2"), job($aggregate; 2; "success"; "t7"; "t8"; "a2")]}' \
        > "$ST_E2E/lanes-jobs.json"
    st_api_put "repos/$ST_REPO/actions/runs/7050/jobs?filter=all&per_page=100" < "$ST_E2E/lanes-jobs.json"
    st_eq "e2e ledger attributes lane-shaped CI to the measurement lane's executed attempt" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lanes)" "0 ok yes clean 1"
    # The same record is not attributed when the measurement lane's latest
    # executed attempt failed, whatever the aggregators did.
    st_e2e_ledger_set lanes-failed - 116000050100
    ST_API=$ST_E2E/lanes-failed-api
    jq -c '.jobs |= map(if .name == "'"$SC_CI_JOB_NAME"'" and .run_attempt == 2 then .conclusion = "failure" | .started_at = "t9" else . end)' \
        "$ST_E2E/lanes-jobs.json" | st_api_put "repos/$ST_REPO/actions/runs/7050/jobs?filter=all&per_page=100"
    st_eq "e2e ledger rejects lane-shaped CI whose measurement lane failed" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lanes-failed | cut -d' ' -f1-2)" "1 attribution-failure"
    # A lane-shaped run without the measurement lane never falls back to the
    # aggregator that shares the legacy job's name.
    st_e2e_ledger_set lanes-missing - 116000050100
    ST_API=$ST_E2E/lanes-missing-api
    jq -c --arg lane "$SC_CI_JOB_NAME" '.jobs |= map(select(.name != $lane and .run_attempt == 1) | .conclusion = "success")' "$ST_E2E/lanes-jobs.json" |
        st_api_put "repos/$ST_REPO/actions/runs/7050/jobs?filter=all&per_page=100"
    st_eq "e2e ledger rejects lane-shaped CI without the measurement lane" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lanes-missing | cut -d' ' -f1-2)" "1 attribution-failure"
    # A PR whose last CI predates the lanes has only the legacy Linux job.
    st_e2e_ledger_set legacy-job - 116000050100
    ST_API=$ST_E2E/legacy-job-api
    printf '{"jobs": [{"name": "%s", "run_attempt": 1, "status": "completed", "conclusion": "success", "started_at": "t1", "completed_at": "t2", "runner_name": "r"}]}\n' \
        "$SC_CI_LEGACY_JOB_NAME" | st_api_put "repos/$ST_REPO/actions/runs/7050/jobs?filter=all&per_page=100"
    st_eq "e2e ledger attributes a pre-lane CI run to its Linux job" \
        "$(st_e2e_ledger c0 "$ST_SET_C0" 900 legacy-job)" "0 ok yes clean 1"
    st_e2e_lost_association
    st_e2e_settle
    st_e2e_repro_repair
    st_e2e_unbuildable_base
    st_e2e_dropped_push
    st_e2e_listed_gap
    st_e2e_coalesced
    st_e2e_ledger_set e6 - 116000050100 "key.valgrind=valgrind-old key.as=GNU-assembler-2.41"
    st_eq "e2e ledger accepts agreeing same-commit measurements" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 e6)" "0 ok yes clean 1"

    st_e2e_ledger_set lazy-pair - 116000050100
    st_eq "different runner identity remeasures both operands after install" \
        "$(ST_RUNNER_VALGRIND=other-valgrind st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-pair)" "0 ok yes clean 1"
    st_eq "different runner pair ordering" \
        "$(tr '\n' ' ' < "$ST_E2E/lazy-pair-c0/events")" "install identity pair parent-fallback identity base-fallback "
    # A runner whose kernel differs from the reference reuses it: the kernel is
    # recorded, and Cachegrind does not measure it.
    st_e2e_ledger_set lazy-kernel - 116000050100
    st_eq "a kernel-only runner difference reuses the reference" \
        "$(ST_RUNNER_KERNEL=other-kernel st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-kernel)" "0 ok yes clean 1"
    st_eq "a kernel-only runner difference measures no pair" \
        "$(tr '\n' ' ' < "$ST_E2E/lazy-kernel-c0/events")" "install identity parent-fallback "
    st_eq "a kernel-only runner difference takes the PR report" \
        "$(sc_record_get "$ST_E2E/lazy-kernel-c0/repo/target/self-compile/ledger/entry.tsv" own_source)" "PR report"
    st_e2e_ledger_set lazy-failure - 116000050100
    st_eq "failed package action cannot reach identity or measurement" \
        "$(ST_TOOLS_FAILURE=yes st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-failure)" "1 none none none none"
    st_eq "failed action leaves no probe or measurement" "$(cat "$ST_E2E/lazy-failure-c0/events")" ""

    # A comparable reference pair can still require a PR reproduction. This
    # exercises the second identity branch independently of a parent miss.
    st_e2e_ledger_set lazy-reproduce - 116000050100
    st_eq "prepare predecessor for reproduction" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-reproduce)" "0 ok yes clean 1"
    (cd "$ST_E2E/lazy-reproduce-repo" &&
        st_e2e_pr_api "$ST_SET_C1" 51 "$ST_SHA_F" 7051 116000060300 116000050000 "$ST_SET_C0" key.valgrind=other-valgrind)
    st_eq "PR-only identity mismatch requests installed tools" \
        "$(st_e2e_ledger c1 "$ST_SET_C1" 901 lazy-reproduce)" "1 numerical-failure yes unresolved 2"
    st_eq "PR reproduction installs before its identity probe" \
        "$(tr '\n' ' ' < "$ST_E2E/lazy-reproduce-c1/events")" "install identity base-fallback "

    st_e2e_ledger_set lazy-stale - 116000050100
    st_eq "prepare predecessor for stale reference" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-stale)" "0 ok yes clean 1"
    st_record "$ST_E2E/lazy-stale-art/id-9001/record.tsv" commit="$ST_SET_C0" \
        tree="$(git -C "$ST_E2E/lazy-stale-repo" rev-parse "$ST_SET_C0^{tree}")" \
        ir_count=116000050000 run.id=900 key.valgrind=valgrind-old
    st_eq "incompatible parent reference falls back after setup" \
        "$(st_e2e_ledger c1 "$ST_SET_C1" 901 lazy-stale)" "1 numerical-failure yes unresolved 2"
    st_eq "stale reference requests tools" "$(cat "$ST_E2E/lazy-stale-c1/outputs")" needs-tools=yes
    st_e2e_ledger_set lazy-replay - 116000050100
    st_eq "prepare predecessor for replay check" "$(st_e2e_ledger c0 "$ST_SET_C0" 900 lazy-replay)" "0 ok yes clean 1"
    st_eq "prepared records cannot cross run attempts" \
        "$(ST_COMPLETION_ATTEMPT=2 st_e2e_ledger c1 "$ST_SET_C1" 901 lazy-replay)" "1 none none none none"
    st_eq "replayed preparation reaches no installation or identity" "$(cat "$ST_E2E/lazy-replay-c1/events")" ""
}

sc_self_test() {
    [ -f "$ROOT/scripts/self-compile.sh" ] || sc_fail "self-test root is not the repository: $ROOT"
    command -v jq >/dev/null 2>&1 || sc_fail "the self-test requires jq (scripts/ci-host-tools.tsv)"
    unset GIT_DIR GIT_WORK_TREE
    mkdir -p "$ROOT/target/exp"
    _st_root=$(mktemp -d "$ROOT/target/exp/self-compile-self-test.XXXXXX")
    case "$_st_root" in
        "$ROOT/target/exp/self-compile-self-test."??????) ;;
        *) sc_fail "unexpected self-test scratch directory: $_st_root" ;;
    esac
    # Git fixture repositories must not block clean --experiments after success.
    # Failed runs retain their evidence.
    trap 'if [ "$?" -eq 0 ]; then rm -rf -- "${_st_root:?}"; fi' EXIT
    FIXTURE_METRICS_TOOLS=$SC_TOOL_DIR
    . "$SC_TOOL_DIR/lib-fixture-metrics.sh"
    fixture_metrics_init "$_st_root"
    mkdir -p "$_st_root/metrics" "$_st_root/metrics-disabled"
    st_succeeds "pipeline/substitution tool-start counter" fixture_metrics_self_test "$_st_root/metrics"
    st_succeeds "disabled instrumentation installs no counter" fixture_metrics_disabled_self_test "$_st_root/metrics-disabled"
    fixture_metrics_overhead_sample
    for _st_part in arithmetic records gate declarations selection api resolve ledger account chain fallback e2e; do
        mkdir -p "$_st_root/$_st_part"
        fixture_metrics_run "$_st_part" "st_$_st_part" "$_st_root/$_st_part"
    done
    case "$(uname -s)" in
        Linux*) fixture_metrics_run linux-tools bash "$SC_TOOL_DIR/ci-linux-tools-self-test.sh" || st_bad "shared Linux package paths" ;;
    esac
    if [ "$st_failures" -ne 0 ]; then
        echo "[self-compile self-test] $st_failures of $st_count checks failed" >&2
        exit 1
    fi
    echo "[self-compile self-test] all $st_count checks passed"
}
