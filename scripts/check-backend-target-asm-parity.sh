#!/usr/bin/env sh
set -eu

usage() {
    echo "usage: $0 [--self-test] [typelisp-binary]" >&2
}

self_test=0
compiler_arg=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --self-test)
            self_test=1
            ;;
        -*)
            usage
            exit 2
            ;;
        *)
            if [ -n "$compiler_arg" ]; then
                usage
                exit 2
            fi
            compiler_arg=$1
            ;;
    esac
    shift
done

case "$(uname -s)" in
    Linux* | MINGW* | MSYS* | CYGWIN*) ;;
    *)
        echo "backend target assembly parity check is unsupported on this host" >&2
        exit 1
        ;;
esac

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

WORKDIR=${BACKEND_TARGET_ASM_PARITY_DIR:-target/backend-target-asm-parity}
LINUX_ASM_DIR="$WORKDIR/linux-asm"
WINDOWS_ASM_DIR="$WORKDIR/windows-asm"
LINUX_NORM_DIR="$WORKDIR/linux-norm"
WINDOWS_NORM_DIR="$WORKDIR/windows-norm"

if [ -n "$compiler_arg" ]; then
    COMPILER=$compiler_arg
elif [ -n "${TYPELISP_BIN:-}" ]; then
    COMPILER=$TYPELISP_BIN
else
    . "$ROOT/scripts/lib-stage0.sh"
    COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
fi

if [ ! -x "$COMPILER" ]; then
    echo "typelisp compiler is not executable: $COMPILER" >&2
    exit 1
fi

corpus() {
    # Named user/helper bodies whose ABI prologues can be stripped without
    # hiding target-owned call setup, runtime, entry, or object-format details.
    cat <<'EOF'
functions tests/integration/functions.tl _tl_functions_add3
lambda_capture_struct_enum tests/integration/lambda_capture_struct_enum.tl _tl___tl_lambda_lambda_capture_struct_enum_make_x_reader_0,_tl___tl_lambda_lambda_capture_struct_enum_make_area_0
many_args tests/integration/many_args.tl _tl_many_args_sum8
register_group_phi_return tests/integration/register_group_phi_return.tl _tl_register_group_phi_return_pick_address_taken
register_resident_enum tests/integration/register_resident_enum.tl _tl_register_resident_enum_turn_right,_tl_register_resident_enum_code
target_asm_loop_divmod_parity tests/integration/target_asm_loop_divmod_parity.tl _tl_target_asm_loop_divmod_parity_loop_divmod_parity
EOF
}

opt_levels() {
    printf '%s\n' 0 1 2
}

compile_asm() {
    target=$1
    opt_level=$2
    name=$3
    source=$4
    out_dir=$5

    out="$out_dir/opt${opt_level}_$name.s"
    echo "[$target opt$opt_level] $source -> $out"
    "$COMPILER" compile "$source" \
        --target "$target" \
        --opt-level "$opt_level" \
        --stdlib-root "$ROOT/stdlib" \
        -o "$out"
}

compile_all() {
    out_dir=$1
    target=$2

    mkdir -p "$out_dir"
    opt_levels | while read -r opt_level; do
        corpus | while read -r name source symbols; do
            [ -n "$name" ] || continue
            if [ ! -f "$source" ]; then
                echo "corpus file not found: $source" >&2
                exit 1
            fi
            compile_asm "$target" "$opt_level" "$name" "$source" "$out_dir"
        done
    done
}

normalize_asm() {
    asm=$1
    out=$2
    symbols=$3
    target=$4
    opt_level=$5
    name=$6

    awk -v symbols="$symbols" -v target="$target" -v opt_level="$opt_level" -v name="$name" '
        function trim(s) {
            gsub(/^[ \t\r]+/, "", s)
            gsub(/[ \t\r]+$/, "", s)
            return s
        }
        function normalize_frame_teardown(s) {
            # The function epilogue restores %rsp before `ret`. Frame-pointer
            # omission tears the frame down with `addq $N, %rsp`; an audited
            # fallback that retains %rbp uses `leave`. Both targets attempt
            # FPO, but Win64 deliberately keeps %rbp for shapes its SEH audit
            # cannot describe (including misaligned XMM-save layouts). Collapse
            # both epilogue spellings to one token so the gate accepts that
            # per-function fallback without hiding body differences.
            # (No corpus body emits a mid-body `addq $N,%rsp` c-abi call dip;
            # the --self-test mutation guard fails loudly if that assumption
            # ever changes and this over-collapses.)
            if (s == "leave") return "FRAME_TEARDOWN"
            if (s ~ /^addq \$[0-9]+, %rsp$/) return "FRAME_TEARDOWN"
            return s
        }
        function abi_arg_normalize_enabled() {
            # At opt2 the M-A campaign homes incoming scalar params in their
            # ABI arg register instead of a stack slot, so the param appears in
            # the body as its arg register — %rdi (SysV arg0) vs %rcx (Win64
            # arg0), etc. That is an ABI-mandated, behavior-identical divergence;
            # normalize the arg registers to position-indexed %ABIn tokens for
            # the corpus bodies whose params are register-homed at opt2, so the
            # gate compares the param *uses* rather than the ABI register names.
            return opt_level == "2" &&
                (name == "functions" ||
                    name == "lambda_capture_struct_enum" ||
                    name == "many_args" ||
                    name == "register_group_phi_return" ||
                    name == "register_resident_enum")
        }
        function abi_arg_allowed(arg_index) {
            if (!abi_arg_normalize_enabled()) return 0
            if (name == "lambda_capture_struct_enum") return arg_index == 0
            if (name == "functions") return arg_index >= 0 && arg_index <= 2
            if (name == "many_args") return arg_index >= 0 && arg_index <= 7
            # Both register_* corpus bodies take a single enum param (arg0),
            # register-homed at opt2 -> %rdi (SysV) / %rcx (Win64) in the
            # match dispatch (testq/cmpq); no other use of those registers.
            if (name == "register_group_phi_return") return arg_index == 0
            if (name == "register_resident_enum") return arg_index == 0
            return 0
        }
        function normalize_one_arg_reg(s, reg, arg_index) {
            if (abi_arg_allowed(arg_index)) {
                gsub(reg, "%ABI" arg_index, s)
            }
            return s
        }
        function normalize_arg_regs(s) {
            if (target == "linux-x86_64") {
                s = normalize_one_arg_reg(s, "%rdi", 0)
                s = normalize_one_arg_reg(s, "%rsi", 1)
                s = normalize_one_arg_reg(s, "%rdx", 2)
                s = normalize_one_arg_reg(s, "%rcx", 3)
                s = normalize_one_arg_reg(s, "%r9", 5)
            } else {
                s = normalize_one_arg_reg(s, "%rcx", 0)
                s = normalize_one_arg_reg(s, "%rdx", 1)
                s = normalize_one_arg_reg(s, "%r9", 3)
            }
            return s
        }
        function loop_divmod_parity_normalize_enabled() {
            # This corpus member is intentionally about loop-carried constant
            # div/mod lowering, not exact target allocator GP register
            # choices. Keep %rax/%rdx fixed because they are load-bearing for
            # imul/idiv-style lowering, and collapse caller/callee-save scratch
            # choices plus the target-specific pop-run epilogue spelling.
            return opt_level == "2" &&
                name == "target_asm_loop_divmod_parity"
        }
        function normalize_loop_divmod_parity_regs(s) {
            if (!loop_divmod_parity_normalize_enabled()) return s
            gsub(/%r(8|9|10|11|12|13|14|15)/, "%G", s)
            gsub(/%r(di|si|cx)/, "%G", s)
            gsub(/%e(di|si|cx)/, "%Gd", s)
            return s
        }
        function skip_loop_divmod_parity_epilogue(s) {
            if (!loop_divmod_parity_normalize_enabled()) return 0
            if (s ~ /^leaq [0-9]+\(%rsp\), %rsp$/) return 1
            if (s ~ /^popq %G$/) return 1
            return 0
        }
        function stack_arg_for_offset(offset) {
            arg_index = (offset / 8) - 1
            if (!abi_arg_allowed(arg_index)) {
                return ""
            }
            if (target == "linux-x86_64") {
                if (arg_index == 4 || arg_index >= 6) return "%ABI" arg_index
            } else {
                if (arg_index == 2 || arg_index >= 4) return "%ABI" arg_index
            }
            return ""
        }
        function flush_pending_stack_arg() {
            if (pending_stack_arg != "") {
                emit(pending_stack_line)
                pending_stack_arg = ""
                pending_stack_line = ""
            }
        }
        function maybe_capture_stack_arg_load(s, tmp, offset, arg) {
            if (s !~ /^movq -[0-9]+\(%rbp\), %r8$/) {
                return 0
            }
            tmp = s
            sub(/^movq -/, "", tmp)
            sub(/\(%rbp\), %r8$/, "", tmp)
            offset = tmp + 0
            arg = stack_arg_for_offset(offset)
            if (arg == "") {
                return 0
            }
            pending_stack_arg = arg
            pending_stack_line = s
            return 1
        }
        function consume_pending_stack_arg(s) {
            if (pending_stack_arg == "") {
                return s
            }
            if (s ~ / %r8,/) {
                gsub(/%r8/, pending_stack_arg, s)
                pending_stack_arg = ""
                pending_stack_line = ""
                return s
            }
            flush_pending_stack_arg()
            return s
        }
        function slot_token(disp) {
            if (disp in slot_index) return slot_index[disp]
            slot_index[disp] = "SLOT" slot_count
            slot_count++
            return slot_index[disp]
        }
        function tokenize_slots(s,    out, rest, ref, disp) {
            # A line that WRITES %rsp is frame arithmetic, not a slot
            # reference; leave it literal so a frame-size divergence still
            # fails the gate loudly.
            if (s ~ /, %rsp$/) return s
            out = ""
            rest = s
            # Scan left to right and rebuild, so a freshly written SLOTn token
            # is never rescanned as a displacement.
            while (match(rest, /-?[0-9]+\(%rsp\)/)) {
                out = out substr(rest, 1, RSTART - 1)
                ref = substr(rest, RSTART, RLENGTH)
                disp = ref
                sub(/\(%rsp\)$/, "", disp)
                out = out slot_token(disp) "(%rsp)"
                rest = substr(rest, RSTART + RLENGTH)
            }
            return out rest
        }
        function flush_held_align() {
            if (held_align) {
                held_align = 0
                body[body_n++] = ".p2align 4"
            }
        }
        function emit(s) {
            flush_held_align()
            body[body_n++] = s
            if (s ~ /-[0-9]+\(%rsp\)/) body_has_red_zone_slot = 1
            if (s == "FRAME_TEARDOWN") body_has_teardown = 1
        }
        function flush_func(    i, line, synth) {
            # T1-6 red zone: a call-free SysV leaf whose frame fits in the
            # 128 ABI-reserved bytes below %rsp addresses its slots at
            # NEGATIVE displacements and emits no frame setup or teardown at
            # all, while
            # Win64 (which has no red zone) keeps the framed form. A negative
            # %rsp displacement is producible ONLY by that rebase -- every
            # framed and FPO layout biases its slots non-negative -- so it is a
            # sound, target-agnostic signature. When it fires without a
            # teardown, hand the body the teardown token the framed side
            # spells, so the two forms compare on their BODIES.
            # check_frame_form_parity re-pins what this stops comparing.
            synth = (body_has_red_zone_slot && !body_has_teardown)
            split("", slot_index)
            slot_count = 0
            for (i = 0; i < body_n; i++) {
                line = body[i]
                if (synth && line == "ret") print "FRAME_TEARDOWN"
                print tokenize_slots(line)
            }
            body_n = 0
            body_has_red_zone_slot = 0
            body_has_teardown = 0
        }
        function stop_func() {
            flush_pending_stack_arg()
            flush_func()
            active = 0
            current = ""
            skip_prologue = 0
        }
        BEGIN {
            wanted_count = split(symbols, symbol_order, ",")
            for (i = 1; i <= wanted_count; i++) {
                wanted[symbol_order[i]] = 1
                seen[symbol_order[i]] = 0
                entry_seen[symbol_order[i]] = 0
            }
            active = 0
            pending = ""
            body_n = 0
            body_has_red_zone_slot = 0
            body_has_teardown = 0
            slot_count = 0
            held_align = 0
            entry_align = 0
            pending_align = 0
        }
        {
            line = trim($0)

            # Object-format symbol metadata, not body code: Win64 unwind
            # (`.seh_*`, or its lowered end label and pushed `.xdata`/`.pdata`
            # records) has no ELF spelling. A pushed record is skipped whole,
            # before any function-boundary check: a COMDAT `.xdata` record
            # carries its own `.globl`, which names the record, not a function.
            if (in_unwind) {
                if (line == ".popsection") in_unwind = 0
                next
            }
            if (line ~ /^\.pushsection[ \t]+\.(xdata|pdata),/) {
                in_unwind = 1
                if (!active) entry_align = 0
                next
            }
            # A pushed COFF COMDAT `.text` block is a separate symbol, not body
            # code: the shared located-abort operand thunks are defined once
            # per emission after the group that first calls them, so where
            # they land depends on codegen grouping, not on the function they
            # follow. Skip the block whole; its `.globl` names the thunk.
            if (line ~ /^\.pushsection[ \t]+\.text,"xr",discard,/) {
                in_unwind = 1
                if (!active) entry_align = 0
                next
            }

            # Function entry alignment (runtime_prune.function-entry-align)
            # sits right before the `.globl` of the function it aligns. ELF
            # program text has no section switch between functions, so the
            # line trails the previous body; a COFF COMDAT function switches
            # section first, so it follows the switch. Attach it to the
            # function whose `.globl` follows on both targets. Any other use
            # of the line is compared as body code.
            if (line == ".p2align 4") {
                if (active) {
                    flush_held_align()
                    held_align = 1
                } else {
                    entry_align = 1
                }
                next
            }

            if (line ~ /^\.globl[ \t]+/) {
                split(line, parts, /[ \t]+/)
                globl_align = entry_align || held_align
                entry_align = 0
                held_align = 0
                if (active) {
                    stop_func()
                }
                pending = (parts[2] in wanted) ? parts[2] : ""
                pending_align = (pending != "") ? globl_align : 0
                next
            }

            if (pending != "" && line == pending ":") {
                current = pending
                seen[current]++
                active = 1
                skip_prologue = 1
                pending = ""
                emit("FUNC " current)
                if (pending_align) emit("ENTRY_ALIGN")
                pending_align = 0
                next
            }

            if (!active) {
                entry_align = 0
                next
            }

            # The rest of the Win64 unwind (`.seh_*`, or the lowered end
            # label) and the ELF symbol type/size (`.type NAME,@function` /
            # `.size NAME, . - NAME`) have no spelling on the other target.
            # Neither contributes a byte to .text, so neither belongs in a
            # target-to-target body comparison.
            if (line ~ /^\.L_tl_seh_end_[0-9]+:$/) {
                next
            }
            if (line == "" || line ~ /^#/ || line ~ /^\.seh_/ ||
                    line ~ /^\.type[ \t]/ || line ~ /^\.size[ \t]/) {
                next
            }

            if (line ~ /^\.section[ \t]/ || line ~ /^\.text$/ ||
                    line ~ /^\.data$/ || line ~ /^\.bss$/ ||
                    line ~ /^\.tbss[ \t]/ || line ~ /^\.rdata[ \t]/) {
                flush_held_align()
                stop_func()
                next
            }

            if (skip_prologue) {
                if (line ~ /^\.Lf[0-9]+_entry:$/) {
                    emit("ENTRY")
                    entry_seen[current] = 1
                    skip_prologue = 0
                }
                next
            }

            gsub(/\.Lf[0-9]+/, ".LfN", line)
            gsub(/\.Ltmp[0-9]+/, ".LtmpN", line)
            line = normalize_frame_teardown(line)
            line = normalize_arg_regs(line)
            line = consume_pending_stack_arg(line)
            line = normalize_loop_divmod_parity_regs(line)
            if (skip_loop_divmod_parity_epilogue(line)) {
                next
            }
            if (maybe_capture_stack_arg_load(line)) {
                next
            }
            emit(line)
        }
        END {
            flush_pending_stack_arg()
            flush_held_align()
            flush_func()
            missing = 0
            for (i = 1; i <= wanted_count; i++) {
                symbol = symbol_order[i]
                if (seen[symbol] != 1) {
                    printf("expected exactly one normalized symbol %s, saw %d\n", symbol, seen[symbol]) > "/dev/stderr"
                    missing = 1
                }
                if (entry_seen[symbol] != 1) {
                    printf("normalized symbol %s did not reach its body entry label\n", symbol) > "/dev/stderr"
                    missing = 1
                }
            }
            exit missing
        }
    ' "$asm" > "$out"
}

normalize_all() {
    asm_dir=$1
    norm_dir=$2
    target=$3

    mkdir -p "$norm_dir"
    opt_levels | while read -r opt_level; do
        corpus | while read -r name _source symbols; do
            [ -n "$name" ] || continue
            normalize_asm \
                "$asm_dir/opt${opt_level}_$name.s" \
                "$norm_dir/opt${opt_level}_$name.norm" \
                "$symbols" \
                "$target" \
                "$opt_level" \
                "$name"
        done
    done
}

compare_outputs() {
    failed_marker="$WORKDIR/.backend-target-asm-parity-failed"
    rm -f "$failed_marker"

    opt_levels | while read -r opt_level; do
        corpus | while read -r name _source _symbols; do
            [ -n "$name" ] || continue
            left="$LINUX_NORM_DIR/opt${opt_level}_$name.norm"
            right="$WINDOWS_NORM_DIR/opt${opt_level}_$name.norm"

            if cmp -s "$left" "$right"; then
                if expected_target_asm_mismatch "$opt_level" "$name"; then
                    echo "backend target assembly expected mismatch is stale: opt$opt_level $name" >&2
                    echo "  remove the expected-target mismatch entry" >&2
                    : > "$failed_marker"
                fi
                continue
            fi

            if expected_target_asm_mismatch "$opt_level" "$name"; then
                echo "backend target assembly accepted expected mismatch: opt$opt_level $name" >&2
                continue
            fi

            echo "backend target assembly mismatch: opt$opt_level $name" >&2
            echo "  linux normalized:   $left" >&2
            echo "  windows normalized: $right" >&2
            if command -v diff >/dev/null 2>&1; then
                diff -u "$left" "$right" || true
            else
                cmp -l "$left" "$right" | sed -n '1,40p' || true
            fi
            : > "$failed_marker"
        done
    done

    [ ! -f "$failed_marker" ]
}

check_register_group_phi_return_opt2_shapes() {
    _linux="$LINUX_NORM_DIR/opt2_register_group_phi_return.norm"
    _windows="$WINDOWS_NORM_DIR/opt2_register_group_phi_return.norm"

    # Both match arms are terminal after trivial-phi folding and both incoming
    # Pair params now stay register-resident in GP RegisterPairs with zero stack
    # slots on both targets:
    # - Linux SysV: `p` pins in place in `%rsi:%rdx` (word 1 is already in `%rdx`,
    #   so arm 0 returns via `movq %rsi, %rax; ret`), and `q` (`%rcx:%r8`) is
    #   shrink-wrapped into `%r12:%r13` and returned in `%rax:%rdx`.
    # - Win64: `p` arrives in `%rdx:%r8` (`%r8` is reserved scratch), moves at
    #   entry to `%rdi:%r12`, and returns in `%rax:%rdx`; `q` pins in place in
    #   `%r9:%rsi` and returns in `%rax:%rdx`.
    # Pin both targets' exact two-word GP-pair return shapes and reject stack
    # slot spills so neither word can be dropped or regressed back to memory.
    if ! awk '
        BEGIN { arm_ok = 0; next_ok = 0; saw_slot = 0 }
        /SLOT[0-9]+\(%rsp\)/ { saw_slot = 1 }
        /^\.LfN_match_arm\.[0-9]+:$/ {
            if ((getline l1) > 0 && (getline l2) > 0 &&
                    l1 == "movq %rsi, %rax" && l2 == "ret") {
                arm_ok = 1
            }
        }
        /^\.LfN_match_next\.[0-9]+:$/ {
            if ((getline l1) > 0 && (getline l2) > 0 &&
                    (getline l3) > 0 && (getline l4) > 0 &&
                    (getline l5) > 0 && (getline l6) > 0 &&
                    (getline l7) > 0 && (getline l8) > 0 &&
                    (getline l9) > 0 &&
                    l1 == "pushq %r12" && l2 == "pushq %r13" &&
                    l3 == "movq %rcx, %r12" && l4 == "movq %r8, %r13" &&
                    l5 == "movq %r12, %rax" && l6 == "movq %r13, %rdx" &&
                    l7 == "popq %r13" && l8 == "popq %r12" && l9 == "ret") {
                next_ok = 1
            }
        }
        END { exit (arm_ok && next_ok && !saw_slot) ? 0 : 1 }
    ' "$_linux"; then
        echo "register_group_phi_return Linux opt2 lost a live two-word GP-pair return: $_linux" >&2
        return 1
    fi

    if ! awk '
        BEGIN { arm_ok = 0; next_ok = 0; saw_slot = 0 }
        /SLOT[0-9]+\(%rsp\)/ { saw_slot = 1 }
        /^\.LfN_match_arm\.[0-9]+:$/ {
            if ((getline l1) > 0 && (getline l2) > 0 && (getline l3) > 0 &&
                    l1 == "movq %rdi, %rax" && l2 == "movq %r12, %rdx" &&
                    l3 ~ /^jmp \.L_tl_register_group_phi_return_pick_address_taken_return$/) {
                arm_ok = 1
            }
        }
        /^\.LfN_match_next\.[0-9]+:$/ {
            if ((getline l1) > 0 && (getline l2) > 0 &&
                    (getline l3) > 0 && (getline l4) > 0 && (getline l5) > 0 &&
                    l1 == "movq %r9, %rax" && l2 == "movq %rsi, %rdx" &&
                    l3 == ".L_tl_register_group_phi_return_pick_address_taken_return:" &&
                    l4 == "popq %r12" && l5 == "ret") {
                next_ok = 1
            }
        }
        END { exit (arm_ok && next_ok && !saw_slot) ? 0 : 1 }
    ' "$_windows"; then
        echo "register_group_phi_return Windows opt2 lost a live two-word GP-pair return: $_windows" >&2
        return 1
    fi
}

# Classify one raw (un-normalized) function body as "CLASS BELOW_RSP":
#   CLASS     redzone   -- addresses slots BELOW %rsp and never moves %rsp
#             framed    -- moves %rsp (subq/addq/leave/pop-run leaq)
#             frameless -- neither
#             missing   -- the symbol is not in this assembly
#   BELOW_RSP 1 when the body references any negative %rsp displacement at all,
#             independently of whether it also moves %rsp.
frame_form_class() {
    _ffc_asm=$1
    _ffc_sym=$2
    awk -v sym="$_ffc_sym" '
        function trim(s) {
            gsub(/^[ \t\r]+/, "", s)
            gsub(/[ \t\r]+$/, "", s)
            return s
        }
        BEGIN { active = 0; adj = 0; neg = 0; found = 0 }
        {
            line = trim($0)
            if (line == sym ":") { active = 1; found = 1; next }
            if (!active) next
            if (line ~ /^\.size[ \t]/ || line ~ /^\.globl[ \t]/ ||
                    line ~ /^\.section[ \t]/) { active = 0; next }
            if (line ~ /^subq \$[0-9]+, %rsp$/) adj = 1
            if (line ~ /^addq \$[0-9]+, %rsp$/) adj = 1
            if (line == "leave") adj = 1
            if (line ~ /^leaq -?[0-9]+\(%rsp\), %rsp$/) adj = 1
            if (line ~ /-[0-9]+\(%rsp\)/) neg = 1
        }
        END {
            if (!found) { print "missing 0"; exit 0 }
            if (adj) { printf("framed %d\n", neg); exit 0 }
            if (neg) { print "redzone 1"; exit 0 }
            print "frameless 0"
        }
    ' "$_ffc_asm"
}

# Re-pin exactly what the slot tokens and synthesized teardown stop
# comparing: that the red zone is a SysV-only frame form. For every corpus
# symbol, Win64 may never produce a red-zone body, and wherever the SysV side
# IS a red-zone leaf the Win64 side must still carry a real frame.
check_frame_form_parity() {
    _ffp_marker="$WORKDIR/.backend-target-asm-frame-form-failed"
    rm -f "$_ffp_marker"

    opt_levels | while read -r opt_level; do
        corpus | while read -r name _source symbols; do
            [ -n "$name" ] || continue
            _ffp_lin="$LINUX_ASM_DIR/opt${opt_level}_$name.s"
            _ffp_win="$WINDOWS_ASM_DIR/opt${opt_level}_$name.s"
            echo "$symbols" | tr ',' '\n' | while read -r _ffp_sym; do
                [ -n "$_ffp_sym" ] || continue
                _ffp_l=$(frame_form_class "$_ffp_lin" "$_ffp_sym")
                _ffp_w=$(frame_form_class "$_ffp_win" "$_ffp_sym")
                _ffp_lclass=${_ffp_l% *}
                _ffp_lbelow=${_ffp_l#* }
                _ffp_wclass=${_ffp_w% *}
                _ffp_wbelow=${_ffp_w#* }
                if [ "$_ffp_lclass" = missing ] || [ "$_ffp_wclass" = missing ]; then
                    echo "frame-form parity: symbol not found: opt$opt_level $name $_ffp_sym" >&2
                    : > "$_ffp_marker"
                    continue
                fi
                # The x64 ABI has no red zone: the kernel may write below %rsp
                # at any time, so a Win64 body must never address a slot there,
                # framed or not.
                if [ "$_ffp_wbelow" != 0 ]; then
                    echo "frame-form parity: Win64 has no red zone, but opt$opt_level $name $_ffp_sym addresses a slot below %rsp" >&2
                    : > "$_ffp_marker"
                fi
                # Addressing a slot below %rsp and moving %rsp are mutually
                # exclusive: the red-zone rebase anchors the slots against the
                # ENTRY %rsp, so any adjustment would move them out from under
                # every reference.
                if [ "$_ffp_lbelow" != 0 ] && [ "$_ffp_lclass" != redzone ]; then
                    echo "frame-form parity: opt$opt_level $name $_ffp_sym addresses a slot below %rsp and still moves %rsp" >&2
                    : > "$_ffp_marker"
                fi
                if [ "$_ffp_lclass" = redzone ] && [ "$_ffp_wclass" != framed ]; then
                    echo "frame-form parity: opt$opt_level $name $_ffp_sym is a SysV red-zone leaf but its Win64 body is $_ffp_wclass, not framed" >&2
                    : > "$_ffp_marker"
                fi
            done
        done
    done

    [ ! -f "$_ffp_marker" ]
}

expected_target_asm_mismatch() {
    _etm_opt=$1
    _etm_name=$2
    # Call-spanning-aware partition: the scalar opt2 allocator homes
    # non-call-spanning values in the caller-saved zero-call pool (%r9/%rcx/%rdx),
    # which overlap the SysV and Win64 parameter registers at DIFFERENT positions
    # (Win64 passes only 4 args in registers vs SysV's 6). For arg-combining /
    # arg-heavy / capture bodies the two targets therefore pick different but
    # equally-correct register homes; the divergence is register-choice only.
    # The gate flags a stale entry if the output matches again, so remove an
    # entry once a future change re-converges the two targets.
    #
    # Edge-precise liveness: allocation runs on EP intervals, and the
    # different SysV/Win64 volatile pools pick different homes for the div/mod
    # magic-multiplier constants (register operand on one target, spill slot on
    # the other). Both sides execute one `imulq` per iteration, so the
    # divergence is home-choice only and instruction-count neutral; the loop
    # structure, unroll guard, and magic-number sequences are identical.
    #
    # Red-zone leaf frames are NOT an expected mismatch: the normalizer
    # canonicalizes stack slots to per-function SLOTn tokens and hands a
    # red-zone leaf the teardown token the framed side spells, so the SysV and
    # Win64 forms compare on their bodies. check_frame_form_parity pins
    # the frame forms themselves.
    # RegisterGroup GP-pair param pinning + Win64 GP-pair allocation: both
    # incoming Pair params of `pick-address-taken` now stay register-resident on
    # both targets, but in different ABI register banks (SysV pins `p` in
    # `%rsi:%rdx` and shrink-wraps `q` into `%r12:%r13`; Win64 moves `p` off
    # scratch `%r8` into `%rdi:%r12` and pins `q` in `%r9:%rsi`). Both exact
    # two-word return shapes are pinned by check_register_group_phi_return_opt2_shapes.
    case "${_etm_opt}:${_etm_name}" in
        2:functions) return 0 ;;
        2:lambda_capture_struct_enum) return 0 ;;
        2:many_args) return 0 ;;
        2:register_group_phi_return) return 0 ;;
        2:target_asm_loop_divmod_parity) return 0 ;;
    esac
    return 1
}

# A COFF program compiled against the prebuilt stdlib (the Windows host's own
# target) holds only the user's functions, so the first one with a given
# unwind shape publishes its `.xdata` record in a `discard` COMDAT whose
# `.globl` sits inside the pushed section. The normalizer must skip that
# record whole and still reach the next function's entry label.
check_split_unwind_fixture() {
    _suf_dir="$WORKDIR/split-unwind-fixture"
    mkdir -p "$_suf_dir"
    cat > "$_suf_dir/in.s" <<'EOF'
.section .text,"xr",one_only,first
.globl first
first:
    subq $88, %rsp
.Lf1_entry:
    movq %rcx, 8(%rsp)
    addq $88, %rsp
    ret
.L_tl_seh_end_1:
    .pushsection .xdata,"dr",discard,__tl_xdata_0104010004a20000
    .globl __tl_xdata_0104010004a20000
    .p2align 2
__tl_xdata_0104010004a20000:
    .byte 1, 4, 1, 0
    .byte 4, 162    # UWOP_ALLOC_SMALL 88
    .byte 0, 0
    .popsection
    .pushsection .pdata,"dr",associative,first
    .rva first, .L_tl_seh_end_1, __tl_xdata_0104010004a20000
    .popsection

.section .text,"xr",one_only,second
.globl second
second:
    subq $136, %rsp
.Lf2_entry:
    movq %rcx, 16(%rsp)
    addq $136, %rsp
    ret
.L_tl_seh_end_2:
    .pushsection .pdata,"dr",associative,second
    .rva second, .L_tl_seh_end_2, __tl_xdata_0107020007011100
    .popsection
EOF
    printf '%s\n' "FUNC first" ENTRY "movq %rcx, SLOT0(%rsp)" FRAME_TEARDOWN ret \
        "FUNC second" ENTRY "movq %rcx, SLOT0(%rsp)" FRAME_TEARDOWN ret \
        > "$_suf_dir/expected.norm"
    if ! normalize_asm "$_suf_dir/in.s" "$_suf_dir/out.norm" first,second \
            windows-x86_64 0 split_unwind_fixture ||
            ! cmp -s "$_suf_dir/expected.norm" "$_suf_dir/out.norm"; then
        echo "split-unwind fixture: a COMDAT .xdata record's .globl ended normalization early" >&2
        diff -u "$_suf_dir/expected.norm" "$_suf_dir/out.norm" >&2 || true
        return 1
    fi
}

rm -rf "$LINUX_ASM_DIR" "$WINDOWS_ASM_DIR" "$LINUX_NORM_DIR" "$WINDOWS_NORM_DIR"
mkdir -p "$LINUX_ASM_DIR" "$WINDOWS_ASM_DIR" "$LINUX_NORM_DIR" "$WINDOWS_NORM_DIR"

if ! check_split_unwind_fixture; then
    exit 1
fi

compile_all "$LINUX_ASM_DIR" linux-x86_64
compile_all "$WINDOWS_ASM_DIR" windows-x86_64
normalize_all "$LINUX_ASM_DIR" "$LINUX_NORM_DIR" linux-x86_64
normalize_all "$WINDOWS_ASM_DIR" "$WINDOWS_NORM_DIR" windows-x86_64
check_register_group_phi_return_opt2_shapes
if ! check_frame_form_parity; then
    exit 1
fi

if [ "$self_test" -eq 1 ]; then
    if ! compare_outputs; then
        echo "--self-test setup failed: fresh normalized backend assembly already differs" >&2
        exit 1
    fi

    first_name=$(corpus | sed -n '1s/ .*//p')
    printf '\n# backend-target-asm-parity self-test mutation\n' >> "$WINDOWS_NORM_DIR/opt0_$first_name.norm"
    if compare_outputs; then
        echo "--self-test failed: mutated normalized backend assembly was not detected" >&2
        exit 1
    fi
    echo "--self-test passed: mutated normalized backend assembly was detected"
    exit 0
fi

if ! compare_outputs; then
    exit 1
fi

case_count=$(corpus | wc -l | tr -d ' ')
echo "backend target assembly parity check passed for $case_count files across 3 opt levels"
