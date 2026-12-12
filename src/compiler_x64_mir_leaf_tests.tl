;; compiler_x64_mir_leaf_tests.tl - Unit, ELF64/COFF64 object, IPRA, and
;; end-to-end native execution parity tests for live typed x86-64 MIR leaf
;; functions (`compiler_x64_mir_leaf.tl`).
(import compiler_abi as abi)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_program_data as data)
(import compiler_backend_program_facts as facts)
(import compiler_backend_scalar as scalar)
(import compiler_backend_state as be_state)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import compiler_ir_text as irt)
(import compiler_ir_types as ir)
(import compiler_lower as lower)
(import compiler_object_layout as layout)
(import compiler_object_archive as archive)
(import compiler_optimize as opt)
(import compiler_profile_state as profile_state)
(import compiler_x64_mir_ipra as mir_ipra)
(import compiler_x64_mir_leaf as mir_leaf)
(import compiler_x64_mir_object as mir_obj)
(import linker_coff_object_reader as coff)
(import linker_elf_object_reader as elf_reader)
(import linker_elf_static as elf_link)
(import linker_elf_static_layout as elf_layout)
(import linker_pe_input as pe_input)
(import stdlib.arena)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as str_i64_map)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)
(import stdlib.vector)
(import (hashmap.hashmap i64 i64) as lmap)
(import (vector.vector i64 core) as i64_vec)

(define (unwrap-object [res : archive.ResultObject]) : archive.Object
  (match res
    [(Ok obj) obj]
    [(Err reason) (io.panic reason)]))

(define (leaf-parity-program-source) : String
  "
(defenum Color
  (Red)
  (Green)
  (Blue))

(define g_cell : i64 41)
(define g_seed : i64 17)
(define g_buf : (Array u8 16) (make-array u8 16))

;; Single-block arithmetic, bitwise, unary, 64-bit immediates
(define (leaf_arith [a : i64] [b : i64]) : i64
  (let [x (+ (* a 3) (- b 7))]
    (let [y (bit-xor (bit-or (bit-and x 0x7fffffff) 0x100000000) (bit-not a))]
      (- (- 0 y) b))))

;; Multi-block diamond with signed/unsigned compares
(define (leaf_diamond [a : i64] [b : i64]) : i64
  (if (< a b)
    (+ (* a 2) b)
    (if (= a b)
      (+ a 99)
      (- a b))))

;; Multi-block loop with backedge and entry arg shuffle
(define (leaf_sum_loop [n : i64] [step : i64]) : i64
  (let [acc : i64 0]
       [i : i64 0]
    (while (< i n)
      (set! acc (+ acc (+ i step)))
      (set! i (+ i 1)))
    acc))

;; Exhaustive enum match (TotalEnumBranch)
(define (leaf_color_code [c : Color]) : i64
  (match c
    [(Red) 11]
    [(Green) 22]
    [(Blue) 33]))

;; Arg permutation / swap / 6-arg with unused param
(define (leaf_sub_swap [a : i64] [b : i64]) : i64
  (- b a))

(define (leaf_six_args [a : i64] [_unused : i64] [c : i64] [d : i64] [e : i64] [f : i64]) : i64
  (+ (- (+ a c) d) (* e f)))

;; Narrow signed and unsigned widths: i8, u8, i16, u16, i32, u32, bool, char
(define (leaf_narrow_i8 [a : i8] [b : i8]) : i8
  (+ (* a (cast 3 : i8)) (- b (cast 5 : i8))))

(define (leaf_narrow_u8_cmp [a : u8] [b : u8]) : bool
  (if (< a b) (not (= a (cast 0 : u8))) false))

(define (leaf_narrow_i16 [a : i16] [b : i16]) : i32
  (+ (cast a : i32) (cast b : i32)))

(define (leaf_narrow_u16 [a : u16] [b : u16]) : u32
  (if (>= a b)
    (cast (- a b) : u32)
    (cast (+ a b) : u32)))

(define (leaf_narrow_i32_u32 [a : i32] [b : u32]) : i64
  (+ (cast a : i64) (cast b : i64)))

(define (leaf_char_check [c : char]) : bool
  (if (>= c 'a') (<= c 'z') false))

(define (leaf_bool_logic [a : bool] [b : bool]) : bool
  (if a (not b) b))

;; Immediate shifts & proven-bounded variable shifts (bit-and mask)
(define (leaf_shifts_imm [x : i64] [u : u64]) : i64
  (let [s1 (shl x 3)]
       [s2 (shr x 2)]
       [s3 (cast (shr u (cast 4 : u64)) : i64)]
    (+ s1 (+ s2 s3))))

(define (leaf_shifts_var [x : i64] [k : i64]) : i64
  (+ (shl x (bit-and k 63)) (shr x (bit-and k 63))))

(define (leaf_shifts_u32 [x : u32] [k : u32]) : u32
  (bit-or
    (shl x (bit-and k (cast 31 : u32)))
    (shr x (bit-and k (cast 31 : u32)))))

;; Select / cmov patterns (branchless min/max/clamp)
(define (leaf_clamp [x : i64] [lo : i64] [hi : i64]) : i64
  (let [a (if (< x lo) lo x)]
    (if (> a hi) hi a)))

;; Load / StorePtr / Gep (const and dynamic index) + Unit mutator
(define (leaf_store_u8 [p : (MutPtr u8)] [idx : i64] [v : u8]) : unit
  (unsafe (ptr-write! (ptr-offset p idx) v)))

(define (leaf_load_u8 [p : (Ptr u8)] [idx : i64]) : u8
  (unsafe (ptr-read (ptr-offset p idx))))

(define (leaf_store_load_i32 [p : (MutPtr i32)] [v : i32]) : i32
  (unsafe
    (ptr-write! p v)
    (ptr-read p)))

;; GlobalAddr access via pointer & direct scalar Global read
(define (leaf_read_global_ptr) : (Ptr i64)
  (unsafe (ptr-cast (ptr-addr-of g_cell) : (Ptr i64))))

(define (leaf_add_global [delta : i64]) : i64
  (unsafe (+ (ptr-read (ptr-cast (ptr-addr-of g_cell) : (Ptr i64))) delta)))

(define (leaf_read_global_val) : i64
  (+ g_cell g_seed))

;; Narrow-int upper-bit soundness: bit-not / mul / narrowing, Select with
;; constant arms, and 2-const compares.
(define (leaf_not_u8_to_bool [x : u8]) : i64
  (if (!= (bit-not x) (cast 0 : u8)) 1 0))

(define (leaf_mul_u8_to_bool [a : u8] [b : u8]) : i64
  (if (!= (* a b) (cast 0 : u8)) 1 0))

(define (leaf_narrow_cast_chain [x : i64]) : i64
  (let [b8 : i8 (cast x : i8)]
       [u16v : u16 (cast b8 : u16)]
       [sel : i8 (if (!= b8 (cast 0 : i8)) (cast -3 : i8) (cast 7 : i8))]
    (+ (cast u16v : i64) (cast sel : i64))))

(define (leaf_const_cmp_and_sel [flag : bool]) : i64
  (let [c1 : i64 (if (= 256 0) 100 0)]
       [c2 : i64 (if (< 1000 2) 200 0)]
       [c3 : i64 (if (= 256 256) 5 0)]
       [s1 : u8 (if flag (cast 255 : u8) (cast 2 : u8))]
    (+ (+ c1 c2) (+ c3 (cast s1 : i64)))))

;; 1-block self-loop (must not crash OOB or jump over arg shuffle).
(define (leaf_spin_self_loop [a : i64] [b : i64]) : i64
  (while true
    (set! a (+ a b)))
  a)

;; Compacted-symbol (>16 char) function referenced by address (GlobalAddr).
(define (leaf_compact_target_function_addr [x : i64]) : i64
  (+ (* x 2) 3))

(define (leaf_take_compact_fn_addr [x : i64]) : i64
  (let [f leaf_compact_target_function_addr]
    (f x)))

;; Uncompacted crypto prefix must stay excluded from MIR even if compacted.
(define (stdlib_crypto_leaf_excluded_fn [x : i64]) : i64
  (+ x 1))

;; Caller that exercises all leaf functions (and benefits from IPRA)
(define (main) : i64
  (let [s (unsafe (ptr-read (ptr-cast (ptr-addr-of g_seed) : (Ptr i64))))]
    (let [r1 (+ (leaf_arith s 29) (leaf_arith (+ s 1) 31))]
         [r2 (+ (leaf_diamond s 9) (+ (leaf_diamond s s) (leaf_diamond (+ s 12) 4)))]
         [r3 (+ (leaf_sum_loop 10 s) (leaf_sum_loop 12 (+ s 1)))]
         [r4 (+ (leaf_color_code (Red)) (+ (leaf_color_code (Green)) (leaf_color_code (Blue))))]
         [r5 (+ (leaf_sub_swap s 25) (+ (leaf_six_args s 999 2 3 4 5) (leaf_six_args 1 888 s 3 4 5)))]
         [r6 (cast (leaf_narrow_i8 (cast (- 0 s) : i8) (cast 10 : i8)) : i64)]
         [r7 : i64 (if (leaf_narrow_u8_cmp (cast (+ s 180) : u8) (cast 250 : u8))
                       (if (leaf_narrow_u8_cmp (cast 250 : u8) (cast (+ s 180) : u8)) 0 1)
                       0)]
         [r8 (cast (leaf_narrow_i16 (cast (- 0 300) : i16) (cast (+ s 1000) : i16)) : i64)]
         [r9 (cast (leaf_narrow_u16 (cast (+ s 50000) : u16) (cast 10000 : u16)) : i64)]
         [r10 (leaf_narrow_i32_u32 (cast (- 0 s) : i32) (cast 3000000000 : u32))]
         [r11 : i64 (if (leaf_char_check 'm')
                        (if (leaf_char_check 'Z')
                          0
                          (if (leaf_bool_logic true false) 7 0))
                        0)]
         [r12 (+ (leaf_shifts_imm (- 0 64) (cast (+ s 256) : u64)) (+ (leaf_shifts_var s 67) (cast (leaf_shifts_u32 (cast 0x12345678 : u32) (cast (+ s 18) : u32)) : i64)))]
         [r13 (+ (leaf_clamp (- 0 s) 0 10) (+ (leaf_clamp 5 0 10) (leaf_clamp (+ s 80) 0 10)))]
         [r14 (let [p : (MutPtr u8) (unsafe (ptr-cast (ptr-addr-of g_buf) : (MutPtr u8)))]
                (leaf_store_u8 p 3 (cast 0xab : u8))
                (cast (leaf_load_u8 (unsafe (ptr-cast p : (Ptr u8))) 3) : i64))]
         [r15 (let [slot : i32 (cast 0 : i32)]
                (cast (leaf_store_load_i32 (unsafe (ptr-addr-of slot)) (cast -12345 : i32)) : i64))]
         [r16 (+ (unsafe (ptr-read (leaf_read_global_ptr))) (+ (leaf_add_global s) (leaf_read_global_val)))]
         [r17 (+ (+ (leaf_not_u8_to_bool (cast 255 : u8)) (* (leaf_not_u8_to_bool (cast 254 : u8)) 11))
                 (+ (leaf_mul_u8_to_bool (cast 16 : u8) (cast 16 : u8))
                    (* (leaf_mul_u8_to_bool (cast 15 : u8) (cast 17 : u8)) 13)))]
         [r18 (+ (+ (leaf_narrow_cast_chain 256) (leaf_narrow_cast_chain (- 0 1)))
                 (+ (leaf_const_cmp_and_sel true) (leaf_const_cmp_and_sel false)))]
         [r19 (+ (leaf_take_compact_fn_addr s) (stdlib_crypto_leaf_excluded_fn s))]
      (when (= s 999999) (return (leaf_spin_self_loop s 1)))
      (let [sum (+ r1 (+ r2 (+ r3 (+ r4 (+ r5 (+ r6 (+ r7 (+ r8 (+ r9 (+ r10 (+ r11 (+ r12 (+ r13 (+ r14 (+ r15 (+ r16 (+ r17 (+ r18 r19))))))))))))))))))]
        (bit-and sum 127)))))
")

(define (run-and-exit-code [bin-path : (& str)]) : i64
  (match (process.run
    (process.command (string.copy bin-path) (process.args-empty)))
    [(OkProcessOutput out) out.status]
    [(ErrProcessOutput err) (io.panic (process.error-message err))]))

(define (entry-arg-moves!
  [b : (&mut mir_obj.MirFnBuilder)]
  [fn-abi : abi.CompilerRegTargetAbi]
  [params : (& ir.CompilerIrParamSeq)]
  [refs : (& (__tl_dyn-array bool))]
  [regs : (& (__tl_dyn-array i64))]) : bool
  (let
    [no-slots : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (mir_leaf.emit-entry-moves!
      b
      fn-abi
      params
      refs
      regs
      (& no-slots)
      (& no-slots)
      (& no-slots)
      (& no-slots)
      0
      0)))

;; One parallel move `dst <- src`, kind 0 = GP reg, 1 = rsp slot offset.
(define (par-mv [dk : i64] [dv : i64] [sk : i64] [sv : i64]) : i64
  (bit-or (bit-or (shl dk 30) (shl dv 20)) (bit-or (shl sk 10) sv)))

;; Runs a parallel move set through `emit-par-loc-moves!` and replays the
;; emitted MIR on a model machine: every register `r` starts as `1000 + r`
;; and every stack slot at byte offset `o` as `2000 + o`. Succeeds only when
;; every destination ends with its source's initial value.
(define (par-moves-correct?
  [moves : (& (__tl_dyn-array i64))]
  [cnt : i64]
  [free-mask : i64]) : bool
  (let
    [dk (__tl_make-array i64 cnt)]
    [dv (__tl_make-array i64 cnt)]
    [sk (__tl_make-array i64 cnt)]
    [sk0 (__tl_make-array i64 cnt)]
    [sv (__tl_make-array i64 cnt)]
    [regs (__tl_make-array i64 16)]
    [slots (__tl_make-array i64 64)]
    [b (mir_obj.mir-fn-builder-new)]
    (for [i (iterator.range 0 cnt)]
      (let
        [m : i64 (array-ref moves i)]
        (set! (array-ref dk i) (shr m 30))
        (set! (array-ref dv i) (bit-and (shr m 20) 1023))
        (set! (array-ref sk i) (bit-and (shr m 10) 1023))
        (set! (array-ref sk0 i) (array-ref sk i))
        (set! (array-ref sv i) (bit-and m 1023))))
    (for [r (iterator.range 0 16)]
      (set! (array-ref regs r) (+ 1000 r)))
    (for [o (iterator.range 0 64)]
      (set! (array-ref slots o) (+ 2000 (* o 8))))
    (unless
      (mir_leaf.emit-par-loc-moves!
        (&mut b)
        cnt
        (& dk)
        (& dv)
        (&mut sk)
        (& sv)
        free-mask)
      (return false))
    (for [k (iterator.range 0 b.instrs.len)]
      (let
        [ins : mir_obj.MirInstr (array-ref b.instrs.slots k)]
        [op : i64 (cast ins.op : i64)]
        [d : i64 (cast ins.dst : i64)]
        [s1 : i64 (cast ins.src1 : i64)]
        [s2 : i64 (cast ins.src2 : i64)]
        (cond
          [(= op mir_obj.mir-op-mov-rr)
            (set! (array-ref regs d) (array-ref regs s1))]
          [(and (= op mir_obj.mir-op-load) (= s1 abi.compiler-reg-id-rsp))
            (set! (array-ref regs d) (array-ref slots (/ ins.imm 8)))]
          [(and (= op mir_obj.mir-op-store-r) (= s1 abi.compiler-reg-id-rsp))
            (set! (array-ref slots (/ ins.imm 8)) (array-ref regs s2))]
          [else (return false)])))
    (for [i (iterator.range 0 cnt)]
      (let
        [want : i64
          (if (= (array-ref sk0 i) 0)
            (+ 1000 (array-ref sv i))
            (+ 2000 (array-ref sv i)))]
        [got : i64
          (if (= (array-ref dk i) 0)
            (array-ref regs (array-ref dv i))
            (array-ref slots (/ (array-ref dv i) 8)))]
        (when (!= want got) (return false))))
    true))

(test
  mir-leaf-par-moves-scratch-never-clobbers-a-placed-destination
  ;; Call sites free every call-clobbered register, arg registers included.
  ;; rax=0 rcx=1 rdx=2 rbx=3 rsi=6 rdi=7 r8..r15=8..15.
  (let
    [linux-free : i64 0x0fc7]
    [win-free : i64 0x0f07]
    ;; (a) SysV 8-arg call: args 0-5 placed from callee-saved homes, arg 6
    ;; (rsp+0) from a spill slot needs a scratch while arg 7's source is rax;
    ;; the first scratch past busy rax is the already-placed rcx (arg 3).
    [linux-call : (__tl_dyn-array i64)
      (__tl_make-array
        (par-mv 0 7 0 3)
        (par-mv 0 6 0 12)
        (par-mv 0 2 0 13)
        (par-mv 0 1 0 14)
        (par-mv 0 8 0 15)
        (par-mv 0 9 0 10)
        (par-mv 1 0 1 48)
        (par-mv 1 8 0 0))]
    ;; (b) Direct tail call swapping two incoming stack params (a
    ;; stack<->stack cycle needs two scratches) while param 3 stays in rcx.
    [tail-swap : (__tl_dyn-array i64)
      (__tl_make-array (par-mv 0 1 0 1) (par-mv 1 40 1 48) (par-mv 1 48 1 40))]
    ;; (c) Win64 Platform call: arg 0 placed in rcx, arg 4 (rsp+32) from a
    ;; spill slot needs a scratch while arg 5's (rsp+40) source is rax.
    [win-call : (__tl_dyn-array i64)
      (__tl_make-array (par-mv 0 1 0 3) (par-mv 1 32 1 64) (par-mv 1 40 0 0))]
    (test.assert-true
      (par-moves-correct? (& linux-call) 8 linux-free)
      "SysV call stack-arg scratch must not clobber placed arg register rcx")
    (test.assert-true
      (par-moves-correct? (& tail-swap) 3 linux-free)
      "tail-call stack swap scratches must not clobber self-placed rcx")
    (test.assert-true
      (par-moves-correct? (& win-call) 3 win-free)
      "Win64 stack-arg scratch must not clobber placed arg register rcx")))

;; Assembles one Win64 MIR function whose prologue comes from the live
;; `emit-prologue!` and returns its decoded UNWIND_INFO: version/flags,
;; prologue size, code-slot count, frame byte, then each 16-bit code slot.
(define (win64-prologue-unwind
  [saved : (& (Array i64 8))]
  [saved-cnt : i64]
  [sub-bytes : i64]) : i64_vec.Vec
  (let
    [sink (mir_obj.mir-data-sink-new true false)]
    [b (mir_obj.mir-fn-builder-new)]
    [out : i64_vec.Vec (i64_vec.new)]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_leaf.emit-prologue! (&mut b) true saved saved-cnt sub-bytes true)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-ret
      0
      0
      0
      0
      0
      0
      0
      0)
    (mir_obj.mir-fn-builder-commit! sink "seh_fn" false false 1 (& b))
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [obj
        (unwrap-object (mir_obj.mir-object-unit-assemble-windows (& ou) false))]
      [bytes (& obj.bytes)]
      [x : i64 -1]
      (for [i (iterator.range 0 (layout.compiler-object-layout-u16-at bytes 2))]
        (when
          (string.is-string-prefix-at bytes ".xdata" (+ 20 (* i 40)))
          (set!
            x
            (layout.compiler-object-layout-u32-at bytes (+ 20 (+ (* i 40) 20))))))
      (test.assert-true (>= x 0) "Win64 MIR object must carry .xdata")
      (for [k (iterator.range 0 4)]
        (i64_vec.push-ref!
          (&mut out)
          (layout.compiler-object-layout-u8-at bytes (+ x k))))
      (for [k
        (iterator.range 0 (layout.compiler-object-layout-u8-at bytes (+ x 2)))]
        (i64_vec.push-ref!
          (&mut out)
          (layout.compiler-object-layout-u16-at bytes (+ x (+ 4 (* k 2))))))
      out)))

(define (assert-unwind
  [got : (& i64_vec.Vec)]
  [want : (& (__tl_dyn-array i64))]
  [cnt : i64]
  [what : (& str)]) : unit
  (test.assert-i64-eq (i64_vec.len got) cnt (string.copy what))
  (for [k (iterator.range 0 cnt)]
    (test.assert-i64-eq
      (i64_vec.get got k -1)
      (array-ref want k)
      (string.copy what))))

(test
  mir-leaf-win64-prologue-xdata-unwind-codes
  ;; Code slot = offset | (op | info << 4) << 8, in reverse prologue order.
  ;; UWOP_PUSH_NONVOL=0 (info=reg), UWOP_ALLOC_LARGE=1, UWOP_ALLOC_SMALL=2.
  (let
    [saved : (Array i64 8) (make-array i64 8)]
    (set! (array-ref saved 0) abi.compiler-reg-id-rbx)
    (set! (array-ref saved 1) abi.compiler-reg-id-r12)
    (set! (array-ref saved 2) abi.compiler-reg-id-rsi)
    ;; push rbx (1 byte) / push r12 (2) / push rsi (1) / sub $40,%rsp (4).
    (let
      [got (win64-prologue-unwind (& saved) 3 40)]
      [want : (__tl_dyn-array i64)
        (__tl_make-array
          1
          8
          4
          0
          (bit-or 8 (shl (bit-or 2 (shl 4 4)) 8))
          (bit-or 4 (shl (shl 6 4) 8))
          (bit-or 3 (shl (shl 12 4) 8))
          (bit-or 1 (shl (shl 3 4) 8)))]
      (assert-unwind
        (& got)
        (& want)
        8
        "Win64 pushes + small alloc unwind codes"))
    (set! (array-ref saved 1) abi.compiler-reg-id-r15)
    ;; push rbx (1) / push r15 (2) / movl $8192,%eax (5) / call __chkstk (5)
    ;; / sub %rax,%rsp (3): one ALLOC_LARGE (8192 / 8 in the next slot) at
    ;; the end of the 16-byte prologue.
    (let
      [got (win64-prologue-unwind (& saved) 2 8192)]
      [want : (__tl_dyn-array i64)
        (__tl_make-array
          1
          16
          4
          0
          (bit-or 16 (shl 1 8))
          1024
          (bit-or 3 (shl (shl 15 4) 8))
          (bit-or 1 (shl (shl 3 4) 8)))]
      (assert-unwind (& got) (& want) 8 "Win64 __chkstk unwind codes"))))

(test
  mir-leaf-entry-arg-move-cycles
  ;; 2-cycle: rdi(7) -> rsi(6), rsi(6) -> rdi(7)
  (let
    [params-arr (__tl_make-array ir.CompilerIrParam 2)]
    [refs (__tl_make-array bool 2)]
    [regs (__tl_make-array i64 2)]
    [b (mir_obj.mir-fn-builder-new)]
    (set!
      (array-ref params-arr 0)
      (ir.CompilerIrParam.Param "a" (ast.AstType.I64) 0))
    (set!
      (array-ref params-arr 1)
      (ir.CompilerIrParam.Param "b" (ast.AstType.I64) 1))
    (set! (array-ref refs 0) true)
    (set! (array-ref refs 1) true)
    (set! (array-ref regs 0) abi.compiler-reg-id-rsi)
    (set! (array-ref regs 1) abi.compiler-reg-id-rdi)
    (let
      [params (ir.CompilerIrParamSeq params-arr 2)]
      (test.assert-true
        (entry-arg-moves!
          (&mut b)
          (abi.CompilerRegTargetAbi.Linux)
          (& params)
          (& refs)
          (& regs))
        "2-cycle arg move must succeed")
      (test.assert-i64-eq
        b.instrs.len
        3
        "2-cycle must emit exactly 3 moves via a temp register")
      (let
        [clobber (mir_obj.mir-fn-builder-clobber-gp (& b))]
        (test.assert-true
          (!= (bit-and clobber (shl 1 abi.compiler-reg-id-rsi)) 0)
          "2-cycle clobber must include rsi")
        (test.assert-true
          (!= (bit-and clobber (shl 1 abi.compiler-reg-id-rdi)) 0)
          "2-cycle clobber must include rdi")
        (test.assert-true
          (!= (bit-and clobber (shl 1 abi.compiler-reg-id-rax)) 0)
          "2-cycle clobber must include temp reg rax"))))
  ;; 3-cycle: rdi(7) -> rsi(6), rsi(6) -> rdx(2), rdx(2) -> rdi(7)
  (let
    [params-arr (__tl_make-array ir.CompilerIrParam 3)]
    [refs (__tl_make-array bool 3)]
    [regs (__tl_make-array i64 3)]
    [b (mir_obj.mir-fn-builder-new)]
    (set!
      (array-ref params-arr 0)
      (ir.CompilerIrParam.Param "a" (ast.AstType.I64) 0))
    (set!
      (array-ref params-arr 1)
      (ir.CompilerIrParam.Param "b" (ast.AstType.I64) 1))
    (set!
      (array-ref params-arr 2)
      (ir.CompilerIrParam.Param "c" (ast.AstType.I64) 2))
    (set! (array-ref refs 0) true)
    (set! (array-ref refs 1) true)
    (set! (array-ref refs 2) true)
    (set! (array-ref regs 0) abi.compiler-reg-id-rsi)
    (set! (array-ref regs 1) abi.compiler-reg-id-rdx)
    (set! (array-ref regs 2) abi.compiler-reg-id-rdi)
    (let
      [params (ir.CompilerIrParamSeq params-arr 3)]
      (test.assert-true
        (entry-arg-moves!
          (&mut b)
          (abi.CompilerRegTargetAbi.Linux)
          (& params)
          (& refs)
          (& regs))
        "3-cycle arg move must succeed")
      (test.assert-i64-eq
        b.instrs.len
        4
        "3-cycle must emit exactly 4 moves via a temp register"))))

(test
  mir-leaf-ipra-summary-hook
  (let
    [scc-needs (__tl_make-array bool 1)]
    [scc-gp (__tl_make-array i64 1)]
    [scc-xmm (__tl_make-array i64 1)]
    [scc-fail (__tl_make-array bool 1)]
    [fn-seen (__tl_make-array bool 1)]
    [has-tail (__tl_make-array bool 1)]
    [syms-cell (__tl_make-array (str_i64_map.with-capacity 2))]
    [scc-id (__tl_make-array i64 1)]
    [known (__tl_make-array bool 1)]
    [gp (__tl_make-array i64 1)]
    [xmm (__tl_make-array i64 1)]
    (set! (array-ref scc-needs 0) true)
    (let
      [ctx
        (unsafe
          (mir_ipra.mir-ipra-stream-fold-ctx-new
            (__tl_array-data scc-needs)
            (__tl_array-data scc-gp)
            (__tl_array-data scc-xmm)
            (__tl_array-data scc-fail)
            (__tl_array-data fn-seen)
            (__tl_array-data has-tail)
            (__tl_array-data syms-cell)
            (__tl_array-data scc-id)
            (__tl_array-data known)
            (__tl_array-data gp)
            (__tl_array-data xmm)))]
      (mir_ipra.mir-ipra-record-function-summary! ctx 0 0 0x0041 0 false)
      (test.assert-true (array-ref fn-seen 0) "fn-seen must be marked true")
      (test.assert-i64-eq
        (array-ref scc-gp 0)
        0x0041
        "exact GP clobber mask must be recorded")
      (test.assert-i64-eq
        (array-ref scc-xmm 0)
        0
        "XMM clobber mask must stay 0")
      (test.assert-true
        (not (array-ref scc-fail 0))
        "fail-closed must stay false"))))

(test
  mir-leaf-linux-elf64-and-windows-coff64-object-and-execution-parity
  (let
    [src (leaf-parity-program-source)]
    ;; 1. Linux ELF64 MIR build vs legacy text-asm build + native execution parity.
    (let
      [mir-elf-bytes : String ""]
      [txt-elf-bytes : String ""]
      (match (backend.compiler-backend-lower-source-for-target
        (string.copy (& src))
        (be_state.CompilerBackendTarget.Linux))
        [(Ok prog spans owner)
          (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
            [(Program opt-prog opt-spans)
              (let
                [pools (ast.ast-node-pool-reader-context-current)]
                [ps (profile_state.compiler-profile-state-new)]
                [bs-mir
                  (be_state.compiler-backend-state-new
                    (ci.intern-compat-state-capture-active))]
                (be_state.compiler-backend-state-set-opt-level! bs-mir 2)
                (be_state.compiler-backend-state-set-closed-link! bs-mir true)
                (let
                  [mir-out
                    (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                      bs-mir
                      pools
                      opt-prog
                      (be_state.CompilerBackendTarget.Linux)
                      (be_state.CompilerBackendMode.Scalar)
                      opt-spans
                      true
                      false
                      ps)
                      [(Ok u) u]
                      [(Err _) (io.panic "linux mir object emit failed")])]
                  [fn-count
                    (mir_obj.mir-object-unit-function-count (& mir-out))]
                  [assembled
                    (unwrap-object
                      (mir_obj.mir-object-unit-assemble (& mir-out) false))]
                  (test.assert-true
                    (> fn-count 0)
                    "Linux -O2 MirObjectUnit must emit leaf functions directly via MIR")
                  (test.assert-true
                    (not
                      (string.contains (& mir-out.legacy-asm) "leaf_sum_loop:"))
                    "MIR-emitted leaf_sum_loop must bypass legacy text assembly")
                  ;; Verify ELF64 STT_FUNC + non-zero size for MIR-emitted leaf functions.
                  (let
                    [elf-arr
                      (buf.to-array
                        (buf.from-string (string.copy (& assembled.bytes))))]
                    [req
                      (elf_reader.ElfReadRequest
                        (elf_reader.ElfIdentity 1 2)
                        (elf_reader.default-limits))]
                    (match (elf_reader.read-object (& elf-arr) (& req))
                      [(ReadObject elf-obj)
                        (let
                          [found-func : i64 0]
                          (for [i
                            (iterator.range 0 (array-length elf-obj.symbols))]
                            (let
                              [sym (& (array-ref elf-obj.symbols i))]
                              [is-global?
                                (match (& sym.binding)
                                  [(Global) true]
                                  [_ false])]
                              [is-func?
                                (match (& sym.symbol-type)
                                  [(FunctionSymbol) true]
                                  [_ false])]
                              (when
                                (and
                                  is-global?
                                  is-func?
                                  (> sym.size (cast 0 : u64)))
                                (+= found-func 1))))
                          (test.assert-true
                            (>= found-func fn-count)
                            "ELF64 symbol table must carry STB_GLOBAL STT_FUNC non-zero sizes for MIR functions"))]
                      [(ReadFailed _) (io.panic "ELF64 object read failed")]))
                  (set! mir-elf-bytes assembled.bytes)
                  (lower.compiler-lower-arena-state-release!
                    (lower.compiler-lower-state-arenas owner))))])]
        [(Err diag) (io.panic (deref diag).message)])
      (match (backend.compiler-backend-lower-source-for-target
        (string.copy (& src))
        (be_state.CompilerBackendTarget.Linux))
        [(Ok prog spans owner)
          (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
            [(Program opt-prog opt-spans)
              (let
                [pools (ast.ast-node-pool-reader-context-current)]
                [ps (profile_state.compiler-profile-state-new)]
                [bs-txt
                  (be_state.compiler-backend-state-new
                    (ci.intern-compat-state-capture-active))]
                (be_state.compiler-backend-state-set-opt-level! bs-txt 2)
                (be_state.compiler-backend-state-set-closed-link! bs-txt true)
                (let
                  [txt-out
                    (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                      bs-txt
                      pools
                      opt-prog
                      (be_state.CompilerBackendTarget.Linux)
                      (be_state.CompilerBackendMode.Scalar)
                      opt-spans
                      true
                      false
                      ps)
                      [(Ok s) s]
                      [(Err _) (io.panic "linux legacy text emit failed")])]
                  [assembled
                    (unwrap-object
                      (linux_asm.assemble-linux-x64-object (& txt-out) false))]
                  (set! txt-elf-bytes assembled.bytes)
                  (lower.compiler-lower-arena-state-release!
                    (lower.compiler-lower-state-arenas owner))))])]
        [(Err _) (io.panic "linux legacy lower failed")])
      ;; Link both ELF64 objects to native executables and assert identical exit codes.
      (let
        [_mk (fs.mkdir-status "target")]
        [_mk2 (fs.mkdir-status "target/exp")]
        [_mk3 (fs.mkdir-status "target/exp/c260-live-mir-leaf")]
        [mir-obj-path "target/exp/c260-live-mir-leaf/leaf_parity_mir.o"]
        [txt-obj-path "target/exp/c260-live-mir-leaf/leaf_parity_txt.o"]
        [mir-bin "target/exp/c260-live-mir-leaf/leaf_parity_mir.bin"]
        [txt-bin "target/exp/c260-live-mir-leaf/leaf_parity_txt.bin"]
        (match (io.try-write-file
          mir-obj-path
          (buf.str-as-bytes (& mir-elf-bytes)))
          [(OkIoUnit) unit]
          [(ErrIoUnit e) (io.panic (io.error-message e))])
        (match (io.try-write-file
          txt-obj-path
          (buf.str-as-bytes (& txt-elf-bytes)))
          [(OkIoUnit) unit]
          [(ErrIoUnit e) (io.panic (io.error-message e))])
        (match (elf_link.link
          mir-obj-path
          ""
          mir-bin
          (elf_link.compiler-link-origins)
          true)
          [(Linked) unit]
          [(Failed f) (io.panic f.message)])
        (match (elf_link.link
          txt-obj-path
          ""
          txt-bin
          (elf_link.compiler-link-origins)
          true)
          [(Linked) unit]
          [(Failed f) (io.panic f.message)])
        (when
          (cfg linux true false)
          (let
            [mir-rc (run-and-exit-code mir-bin)]
            [txt-rc (run-and-exit-code txt-bin)]
            (test.assert-i64-eq
              mir-rc
              txt-rc
              "MIR native binary exit code must match legacy text-asm binary exit code")))
        (let
          [_rm1 (fs.remove-file-status mir-bin)]
          [_rm2 (fs.remove-file-status txt-bin)]
          [_rm3 (fs.remove-file-status mir-obj-path)]
          [_rm4 (fs.remove-file-status txt-obj-path)]
          unit)))
    ;; 2. Windows COFF64 MIR build (both default .text and COMDAT function-sections).
    (for [fn-sec (iterator.range 0 2)]
      (match (backend.compiler-backend-lower-source-for-target
        (string.copy (& src))
        (be_state.CompilerBackendTarget.Windows))
        [(Ok prog spans owner)
          (let
            [pools (ast.ast-node-pool-reader-context-current)]
            [ps (profile_state.compiler-profile-state-new)]
            [bs-win
              (be_state.compiler-backend-state-new
                (ci.intern-compat-state-capture-active))]
            (be_state.compiler-backend-state-set-opt-level! bs-win 2)
            (be_state.compiler-backend-state-set-function-sections!
              bs-win
              fn-sec)
            (let
              [win-out
                (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                  bs-win
                  pools
                  prog
                  (be_state.CompilerBackendTarget.Windows)
                  (be_state.CompilerBackendMode.Scalar)
                  spans
                  false
                  false
                  ps)
                  [(Ok u) u]
                  [(Err _) (io.panic "windows mir object emit failed")])]
              [fn-count (mir_obj.mir-object-unit-function-count (& win-out))]
              [assembled
                (unwrap-object
                  (mir_obj.mir-object-unit-assemble (& win-out) false))]
              (test.assert-true
                (>= fn-count 15)
                "Windows -O2 MirObjectUnit must emit leaf functions directly via MIR")
              (test.assert-true
                (> (string.string-length (& assembled.bytes)) 20)
                "Windows COFF64 object must be non-empty")
              ;; COFF header magic for AMD64 is 0x8664 little-endian: 0x64, 0x86.
              (test.assert-i64-eq
                (cast (string.string-ref (& assembled.bytes) 0) : i64)
                0x64
                "COFF64 machine low byte must be 0x64")
              (test.assert-i64-eq
                (cast (string.string-ref (& assembled.bytes) 1) : i64)
                0x86
                "COFF64 machine high byte must be 0x86")
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas owner))))]
        [(Err _) (io.panic "windows mir lower failed")]))))

(test
  mir-leaf-1block-self-loop-and-o1-parity
  ;; 1. Direct 1-block MIR function ending in `Jmp 0` must assemble cleanly.
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [b (mir_obj.mir-fn-builder-new)]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      8
      mir_obj.mir-alu-add
      abi.compiler-reg-id-rdi
      abi.compiler-reg-id-rsi
      0
      0
      0
      0)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-jmp
      0
      0
      0
      0
      0
      0
      0
      0)
    (mir_obj.mir-fn-builder-commit!
      sink
      "_tl_self_loop_1blk"
      false
      false
      16
      (& b))
    (let
      [obj-unit (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [assembled
        (unwrap-object (mir_obj.mir-object-unit-assemble (& obj-unit) false))]
      (test.assert-i64-eq
        (mir_obj.mir-object-unit-function-count (& obj-unit))
        1
        "1-block self-loop must commit 1 MIR function")
      (test.assert-true
        (> (string.string-length (& assembled.bytes)) 64)
        "1-block self-loop ELF64 object must assemble without OOB")))
  ;; 2. End-to-end `-O1` MIR vs legacy parity + crypto exclusion + narrow Cast->bool.
  (let
    [src (leaf-parity-program-source)]
    [mir-elf-bytes : String ""]
    [txt-elf-bytes : String ""]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-mir
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-mir 1)
              (be_state.compiler-backend-state-set-closed-link! bs-mir true)
              (let
                [mir-out
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bs-mir
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "linux -O1 mir object emit failed")])]
                [fn-count (mir_obj.mir-object-unit-function-count (& mir-out))]
                [assembled
                  (unwrap-object
                    (mir_obj.mir-object-unit-assemble (& mir-out) false))]
                (test.assert-true
                  (>= fn-count 10)
                  "Linux -O1 MirObjectUnit must emit leaf functions directly via MIR")
                (test.assert-true
                  (not
                    (string.contains
                      (& mir-out.legacy-asm)
                      "leaf_not_u8_to_bool:"))
                  "leaf_not_u8_to_bool must route through MIR at -O1")
                (test.assert-true
                  (not
                    (string.contains
                      (& mir-out.legacy-asm)
                      "leaf_spin_self_loop:"))
                  "1-block self-loop must route through MIR cleanly at -O1")
                (set! mir-elf-bytes assembled.bytes)
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)])
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-txt
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-txt 1)
              (be_state.compiler-backend-state-set-closed-link! bs-txt true)
              (let
                [txt-out
                  (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                    bs-txt
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok s) s]
                    [(Err _) (io.panic "linux -O1 legacy text emit failed")])]
                [assembled
                  (unwrap-object
                    (linux_asm.assemble-linux-x64-object (& txt-out) false))]
                (set! txt-elf-bytes assembled.bytes)
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err _) (io.panic "linux -O1 legacy lower failed")])
    (let
      [_mk (fs.mkdir-status "target")]
      [_mk2 (fs.mkdir-status "target/exp")]
      [_mk3 (fs.mkdir-status "target/exp/c260-live-mir-leaf")]
      [mir-obj-path "target/exp/c260-live-mir-leaf/leaf_o1_mir.o"]
      [txt-obj-path "target/exp/c260-live-mir-leaf/leaf_o1_txt.o"]
      [mir-bin "target/exp/c260-live-mir-leaf/leaf_o1_mir.bin"]
      [txt-bin "target/exp/c260-live-mir-leaf/leaf_o1_txt.bin"]
      (match (io.try-write-file
        mir-obj-path
        (buf.str-as-bytes (& mir-elf-bytes)))
        [(OkIoUnit) unit]
        [(ErrIoUnit e) (io.panic (io.error-message e))])
      (match (io.try-write-file
        txt-obj-path
        (buf.str-as-bytes (& txt-elf-bytes)))
        [(OkIoUnit) unit]
        [(ErrIoUnit e) (io.panic (io.error-message e))])
      (match (elf_link.link
        mir-obj-path
        ""
        mir-bin
        (elf_link.compiler-link-origins)
        true)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)])
      (match (elf_link.link
        txt-obj-path
        ""
        txt-bin
        (elf_link.compiler-link-origins)
        true)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)])
      (when
        (cfg linux true false)
        (let
          [mir-rc (run-and-exit-code mir-bin)]
          [txt-rc (run-and-exit-code txt-bin)]
          (test.assert-i64-eq
            mir-rc
            txt-rc
            "-O1 MIR native binary exit code must match -O1 legacy binary exit code")))
      (let
        [_rm1 (fs.remove-file-status mir-bin)]
        [_rm2 (fs.remove-file-status txt-bin)]
        [_rm3 (fs.remove-file-status mir-obj-path)]
        [_rm4 (fs.remove-file-status txt-obj-path)]
        unit))))

(test
  mir-leaf-ir-cast-to-bool-and-2const-cmp-and-1blk-loop
  ;; Build an IR program directly to exercise:
  ;; (a) `Cast (U8) (Bool)` after `UnOp BitNot` on `u8` (255 -> 0, 254 -> 1)
  ;; (b) 2-const `BinOp Eq (I64 256) (I64 0) (Bool)` (must use width 8, not width 1)
  ;; (c) `Select` with constant narrow arms
  ;; (d) 1-block self-loop with arg shuffle (`bcount` splits to 2 so `Jump` skips shuffle)
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [pools (ast.ast-node-pool-reader-context-current)]
    [ps (profile_state.compiler-profile-state-new)]
    [bs-mir
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    (be_state.compiler-backend-state-set-opt-level! bs-mir 2)
    (let
      [f-cast-name (ci.intern "ir_cast_u8_bool")]
      [f-cmp-name (ci.intern "ir_two_const_cmp")]
      [f-loop-name (ci.intern "ir_1blk_shuffle_loop")]
      [f-main-name (ci.intern "main")]
      [l0 (ir.compiler-ir-label "entry")]
      [l1 (ir.compiler-ir-label "t")]
      [l2 (ir.compiler-ir-label "f")]
      ;; fn ir_cast_u8_bool(x: u8) -> i64:
      ;;   v1 = bit-not(v0) : u8
      ;;   v2 = cast(v1 : u8 -> bool)
      ;;   branch v2 ? t : f
      [pb1 (ir.compiler-ir-param-builder-with-capacity 1)]
      [ib1a (ir.compiler-ir-instr-builder-with-capacity 3)]
      [ib1b (ir.compiler-ir-instr-builder-with-capacity 1)]
      [ib1c (ir.compiler-ir-instr-builder-with-capacity 1)]
      [bb1 (ir.compiler-ir-block-builder-with-capacity 3)]
      ;; fn ir_two_const_cmp() -> i64:
      ;;   v0 = (256 == 0) : bool
      ;;   v1 = select(v0, 100, 7) : i64
      ;;   ret v1
      [ib2 (ir.compiler-ir-instr-builder-with-capacity 3)]
      [bb2 (ir.compiler-ir-block-builder-with-capacity 1)]
      ;; fn ir_1blk_shuffle_loop(a: i64, b: i64) -> i64:
      ;;   v2 = b - a; v0 = v2; jump entry
      [pb3 (ir.compiler-ir-param-builder-with-capacity 2)]
      [ib3 (ir.compiler-ir-instr-builder-with-capacity 3)]
      [bb3 (ir.compiler-ir-block-builder-with-capacity 1)]
      ;; fn main() -> i64: call ir_cast_u8_bool(255) + 10*ir_cast_u8_bool(254) + ir_two_const_cmp()
      ;; Expected: 0 + 10 + 7 = 17!
      [ib4 (ir.compiler-ir-instr-builder-with-capacity 7)]
      [bb4 (ir.compiler-ir-block-builder-with-capacity 1)]
      [fn-arr (__tl_make-array ir.CompilerIrFunction 4)]
      (ir.compiler-ir-param-builder-push!
        (&mut pb1)
        (ir.CompilerIrParam.Param "x" (ast.AstType.U8) 0))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib1a)
        (ir.CompilerIrInstr.UnOp
          1
          (ir.CompilerIrUnOp.BitNot)
          (ir.CompilerIrValue.Var 0)
          (ast.AstType.U8)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib1a)
        (ir.CompilerIrInstr.Cast
          2
          (ir.CompilerIrValue.Var 1)
          (ast.AstType.U8)
          (ast.AstType.Bool)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib1a)
        (ir.CompilerIrInstr.Branch (ir.CompilerIrValue.Var 2) l1 l2))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib1b)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.I64 1))))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib1c)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.I64 0))))
      (ir.compiler-ir-block-builder-push!
        (&mut bb1)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib1a)))
      (ir.compiler-ir-block-builder-push!
        (&mut bb1)
        (ir.CompilerIrBlock.Block l1 (ir.compiler-ir-instr-builder-to-seq ib1b)))
      (ir.compiler-ir-block-builder-push!
        (&mut bb1)
        (ir.CompilerIrBlock.Block l2 (ir.compiler-ir-instr-builder-to-seq ib1c)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib2)
        (ir.CompilerIrInstr.BinOp
          0
          (ir.CompilerIrBinOp.Eq)
          (ir.CompilerIrValue.I64 256)
          (ir.CompilerIrValue.I64 0)
          (ast.AstType.Bool)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib2)
        (ir.ir-instr-select
          1
          (ir.CompilerIrValue.Var 0)
          (ir.CompilerIrValue.I64 100)
          (ir.CompilerIrValue.I64 7)
          0
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib2)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.Var 1))))
      (ir.compiler-ir-block-builder-push!
        (&mut bb2)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib2)))
      (ir.compiler-ir-param-builder-push!
        (&mut pb3)
        (ir.CompilerIrParam.Param "a" (ast.AstType.I64) 0))
      (ir.compiler-ir-param-builder-push!
        (&mut pb3)
        (ir.CompilerIrParam.Param "b" (ast.AstType.I64) 1))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib3)
        (ir.CompilerIrInstr.BinOp
          2
          (ir.CompilerIrBinOp.Sub)
          (ir.CompilerIrValue.Var 1)
          (ir.CompilerIrValue.Var 0)
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib3)
        (ir.CompilerIrInstr.Mov 0 (ir.CompilerIrValue.Var 2) (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib3)
        (ir.CompilerIrInstr.Jump l0))
      (ir.compiler-ir-block-builder-push!
        (&mut bb3)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib3)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.Call
          0
          f-cast-name
          (ir.CompilerIrCallArgs.One (ir.CompilerIrValue.I64 255))
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.Call
          1
          f-cast-name
          (ir.CompilerIrCallArgs.One (ir.CompilerIrValue.I64 254))
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.BinOp
          2
          (ir.CompilerIrBinOp.Mul)
          (ir.CompilerIrValue.Var 1)
          (ir.CompilerIrValue.I64 10)
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.Call
          3
          f-cmp-name
          (ir.CompilerIrCallArgs.Nil)
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.BinOp
          4
          (ir.CompilerIrBinOp.Add)
          (ir.CompilerIrValue.Var 0)
          (ir.CompilerIrValue.Var 2)
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.BinOp
          5
          (ir.CompilerIrBinOp.Add)
          (ir.CompilerIrValue.Var 4)
          (ir.CompilerIrValue.Var 3)
          (ast.AstType.I64)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib4)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.Var 5))))
      (ir.compiler-ir-block-builder-push!
        (&mut bb4)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib4)))
      (set!
        (array-ref fn-arr 0)
        (ir.CompilerIrFunction.Function
          f-cast-name
          (ir.compiler-ir-param-builder-to-seq pb1)
          (ast.AstType.I64)
          3
          (ir.compiler-ir-block-builder-to-list bb1)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (set!
        (array-ref fn-arr 1)
        (ir.CompilerIrFunction.Function
          f-cmp-name
          (ir.compiler-ir-param-seq-empty)
          (ast.AstType.I64)
          2
          (ir.compiler-ir-block-builder-to-list bb2)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (set!
        (array-ref fn-arr 2)
        (ir.CompilerIrFunction.Function
          f-loop-name
          (ir.compiler-ir-param-builder-to-seq pb3)
          (ast.AstType.I64)
          3
          (ir.compiler-ir-block-builder-to-list bb3)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (set!
        (array-ref fn-arr 3)
        (ir.CompilerIrFunction.Function
          f-main-name
          (ir.compiler-ir-param-seq-empty)
          (ast.AstType.I64)
          6
          (ir.compiler-ir-block-builder-to-list bb4)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (let
        [prog
          (ir.CompilerIrProgram.Program
            (ir.compiler-ir-global-seq-empty)
            (ir.CompilerIrFunctionSeq fn-arr 4)
            (ir.compiler-ir-extern-seq-empty)
            (ir.CompilerIrReturnStorageAuthority.None))]
        [mir-out
          (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
            bs-mir
            pools
            prog
            (be_state.CompilerBackendTarget.Linux)
            (be_state.CompilerBackendMode.Scalar)
            (ir.compiler-source-spans-empty)
            true
            false
            ps)
            [(Ok u) u]
            [(Err _) (io.panic "direct IR mir emit failed")])]
        [assembled
          (unwrap-object (mir_obj.mir-object-unit-assemble (& mir-out) false))]
        (test.assert-i64-eq
          (mir_obj.mir-object-unit-function-count (& mir-out))
          3
          "all 3 leaf IR functions (cast->bool, 2-const cmp, 1-block loop) must emit via MIR")
        (let
          [_mk (fs.mkdir-status "target")]
          [_mk2 (fs.mkdir-status "target/exp")]
          [_mk3 (fs.mkdir-status "target/exp/c260-live-mir-leaf")]
          [obj-path "target/exp/c260-live-mir-leaf/leaf_ir_regress.o"]
          [bin-path "target/exp/c260-live-mir-leaf/leaf_ir_regress.bin"]
          (match (io.try-write-file
            obj-path
            (buf.str-as-bytes (& assembled.bytes)))
            [(OkIoUnit) unit]
            [(ErrIoUnit e) (io.panic (io.error-message e))])
          (match (elf_link.link
            obj-path
            ""
            bin-path
            (elf_link.compiler-link-origins)
            true)
            [(Linked) unit]
            [(Failed f) (io.panic f.message)])
          (when
            (cfg linux true false)
            (let
              [rc (run-and-exit-code bin-path)]
              (test.assert-i64-eq
                rc
                17
                "Cast u8->bool after bit-not (255->0, 254->1) + 2-const cmp (256==0 -> false) must yield 17")))
          (let
            [_rm1 (fs.remove-file-status bin-path)]
            [_rm2 (fs.remove-file-status obj-path)]
            unit))))))

(define (leaf-folding-program-source) : String
  "
(define g_seed : i64 17)
(define g_mask_a : i64 0x0f0f0f0f0f0f0f0f)
(define g_mask_b : i64 0x00ff00ff00ff00ff)
(define g_mask_c : i64 0x3333333333333333)

(defstruct FoldRec
  (a i32)
  (b u32)
  (c i64)
  (d i64)
  (e i64)
  (f i64)
  (g i32)
  (h i32))

;; Exercises Gep+Load+Cast, Gep+Load+Alu, BitAnd 0xffffffff/0xff/0xffff,
;; and redundant 32-bit extension elision.
(define (leaf_fold_fields [r : (& FoldRec)]) : i64
  (let [a : i64 (cast r.a : i64)]
       [b : i64 (cast (bit-and r.b (cast 0x1f : u32)) : i64)]
       [lo : i64 (bit-and r.c 0xffffffff)]
       [by : i64 (bit-and r.d 0xff)]
       [hw : i64 (bit-and r.e 0xffff)]
       [x : i64 (bit-xor a r.f)]
    (+ (+ (+ x b) lo) (+ by hw))))

;; Exercises Gep+Load+Cmp+Branch (both imm and reg, signed and unsigned).
(define (leaf_fold_cmp [r : (& FoldRec)] [lim : i32]) : i64
  (if (<= r.a (cast 0 : i32))
    1
    (if (>= r.g lim)
      2
      (if (< lim r.h)
        3
        4))))

;; Exercises Global scalar memory-operand ALU (`andq sym(%rip), %reg`).
(define (leaf_global_alu [x : i64] [y : i64]) : i64
  (let [a (bit-and x g_mask_a)]
       [b (bit-and y g_mask_b)]
       [c (bit-and (+ x y) g_mask_c)]
       [d (bit-xor (bit-and (shl x 3) g_mask_a) (bit-and (shr y 2) g_mask_b))]
    (+ (+ a b) (+ c d))))

;; Exercises SIB indexed Gep+Load and Gep+Store.
(define (leaf_sib_mem [p : (MutPtr i64)] [idx : i64] [v : i64]) : i64
  (unsafe
    (let [q (ptr-offset p idx)]
      (ptr-write! q (+ v 7))
      (let [v1 (ptr-read q)]
           [q2 (ptr-offset p (+ idx 1))]
        (ptr-write! q2 (+ v1 11))
        (+ v1 (ptr-read q2))))))

;; Exercises contiguous zero-store coalescing (48 bytes -> xorps + 3x movups).
(define (leaf_zero_rec) : FoldRec
  (FoldRec (cast 0 : i32) (cast 0 : u32) 0 0 0 0 (cast 0 : i32) (cast 0 : i32)))

(define (main) : i64
  (let [s (unsafe (ptr-read (ptr-cast (ptr-addr-of g_seed) : (Ptr i64))))]
    (when (= s 999999)
      (set! g_mask_a (+ g_mask_a 1))
      (set! g_mask_b (+ g_mask_b 1))
      (set! g_mask_c (+ g_mask_c 1)))
    (let [z : FoldRec (leaf_zero_rec)]
         [z2 : FoldRec (leaf_zero_rec)]
         [r : FoldRec (FoldRec (cast s : i32) (cast (+ s 38) : u32) (+ s 0x100000000) (+ s 0x1234) (+ s 0x10002) (+ s 10) (cast 3 : i32) (cast 9 : i32))]
         [buf : (Array i64 8) (make-array i64 8)]
         [p : (MutPtr i64) (unsafe (ptr-cast (__tl_array-data buf) : (MutPtr i64)))]
         [f1 (+ (leaf_fold_fields (& r)) (leaf_fold_fields (& z2)))]
         [f2 (+ (leaf_fold_cmp (& r) (cast 4 : i32)) (leaf_fold_cmp (& z) (cast 4 : i32)))]
         [f4 (+ (leaf_global_alu (+ s 0x11111111) (+ s 0x22222222))
                (leaf_global_alu (+ s 0x33333333) (+ s 0x44444444)))]
         [f5 (+ (leaf_sib_mem p 1 (+ s 15)) (leaf_sib_mem p 3 (+ s 25)))]
         [zsum (+ (+ (cast z.a : i64) z.c) (+ z.d (+ z.e (+ z.f (+ (cast z.g : i64) (cast z.h : i64))))))]
      (bit-and (+ (+ f1 f2) (+ (+ f4 f5) zsum)) 127))))
")

(test
  mir-leaf-codegen-folding-and-zero-coalesce-parity
  ;; Verify mir-pack-disp-imm / unpack round-trip and clobber-xmm tracking.
  (let
    [packed-neg (mir_obj.mir-pack-disp-imm -16 -1)]
    [packed-pos (mir_obj.mir-pack-disp-imm 0x128 0)]
    (test.assert-i64-eq
      (mir_obj.mir-unpack-disp packed-neg)
      -16
      "negative disp unpack")
    (test.assert-i64-eq
      (mir_obj.mir-unpack-imm packed-neg 8)
      -1
      "negative imm64 unpack")
    (test.assert-i64-eq
      (mir_obj.mir-unpack-disp packed-pos)
      0x128
      "positive disp unpack")
    (test.assert-i64-eq
      (mir_obj.mir-unpack-imm packed-pos 4)
      0
      "zero imm32 unpack"))
  (let
    [b (mir_obj.mir-fn-builder-new)]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-xorps-zero
      16
      0
      4
      0
      0
      0
      0
      0)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-store-xmm
      16
      0
      0
      7
      4
      0
      0
      0)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-ret
      0
      0
      0
      0
      0
      0
      0
      0)
    (test.assert-i64-eq
      (mir_obj.mir-fn-builder-clobber-gp (& b))
      0
      "xorps+movups must not clobber GP")
    (test.assert-i64-eq
      (mir_obj.mir-fn-builder-clobber-xmm (& b))
      16
      "xorps %xmm4 must report xmm4 clobber bit"))
  ;; End-to-end compile (Linux ELF64 + Windows COFF64) and execution parity vs legacy -O2.
  (let
    [src (leaf-folding-program-source)]
    [mir-elf-bytes : String ""]
    [txt-elf-bytes : String ""]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-mir
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-mir 2)
              (be_state.compiler-backend-state-set-closed-link! bs-mir true)
              (let
                [mir-lin
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bs-mir
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "linux mir folding emit failed")])]
                [fn-cnt (mir_obj.mir-object-unit-function-count (& mir-lin))]
                [obj-lin
                  (unwrap-object
                    (mir_obj.mir-object-unit-assemble (& mir-lin) false))]
                (test.assert-true
                  (>= fn-cnt 5)
                  "all 5 leaf folding/coalesce functions must emit via MIR")
                (let
                  [has-xorps : bool false]
                  [has-alu-sym : bool false]
                  [has-cmp-m : bool false]
                  (for [i (iterator.range 0 mir-lin.fn-instrs.len)]
                    (let
                      [op : i64
                        (cast (array-ref mir-lin.fn-instrs.slots i).op : i64)]
                      (when
                        (= op mir_obj.mir-op-xorps-zero)
                        (set! has-xorps true))
                      (when
                        (= op mir_obj.mir-op-alu-rm-sym)
                        (set! has-alu-sym true))
                      (when
                        (or
                          (= op mir_obj.mir-op-cmp-mr)
                          (= op mir_obj.mir-op-cmp-mi))
                        (set! has-cmp-m true))))
                  (test.assert-true
                    has-xorps
                    "leaf_zero_rec must trigger SSE zero-store coalescing")
                  (test.assert-true
                    has-alu-sym
                    "leaf_global_alu must trigger Global memory-operand ALU")
                  (test.assert-true
                    has-cmp-m
                    "leaf_fold_cmp must trigger Gep+Load+Cmp folding"))
                (set! mir-elf-bytes obj-lin.bytes)
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)])
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-txt
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-txt 2)
              (be_state.compiler-backend-state-set-closed-link! bs-txt true)
              (let
                [txt-out
                  (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                    bs-txt
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok b) b]
                    [(Err _) (io.panic "linux legacy folding emit failed")])]
                [obj-txt
                  (unwrap-object
                    (linux_asm.assemble-linux-x64-object (& txt-out) false))]
                (set! txt-elf-bytes obj-txt.bytes)
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)])
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Windows))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-win
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-win 2)
              (let
                [mir-win
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bs-win
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Windows)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "windows mir folding emit failed")])]
                [obj-win
                  (unwrap-object
                    (mir_obj.mir-object-unit-assemble (& mir-win) false))]
                (test.assert-true
                  (> (string.string-length (& obj-win.bytes)) 64)
                  "Windows COFF64 object with folding+xorps/movups must assemble")
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)])
    (let
      [_mk (fs.mkdir-status "target")]
      [_mk2 (fs.mkdir-status "target/exp")]
      [_mk3 (fs.mkdir-status "target/exp/c260-live-mir-leaf")]
      [mir-obj-path "target/exp/c260-live-mir-leaf/leaf_fold_mir.o"]
      [txt-obj-path "target/exp/c260-live-mir-leaf/leaf_fold_txt.o"]
      [mir-bin "target/exp/c260-live-mir-leaf/leaf_fold_mir.bin"]
      [txt-bin "target/exp/c260-live-mir-leaf/leaf_fold_txt.bin"]
      (match (io.try-write-file
        mir-obj-path
        (buf.str-as-bytes (& mir-elf-bytes)))
        [(OkIoUnit) unit]
        [(ErrIoUnit e) (io.panic (io.error-message e))])
      (match (io.try-write-file
        txt-obj-path
        (buf.str-as-bytes (& txt-elf-bytes)))
        [(OkIoUnit) unit]
        [(ErrIoUnit e) (io.panic (io.error-message e))])
      (match (elf_link.link
        mir-obj-path
        ""
        mir-bin
        (elf_link.compiler-link-origins)
        true)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)])
      (match (elf_link.link
        txt-obj-path
        ""
        txt-bin
        (elf_link.compiler-link-origins)
        true)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)])
      (when
        (cfg linux true false)
        (let
          [mir-rc (run-and-exit-code mir-bin)]
          [txt-rc (run-and-exit-code txt-bin)]
          (test.assert-i64-eq
            mir-rc
            txt-rc
            "folded MIR binary exit code must match legacy -O2")))
      (let
        [_rm1 (fs.remove-file-status mir-bin)]
        [_rm2 (fs.remove-file-status txt-bin)]
        [_rm3 (fs.remove-file-status mir-obj-path)]
        [_rm4 (fs.remove-file-status txt-obj-path)]
        unit))))

(test
  mir-framed-calls-phi-alloc-tailcall-and-win64-seh-parity
  (let
    [src
      "(define g_counter : i64 5)
(define (cold-helper [x : i64]) (:cold) : i64
  (set! g_counter (+ g_counter x))
  (+ g_counter 1))
(define (sum8 [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [f : i64] [g : i64] [h : i64]) (:cold) : i64
  (+ (+ (+ a b) (+ c d)) (+ (+ e f) (+ g h))))
(define (tail-swap8 [n : i64] [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [f : i64] [g : i64]) : i64
  (if (<= n 0)
    (sum8 a b c d e f g 3)
    (tail-swap8 (- n 1) b c d e f g a)))
(define (phi-loop [n : i64]) (:cold) : i64
  (let [a : i64 1] [b : i64 2] [i : i64 0]
    (while (< i n)
      (let [na : i64 b] [nb : i64 (+ a b)]
        (set! a na)
        (set! b nb)
        (set! i (+ i 1))))
    (if (= (bit-and a 1) 0) (+ a 3) (+ b 1))))
(define (mutate-ptr [p : (&mut i64)] [delta : i64]) (:cold) : i64
  (let [cur : i64 (deref p)]
    (set! (deref p) (+ cur delta))
    (deref p)))
(define (alloc-and-call [x : i64]) (:cold) : i64
  (let [local : i64 x]
    (let [r : i64 (mutate-ptr (&mut local) 7)]
      (+ r local))))
(define (seven) (:cold) : i64 7)
(define (call-thunk [f : (-> i64)] [x : i64]) (:cold) : i64 (+ (f) x))
(define (pass-fn [x : i64]) (:cold) : i64 (call-thunk seven x))
(define (live-across-calls [x : i64]) : i64
  (let [a : i64 (+ x 1)]
    [b : i64 (+ x 2)]
    [c : i64 (+ x 3)]
    [d : i64 (+ x 4)]
    [e : i64 (+ x 5)]
    [f : i64 (+ x 6)]
    [r1 : i64 (cold-helper a)]
    [r2 : i64 (tail-swap8 3 a b c d e f r1)]
    [r3 : i64 (phi-loop 6)]
    [r4 : i64 (alloc-and-call b)]
    [r5 : i64 (pass-fn c)]
    (bit-and (+ r1 (+ r2 (+ r3 (+ r4 (+ r5 (+ c (+ d (+ e f)))))))) 127)))
(define (main) : i64
  (live-across-calls 4))
"]
    (for [opt-lvl (iterator.range 1 3)]
      (let
        [mir-elf-bytes : String ""]
        [txt-elf-bytes : String ""]
        (match (backend.compiler-backend-lower-source-for-target
          (string.copy (& src))
          (be_state.CompilerBackendTarget.Linux))
          [(Ok prog spans owner)
            (match (opt.optimize-program-with-spans-and-level
              (& prog)
              spans
              opt-lvl)
              [(Program opt-prog opt-spans)
                (let
                  [pools (ast.ast-node-pool-reader-context-current)]
                  [ps (profile_state.compiler-profile-state-new)]
                  [bs-mir
                    (be_state.compiler-backend-state-new
                      (ci.intern-compat-state-capture-active))]
                  (be_state.compiler-backend-state-set-opt-level!
                    bs-mir
                    opt-lvl)
                  (let
                    [mir-lin
                      (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                        bs-mir
                        pools
                        opt-prog
                        (be_state.CompilerBackendTarget.Linux)
                        (be_state.CompilerBackendMode.Scalar)
                        opt-spans
                        true
                        false
                        ps)
                        [(Ok u) u]
                        [(Err _) (io.panic "linux mir framed emit failed")])]
                    [fn-cnt
                      (mir_obj.mir-object-unit-function-count (& mir-lin))]
                    [obj-mir
                      (unwrap-object
                        (mir_obj.mir-object-unit-assemble (& mir-lin) false))]
                    (if (= opt-lvl 1)
                      (test.assert-true
                        (>= fn-cnt 6)
                        "framed/calling/phi/alloc/tailcall functions must route through -O1 MIR")
                      (test.assert-i64-eq
                        fn-cnt
                        0
                        "-O2 keeps framed/calling functions on the legacy path"))
                    (set! mir-elf-bytes obj-mir.bytes)
                    (lower.compiler-lower-arena-state-release!
                      (lower.compiler-lower-state-arenas owner))))])]
          [(Err diag) (io.panic (deref diag).message)])
        (match (backend.compiler-backend-lower-source-for-target
          (string.copy (& src))
          (be_state.CompilerBackendTarget.Linux))
          [(Ok prog spans owner)
            (match (opt.optimize-program-with-spans-and-level
              (& prog)
              spans
              opt-lvl)
              [(Program opt-prog opt-spans)
                (let
                  [pools (ast.ast-node-pool-reader-context-current)]
                  [ps (profile_state.compiler-profile-state-new)]
                  [bs-txt
                    (be_state.compiler-backend-state-new
                      (ci.intern-compat-state-capture-active))]
                  (be_state.compiler-backend-state-set-opt-level!
                    bs-txt
                    opt-lvl)
                  (let
                    [txt-out
                      (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                        bs-txt
                        pools
                        opt-prog
                        (be_state.CompilerBackendTarget.Linux)
                        (be_state.CompilerBackendMode.Scalar)
                        opt-spans
                        true
                        false
                        ps)
                        [(Ok b) b]
                        [(Err _) (io.panic "linux legacy framed emit failed")])]
                    [obj-txt
                      (unwrap-object
                        (linux_asm.assemble-linux-x64-object (& txt-out) false))]
                    (set! txt-elf-bytes obj-txt.bytes)
                    (lower.compiler-lower-arena-state-release!
                      (lower.compiler-lower-state-arenas owner))))])]
          [(Err diag) (io.panic (deref diag).message)])
        (match (backend.compiler-backend-lower-source-for-target
          (string.copy (& src))
          (be_state.CompilerBackendTarget.Windows))
          [(Ok prog spans owner)
            (match (opt.optimize-program-with-spans-and-level
              (& prog)
              spans
              opt-lvl)
              [(Program opt-prog opt-spans)
                (let
                  [pools (ast.ast-node-pool-reader-context-current)]
                  [ps (profile_state.compiler-profile-state-new)]
                  [bs-win
                    (be_state.compiler-backend-state-new
                      (ci.intern-compat-state-capture-active))]
                  (be_state.compiler-backend-state-set-opt-level!
                    bs-win
                    opt-lvl)
                  (let
                    [mir-win
                      (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                        bs-win
                        pools
                        opt-prog
                        (be_state.CompilerBackendTarget.Windows)
                        (be_state.CompilerBackendMode.Scalar)
                        opt-spans
                        true
                        false
                        ps)
                        [(Ok u) u]
                        [(Err _) (io.panic "windows mir framed emit failed")])]
                    [win-cnt
                      (mir_obj.mir-object-unit-function-count (& mir-win))]
                    [obj-win
                      (unwrap-object
                        (mir_obj.mir-object-unit-assemble (& mir-win) false))]
                    (test.assert-true
                      (if (= opt-lvl 1)
                        (>= win-cnt 6)
                        (= win-cnt 0))
                      "Win64 framed/calling fns route through MIR at -O1 only")
                    (test.assert-true
                      (string.contains (& obj-win.bytes) ".pdata")
                      "Win64 framed COFF64 must emit .pdata")
                    (test.assert-true
                      (string.contains (& obj-win.bytes) ".xdata")
                      "Win64 framed COFF64 must emit .xdata")
                    (lower.compiler-lower-arena-state-release!
                      (lower.compiler-lower-state-arenas owner))))])]
          [(Err diag) (io.panic (deref diag).message)])
        (when
          (cfg linux true false)
          (let
            [_mk (fs.mkdir-status "target")]
            [_mk2 (fs.mkdir-status "target/exp")]
            [_mk3 (fs.mkdir-status "target/exp/c288")]
            [mir-o "target/exp/c288/framed_mir.o"]
            [txt-o "target/exp/c288/framed_txt.o"]
            [mir-bin "target/exp/c288/framed_mir.bin"]
            [txt-bin "target/exp/c288/framed_txt.bin"]
            (match (io.try-write-file
              mir-o
              (buf.str-as-bytes (& mir-elf-bytes)))
              [(OkIoUnit) unit]
              [(ErrIoUnit e) (io.panic (io.error-message e))])
            (match (io.try-write-file
              txt-o
              (buf.str-as-bytes (& txt-elf-bytes)))
              [(OkIoUnit) unit]
              [(ErrIoUnit e) (io.panic (io.error-message e))])
            (match (elf_link.link
              mir-o
              ""
              mir-bin
              (elf_link.compiler-link-origins)
              true)
              [(Linked) unit]
              [(Failed f) (io.panic f.message)])
            (match (elf_link.link
              txt-o
              ""
              txt-bin
              (elf_link.compiler-link-origins)
              true)
              [(Linked) unit]
              [(Failed f) (io.panic f.message)])
            (let
              [mir-rc (run-and-exit-code mir-bin)]
              [txt-rc (run-and-exit-code txt-bin)]
              (test.assert-i64-eq
                mir-rc
                txt-rc
                "framed/calling MIR binary exit code must match legacy"))
            (let
              [_r1 (fs.remove-file-status mir-bin)]
              [_r2 (fs.remove-file-status txt-bin)]
              [_r3 (fs.remove-file-status mir-o)]
              [_r4 (fs.remove-file-status txt-o)]
              unit)))))))

(defstruct MirFnShape
  (found bool)
  (jmp-only-blocks i64)
  (addr-arith i64)
  (calls i64))

;; Describe the MIR function of `u` whose symbol contains `needle`: its blocks
;; that only `jmp`, its add/lea instructions and its direct calls.
(define (unit-fn-shape [u : (& mir_obj.MirObjectUnit)] [needle : (& str)]) : MirFnShape
  (let
    [shape : MirFnShape (MirFnShape false 0 0 0)]
    (for [fi (iterator.range 0 u.fn-units.len)]
      (let
        [bstart : i64 (array-ref u.fn-units.slots fi).block-start]
        [bcount : i64 (array-ref u.fn-units.slots fi).block-count]
        [istart : i64 (array-ref u.fn-units.slots fi).instr-start]
        [ilen : i64 (array-ref u.fn-units.slots fi).instr-len]
        (when
          (string.contains (& (array-ref u.fn-units.slots fi).symbol) needle)
          (set! shape.found true)
          (for [bi (iterator.range 0 bcount)]
            (let
              [k : i64 (+ bstart bi)]
              [lo : i64 (array-ref u.fn-block-starts.slots k)]
              [hi : i64
                (if (< (+ bi 1) bcount)
                  (array-ref u.fn-block-starts.slots (+ k 1))
                  (+ istart ilen))]
              (when
                (and
                  (= (- hi lo) 1)
                  (=
                    (cast (array-ref u.fn-instrs.slots lo).op : i64)
                    mir_obj.mir-op-jmp))
                (+= shape.jmp-only-blocks 1))))
          (for [ii (iterator.range istart (+ istart ilen))]
            (let
              [op : i64 (cast (array-ref u.fn-instrs.slots ii).op : i64)]
              (when
                (or
                  (= op mir_obj.mir-op-alu-ri)
                  (= op mir_obj.mir-op-alu-rr)
                  (= op mir_obj.mir-op-lea-idx))
                (+= shape.addr-arith 1))
              (when (= op mir_obj.mir-op-call-sym) (+= shape.calls 1)))))))
    shape))

;; The shape of function `needle` of `src`, built for Linux at `opt-lvl`.
(define (src-fn-shape [src : (& str)] [opt-lvl : i64] [needle : (& str)]) : MirFnShape
  (match (backend.compiler-backend-lower-source-for-target
    (string.copy src)
    (be_state.CompilerBackendTarget.Linux))
    [(Ok prog spans owner)
      (match (opt.optimize-program-with-spans-and-level (& prog) spans opt-lvl)
        [(Program opt-prog opt-spans)
          (let
            [pools (ast.ast-node-pool-reader-context-current)]
            [ps (profile_state.compiler-profile-state-new)]
            [bs-mir
              (be_state.compiler-backend-state-new
                (ci.intern-compat-state-capture-active))]
            (be_state.compiler-backend-state-set-opt-level! bs-mir opt-lvl)
            (let
              [u
                (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                  bs-mir
                  pools
                  opt-prog
                  (be_state.CompilerBackendTarget.Linux)
                  (be_state.CompilerBackendMode.Scalar)
                  opt-spans
                  true
                  false
                  ps)
                  [(Ok u) u]
                  [(Err _) (io.panic "mir emit failed")])]
              [shape : MirFnShape (unit-fn-shape (& u) needle)]
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas owner))
              shape))])]
    [(Err diag) (io.panic (deref diag).message)]))

(test
  mir-add-index-folds-into-gep-displacement
  ;; `(+ i 3)` used only as the Gep index becomes the load displacement
  ;; (`movzbl 3(%rdi,%rsi)`): no add or lea is left in the function.
  (let
    [src
      "(define g_buf : (Array u8 16) (make-array u8 16))
(define g_seed : i64 3)
(define (gep_add_disp [p : (Ptr u8)] [i : i64]) : u8
  (unsafe (ptr-read (ptr-offset p (+ i 3)))))
(define (apply_gep [f : (-> (Ptr u8) i64 u8)] [p : (Ptr u8)] [i : i64]) (:cold) : u8
  (f p i))
(define (main) : i64
  (let [s (unsafe (ptr-read (ptr-cast (ptr-addr-of g_seed) : (Ptr i64))))]
       [p : (Ptr u8) (unsafe (ptr-cast (ptr-addr-of g_buf) : (Ptr u8)))]
    (cast (apply_gep gep_add_disp p s) : i64)))
"]
    (for [opt-lvl (iterator.range 1 3)]
      (let
        [shape : MirFnShape (src-fn-shape src opt-lvl "gep_add_disp")]
        (test.assert-true shape.found "gep_add_disp must emit via MIR")
        (test.assert-i64-eq
          shape.addr-arith
          0
          "add+gep must fold into the access displacement")))))

;; One typed function and a legacy main. The entry must use the front end's
;; builtin symbol ID, which the IR text reader cannot express.
(define (mixed-phi-object
  [state : be_state.CompilerBackendState]
  [target : be_state.CompilerBackendTarget]) : mir_obj.MirObjectUnit
  (let
    [fns (__tl_make-array ir.CompilerIrFunction 2)]
    (set!
      (array-ref fns 0)
      (irt.func
        "function @ir_phi_edge(a=%0:i64, b=%1:i64) -> i64 vars 3 {
         entry:
           %2 = lt %0, %1 : i64
           branch %2, merge, other
         other:
           jump merge
         merge:
           %0 = phi [%0, entry], [%1, other] : i64
           return %0
         }"))
    (set!
      (array-ref fns 1)
      (ir.CompilerIrFunction.Function
        cbi.compiler-builtin-id-fix-main
        (ir.compiler-ir-param-seq-empty)
        (ast.AstType.I64)
        1
        (irt.blocks "entry:\n  return 0")
        (ir.CompilerIrFunctionAbi.Ordinary)
        false))
    (be_state.compiler-backend-state-set-opt-level! state 1)
    (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
      state
      (ast.ast-node-pool-reader-context-current)
      (ir.CompilerIrProgram.Program
        (ir.compiler-ir-global-seq-empty)
        (ir.CompilerIrFunctionSeq fns 2)
        (ir.compiler-ir-extern-seq-empty)
        (ir.CompilerIrReturnStorageAuthority.None))
      target
      (be_state.CompilerBackendMode.Scalar)
      (ir.compiler-source-spans-empty)
      true
      false
      (profile_state.compiler-profile-state-new))
      [(Ok u) u]
      [(Err diag) (io.panic (deref diag).message)])))

(test
  mir-coalesced-phi-edge-branches-without-trampoline
  ;; The entry -> merge edge moves nothing and branches directly to merge.
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [state
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [u (mixed-phi-object state (be_state.CompilerBackendTarget.Linux))]
    [shape (unit-fn-shape (& u) "ir_phi_edge")]
    (test.assert-true shape.found "ir_phi_edge must emit via -O1 MIR")
    (test.assert-i64-eq
      shape.jmp-only-blocks
      0
      "a coalesced phi edge must not get a jmp-only trampoline")
    (backend.compiler-backend-state-release-final-arenas! state)))

(test
  mir-o1-executable-tail-skips-records
  (cbi.compiler-builtin-initialize-for-parse!)
  (for [i (iterator.range 0 2)]
    (let
      [target : be_state.CompilerBackendTarget
        (if (= i 0)
          (be_state.CompilerBackendTarget.Linux)
          (be_state.CompilerBackendTarget.Windows))]
      [state
        (be_state.compiler-backend-state-new
          (ci.intern-compat-state-capture-active))]
      [stream (be_state.compiler-backend-state-stream-state state)]
      [_closed (be_state.compiler-backend-state-set-closed-link! state true)]
      [u (mixed-phi-object state target)]
      [asm (& u.legacy-asm)]
      (test.assert-i64-eq
        (mir_obj.mir-object-unit-function-count (& u))
        1
        "one typed function")
      (test.assert-true
        (and
          (string.contains asm "\nmain:\n")
          (string.contains asm "\ntl_memcpy:\n")
          (string.contains asm "\n_tl_start:\n"))
        "the fallback body, runtime and startup must all survive the flush")
      ;; A fresh owner table starts at one. Each record walk increments its
      ;; generation once, regardless of the number of chunks in the batch.
      (test.assert-i64-eq
        (unsafe
          (deref (be_state.compiler-backend-stream-state-view stream)).owner-global-generation)
        2
        "only main should enter the record pipeline")
      (match target
        [(be_state.CompilerBackendTarget.Linux)
          (test.assert-true
            (and
              (string.contains asm "js .L_tl_main_stack_protect_abort\n")
              (string.contains asm "movq %rax, %rsp\n    call main\n")
              (not (string.contains asm "# tl-stack-entry")))
            "Linux keeps the guarded stack switch before main")]
        [(be_state.CompilerBackendTarget.Windows)
          (test.assert-true
            (and
              (string.contains asm "call ExitProcess\n    ud2\n.L_tl_seh_end_")
              (string.contains
                asm
                ".pdata,\"dr\",associative,_tl_start\n    .rva _tl_start, ")
              (string.contains asm ".rva .L_tl_main_fiber, ")
              (not (string.contains asm ".seh_proc _tl_start")))
            "Win64 lowers startup unwind records and covers noreturn calls")])
      (backend.compiler-backend-state-release-final-arenas! state))))

;; C288 PR2: checked ops, CopyBytes, Div/Mod and dense switches through MIR.
(define (checked-ops-program-source [oob? : bool]) : String
  (str_cat.str-cat
    "(define (stub-exit [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (stub-exit code))
(unsafe
  (define (stub-oob-at [site : (Ptr i64)] [i : i64] [n : i64])
    (:export-symbol \"tl_oob_abort_at\") : never
    (stub-exit (+ 100 (+ (* i 2) n)))))
(unsafe
  (define (stub-div-at [site : (Ptr i64)] [a : i64] [d : i64])
    (:export-symbol \"tl_div_abort_at\") : never
    (stub-exit (bit-and (+ 50 (+ a d)) 127))))
(defstruct Rec (a i64) (b i64) (c i64) (d u8) (e u16))
(defenum Op (Add) (Sub) (Mul) (Neg) (Nop) (Dup) (Swap) (Halt))
(define (sum-upto [xs : (& (Array i64 16))] [n : i64]) (:cold) : i64
  (let [s : i64 0] [i : i64 0]
    (while (< i n) (set! s (+ s (array-ref (deref xs) i))) (set! i (+ i 1)))
    s))
(define (copy-rec [dst : (MutPtr Rec)] [src : (Ptr Rec)]) (:cold) : unit
  (unsafe (ptr-write! dst (ptr-read src))))
(define (run-ops [ops : (& (Array Op 8))] [n : i64] [a0 : i64]) (:cold) : i64
  (let [a : i64 a0] [k : i64 0]
    (while (< k n)
      (set! a (match (array-ref (deref ops) k)
        [(Add) (+ a k)] [(Sub) (- a k)] [(Mul) (* a k)] [(Neg) (- 0 a)]
        [(Nop) a] [(Dup) (* a 2)] [(Swap) k] [(Halt) 0]))
      (set! k (+ k 1)))
    a))
(define (divs [x : i64] [d : i64] [u : u32] [v : u32] [p : i8] [q : i8]) (:cold) : i64
  (+ (+ (* (/ x d) 1000) (% x d))
     (+ (cast (+ (/ u v) (% u v)) : i64)
        (+ (cast (/ p q) : i64)
           (+ (+ (/ x 7) (% x -7)) (+ (/ x 8) (cast (% (cast x : u64) (cast 10 : u64)) : i64)))))))
(define (main) : i64
  (let [xs : (Array i64 16) (make-array i64 16)] [k : i64 0]
       [ops : (Array Op 8) (array (Add) (Sub) (Mul) (Neg) (Nop) (Dup) (Swap) (Halt))]
       [r1 : Rec (Rec 1 2 3 (cast 4 : u8) (cast 5 : u16))]
       [r2 : Rec (Rec 0 0 0 (cast 0 : u8) (cast 0 : u16))]
    (while (< k 16) (set! (array-ref xs k) (* k 3)) (set! k (+ k 1)))
    (copy-rec (unsafe (ptr-addr-of r2)) (unsafe (ptr-cast (ptr-addr-of r1) : (Ptr Rec))))
    (bit-and (+ (sum-upto (& xs) "
    (if oob?
      "17"
      "16")
    ")
                (+ (+ r2.c (cast r2.e : i64))
                   (+ (run-ops (& ops) 7 5)
                      (divs -123456789 -3 (cast 4000000000 : u32) (cast 7 : u32) (cast -128 : i8) (cast 3 : i8)))))
             127)))
"))

;; Build SRC at LVL through MIR (mir? true) or legacy text, link it, run it on
;; Linux, and return the exit code with stderr appended after a `|`.
(define (checked-ops-build-run
  [src : (& str)]
  [lvl : i64]
  [mir? : bool]
  [min-fns : i64]) : String
  (let
    [bytes : String ""]
    [fns : i64 0]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy src)
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans lvl)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [st
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! st lvl)
              (be_state.compiler-backend-state-set-closed-link! st true)
              (if mir?
                (let
                  [u
                    (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                      st
                      pools
                      opt-prog
                      (be_state.CompilerBackendTarget.Linux)
                      (be_state.CompilerBackendMode.Scalar)
                      opt-spans
                      true
                      false
                      ps)
                      [(Ok u) u]
                      [(Err _) (io.panic "checked-ops mir emit failed")])]
                  (set! fns (mir_obj.mir-object-unit-function-count (& u)))
                  (set!
                    bytes
                    (unwrap-object
                      (mir_obj.mir-object-unit-assemble (& u) false)).bytes))
                (let
                  [txt
                    (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                      st
                      pools
                      opt-prog
                      (be_state.CompilerBackendTarget.Linux)
                      (be_state.CompilerBackendMode.Scalar)
                      opt-spans
                      true
                      false
                      ps)
                      [(Ok s) s]
                      [(Err _) (io.panic "checked-ops text emit failed")])]
                  (set!
                    bytes
                    (unwrap-object
                      (linux_asm.assemble-linux-x64-object (& txt) false)).bytes)))
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas owner)))])]
      [(Err diag) (io.panic (deref diag).message)])
    (when
      (and mir? (= lvl 1))
      (test.assert-true
        (>= fns min-fns)
        "checked-op functions must route through -O1 MIR"))
    (let
      [_mk (fs.mkdir-status "target")]
      [_mk2 (fs.mkdir-status "target/exp")]
      [_mk3 (fs.mkdir-status "target/exp/c288")]
      [obj "target/exp/c288/checked_ops.o"]
      [bin "target/exp/c288/checked_ops.bin"]
      [out : String ""]
      (match (io.try-write-file obj (buf.str-as-bytes (& bytes)))
        [(OkIoUnit) unit]
        [(ErrIoUnit e) (io.panic (io.error-message e))])
      (match (elf_link.link obj "" bin (elf_link.compiler-link-origins) true)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)])
      (when
        (cfg linux true false)
        (match (process.run
          (process.command (string.copy bin) (process.args-empty)))
          [(OkProcessOutput o)
            (set!
              out
              (str_cat.str-cat
                (string.int->string o.status)
                "|"
                (string.copy (& o.stderr))))]
          [(ErrProcessOutput err) (io.panic (process.error-message err))]))
      (let
        [_r1 (fs.remove-file-status bin)]
        [_r2 (fs.remove-file-status obj)]
        out))))

(test
  mir-checked-ops-copy-divmod-switch-execution-parity
  (for [oob (iterator.range 0 2)]
    (let
      [src (checked-ops-program-source (= oob 1))]
      (for [opt-lvl (iterator.range 1 3)]
        (let
          [mir-out (checked-ops-build-run (& src) opt-lvl true 4)]
          [txt-out (checked-ops-build-run (& src) opt-lvl false 0)]
          (test.assert-true
            (string.eq (& mir-out) (& txt-out))
            "MIR checked ops must match legacy exit code and abort diagnostics")
          (when
            (and (= oob 1) (cfg linux true false))
            (test.assert-true
              (string.eq (& mir-out) "148|")
              "MIR out-of-bounds abort must pass (index 16, length 16)")))))
    ;; Win64 COFF64 (plain and COMDAT function sections) must assemble.
    (for [fn-sec (iterator.range 0 2)]
      (match (backend.compiler-backend-lower-source-for-target
        (checked-ops-program-source (= oob 1))
        (be_state.CompilerBackendTarget.Windows))
        [(Ok prog spans owner)
          (match (opt.optimize-program-with-spans-and-level (& prog) spans 2)
            [(Program opt-prog opt-spans)
              (let
                [pools (ast.ast-node-pool-reader-context-current)]
                [ps (profile_state.compiler-profile-state-new)]
                [st
                  (be_state.compiler-backend-state-new
                    (ci.intern-compat-state-capture-active))]
                (be_state.compiler-backend-state-set-opt-level! st 2)
                (be_state.compiler-backend-state-set-function-sections!
                  st
                  fn-sec)
                (let
                  [u
                    (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                      st
                      pools
                      opt-prog
                      (be_state.CompilerBackendTarget.Windows)
                      (be_state.CompilerBackendMode.Scalar)
                      opt-spans
                      true
                      false
                      ps)
                      [(Ok u) u]
                      [(Err _) (io.panic "checked-ops win64 mir emit failed")])]
                  [obj
                    (unwrap-object
                      (mir_obj.mir-object-unit-assemble (& u) false))]
                  (test.assert-true
                    (> (string.string-length (& obj.bytes)) 64)
                    "checked-ops Win64 COFF64 object must assemble")
                  (lower.compiler-lower-arena-state-release!
                    (lower.compiler-lower-state-arenas owner))))])]
        [(Err _) (io.panic "checked-ops win64 lower failed")]))))

;; Many -O1 functions, each with a signed variable divide after a chain of
;; spilled adds (whose reloads block compaction removes) and another divide in
;; a later block: the overflow-guard local labels must stay unique per object.
(define (local-label-program-source) : String
  (let
    [out : String
      "(define (stub-exit [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (stub-exit code))
(unsafe
  (define (stub-div-at [site : (Ptr i64)] [a : i64] [d : i64])
    (:export-symbol \"tl_div_abort_at\") : never
    (stub-exit 77)))
(define (side [x : i64]) (:cold) : i64 (* x 3))
"]
    [calls : String ""]
    (for [m (iterator.range 6 30)]
      (for [k (iterator.range 0 3)]
        (let
          [name : String
            (str_cat.str-cat
              "g"
              (string.int->string m)
              "_"
              (string.int->string k))]
          [chain-a : String ""]
          [chain-b : String ""]
          (for [i (iterator.range 1 (+ m 1))]
            (set!
              chain-a
              (str_cat.str-cat
                chain-a
                " [a"
                (string.int->string i)
                " : i64 (+ a"
                (string.int->string (- i 1))
                " "
                (string.int->string i)
                ")]")))
          (for [i (iterator.range 1 (+ k 1))]
            (set!
              chain-b
              (str_cat.str-cat
                chain-b
                " [b"
                (string.int->string i)
                " : i64 (+ b"
                (string.int->string (- i 1))
                " "
                (string.int->string i)
                ")]")))
          (set!
            out
            (str_cat.str-cat
              out
              (str_cat.str-cat
                "(define ("
                (string.copy (& name))
                " [x : i64] [d : i64]) : i64\n  (let [a0 : i64 (side x)]"
                chain-a)
              (str_cat.str-cat
                " [q : i64 (/ a"
                (string.int->string m)
                " d)]\n    (if (> q 5)\n      (let [b0 : i64 (side q)]"
                chain-b)
              (str_cat.str-cat
                " (/ b"
                (string.int->string k)
                " (+ d 1)))\n      q)))\n")))
          (set!
            calls
            (str_cat.str-cat
              calls
              "    (set! s (+ s ("
              (string.copy (& name))
              " "
              (string.int->string (+ m k))
              " 3)))\n")))))
    (str_cat.str-cat
      out
      "(define (main) : i64\n  (let [s : i64 0]\n"
      calls
      "    (bit-and s 127)))\n")))

(test
  mir-local-labels-stay-unique-after-block-compaction
  (let
    [src (local-label-program-source)]
    [mir-out (checked-ops-build-run (& src) 1 true 4)]
    [txt-out (checked-ops-build-run (& src) 1 false 0)]
    (test.assert-true
      (string.eq (& mir-out) (& txt-out))
      "-O1 MIR with many guarded divides must assemble and match legacy")))

(test
  mir-deferred-add-requires-a-64-bit-add
  (let
    [regs (__tl_make-array i64 3)]
    [da (__tl_make-array mir_leaf.MirAddr 3)]
    (set! (array-ref regs 1) abi.compiler-reg-id-rsi)
    (set! (array-ref regs 2) abi.compiler-reg-id-rdi)
    (for [v (iterator.range 0 3)]
      (set! (array-ref da v) (mir_leaf.no-addr)))
    (let
      [narrow
        (ir.CompilerIrInstr.BinOp
          2
          (ir.CompilerIrBinOp.Add)
          (ir.CompilerIrValue.Var 1)
          (ir.CompilerIrValue.I64 1)
          (ast.AstType.U32))]
      [wide
        (ir.CompilerIrInstr.BinOp
          2
          (ir.CompilerIrBinOp.Add)
          (ir.CompilerIrValue.Var 1)
          (ir.CompilerIrValue.I64 1)
          (ast.AstType.I64))]
      (test.assert-true
        (not (mir_leaf.defer-cand 0 (& regs) (& da) (& narrow)).ok)
        "a u32 add must not fold into a 64-bit address")
      (test.assert-true
        (mir_leaf.defer-cand 0 (& regs) (& da) (& wide)).ok
        "an i64 add folds into the address"))))

;; Unsigned constant divisors with bit 63 set take the hardware divide at -O1
;; (no multiply-high magic exists for them), matching legacy results.
(test
  mir-unsigned-high-bit-constant-divmod-parity
  (let
    [src
      "(define (stub-exit [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (stub-exit code))
(unsafe
  (define (stub-div-at [site : (Ptr i64)] [a : i64] [d : i64])
    (:export-symbol \"tl_div_abort_at\") : never
    (stub-exit 77)))
(define (hb [u : u64] [mode : i64]) (:cold) : u64
  (if (= mode 1)
    (/ u (shl (cast 1 : u64) 63))
    (if (= mode 2)
      (% u (cast (- 0 5) : u64))
      (if (= mode 3)
        (/ u (cast (- 0 5) : u64))
        (if (= mode 4)
          (% u (cast (- 0 1) : u64))
          (/ u (cast (- 0 1) : u64)))))))
(define (main) : i64
  (let [u : u64 (cast (- 0 3) : u64)]
    (+
      (+ (if (= (hb u 2) (cast 2 : u64)) 1 0) (if (= (hb u 3) (cast 1 : u64)) 1 0))
      (+
        (+ (if (= (hb u 4) u) 1 0) (if (= (hb u 5) (cast 0 : u64)) 1 0))
        (+ (if (= (hb u 1) (cast 1 : u64)) 1 0) 37)))))
"]
    [mir-out (checked-ops-build-run (& src) 1 true 1)]
    [txt-out (checked-ops-build-run (& src) 1 false 0)]
    (test.assert-true
      (string.eq (& mir-out) (& txt-out))
      "-O1 MIR high-bit unsigned divmod must match legacy")
    (when
      (cfg linux true false)
      (test.assert-true
        (string.eq (& mir-out) "42|")
        "high-bit unsigned divmod results must be exact"))))

;; Lower + optimize `src`, then emit it through the MIR object unit (`mir?`) or
;; the legacy asm pipeline. Returns the object bytes; `fn-cnt` gets the number
;; of MIR-emitted functions.
(define (mir-group-emit-object
  [src : (& str)]
  [target : be_state.CompilerBackendTarget]
  [opt-lvl : i64]
  [mir? : bool]
  [fn-cnt : (&mut i64)]) : String
  (match (backend.compiler-backend-lower-source-for-target
    (string.copy src)
    target)
    [(Ok prog spans owner)
      (match (opt.optimize-program-with-spans-and-level (& prog) spans opt-lvl)
        [(Program opt-prog opt-spans)
          (let
            [pools (ast.ast-node-pool-reader-context-current)]
            [ps (profile_state.compiler-profile-state-new)]
            [bst
              (be_state.compiler-backend-state-new
                (ci.intern-compat-state-capture-active))]
            (be_state.compiler-backend-state-set-opt-level! bst opt-lvl)
            (be_state.compiler-backend-state-set-optimize-for-size!
              bst
              (= opt-lvl 3))
            (let
              [bytes : String
                (if mir?
                  (let
                    [u
                      (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                        bst
                        pools
                        opt-prog
                        target
                        (be_state.CompilerBackendMode.Scalar)
                        opt-spans
                        true
                        false
                        ps)
                        [(Ok u) u]
                        [(Err _) (io.panic "mir group emit failed")])]
                    (set!
                      (deref fn-cnt)
                      (mir_obj.mir-object-unit-function-count (& u)))
                    (unwrap-object
                      (mir_obj.mir-object-unit-assemble (& u) false)).bytes)
                  (let
                    [txt
                      (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                        bst
                        pools
                        opt-prog
                        target
                        (be_state.CompilerBackendMode.Scalar)
                        opt-spans
                        true
                        false
                        ps)
                        [(Ok b) b]
                        [(Err _) (io.panic "legacy group emit failed")])]
                    (unwrap-object
                      (linux_asm.assemble-linux-x64-object (& txt) false)).bytes))]
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas owner))
              bytes))])]
    [(Err diag) (io.panic (deref diag).message)]))

(define (mir-group-link-run [obj : (& str)] [o : (& str)] [bin : (& str)]) : i64
  (match (io.try-write-file o (buf.str-as-bytes obj))
    [(OkIoUnit) unit]
    [(ErrIoUnit e) (io.panic (io.error-message e))])
  (match (elf_link.link o "" bin (elf_link.compiler-link-origins) true)
    [(Linked) unit]
    [(Failed f) (io.panic f.message)])
  (let
    [rc : i64 (run-and-exit-code bin)]
    [_r1 (fs.remove-file-status bin)]
    [_r2 (fs.remove-file-status o)]
    rc))

(test
  mir-two-word-groups-pairs-phi-sret-parity
  (let
    [src
      "(defstruct Pair (x i64) (y i64))
(defstruct Big (a i64) (b i64) (c i64))
(define (mk-pair [n : i64]) (:cold) : Pair
  (Pair n (* n 3)))
(define (swap [p : Pair]) (:cold) : Pair
  (Pair p.y p.x))
(define (pick-pair [c : bool] [a : Pair] [b : Pair]) (:cold) : Pair
  (if c a b))
(define (many [a : i64] [p : Pair] [b : i64] [q : Pair] [c : i64]) (:cold) : i64
  (+ a (+ (* 3 p.x) (+ (* 5 p.y) (+ (* 7 b) (+ (* 11 q.x) (+ (* 13 q.y) c)))))))
(define (mk-big [n : i64]) (:cold) : Big
  (Big n (+ n 1) (+ n 2)))
(define (use-big [n : i64]) (:cold) : i64
  (let [b : Big (mk-big n)] (+ b.a b.c)))
(define (fib-pair [n : i64]) (:cold) : Pair
  (let [acc : Pair (Pair 0 1)] [i : i64 0]
    (while (< i n)
      (set! acc (Pair acc.y (+ acc.x acc.y)))
      (set! i (+ i 1)))
    acc))
(define (store-pairs [a : (&mut Pair)] [b : (&mut Pair)] [n : i64]) (:cold) : i64
  (set! (deref a) (mk-pair n))
  (set! (deref b) (swap (deref a)))
  (+ (deref b).x (deref a).x))
(define (main) : i64
  (let [p : Pair (mk-pair 5)]
    [q : Pair (swap p)]
    [r : Pair (pick-pair (> p.y 3) q p)]
    [f : Pair (fib-pair 9)]
    [s1 : Pair (Pair 0 0)]
    [s2 : Pair (Pair 0 0)]
    (bit-and
      (+ r.x (+ (many 1 p 2 q 3) (+ (use-big 7) (+ f.y (store-pairs (&mut s1) (&mut s2) 9)))))
      255)))
"]
    (for [opt-lvl (iterator.range 1 3)]
      (let
        [cnt : i64 0]
        [wcnt : i64 0]
        [mir-obj : String
          (mir-group-emit-object
            (& src)
            (be_state.CompilerBackendTarget.Linux)
            opt-lvl
            true
            (&mut cnt))]
        [_win : String
          (mir-group-emit-object
            (& src)
            (be_state.CompilerBackendTarget.Windows)
            opt-lvl
            true
            (&mut wcnt))]
        (test.assert-true
          (or (> opt-lvl 1) (>= cnt 7))
          "-O1 pair params/returns, group phis, sret calls must route through MIR")
        (test.assert-true
          (or (> opt-lvl 1) (>= wcnt 7))
          "Win64 group functions must route through MIR")
        (when
          (cfg linux true false)
          (let
            [_mk (fs.mkdir-status "target")]
            [_mk2 (fs.mkdir-status "target/exp")]
            [_mk3 (fs.mkdir-status "target/exp/c288")]
            [txt-obj : String
              (mir-group-emit-object
                (& src)
                (be_state.CompilerBackendTarget.Linux)
                opt-lvl
                false
                (&mut wcnt))]
            (test.assert-i64-eq
              (mir-group-link-run
                (& mir-obj)
                "target/exp/c288/group_mir.o"
                "target/exp/c288/group_mir.bin")
              (mir-group-link-run
                (& txt-obj)
                "target/exp/c288/group_txt.o"
                "target/exp/c288/group_txt.bin")
              "two-word group MIR binary exit code must match legacy")))))))

;; A constant Pack whose group is address-taken must keep its slot: the
;; storage is read through the pointer, so it never rematerializes.
(test
  mir-const-pack-remat-skips-address-taken-groups
  (let
    [ins (__tl_make-array ir.CompilerIrInstr 2)]
    [blocks (__tl_make-array ir.CompilerIrBlock 1)]
    [params
      (ir.compiler-ir-param-builder-to-seq
        (ir.compiler-ir-param-builder-with-capacity 0))]
    [tys (__tl_make-array i64 2)]
    (set!
      (array-ref ins 0)
      (ir.CompilerIrInstr.Pack
        0
        (ir.compiler-ir-value-seq2
          (ir.CompilerIrValue.I64 3)
          (ir.CompilerIrValue.I64 4))
        (ast.AstType.U64)))
    (set! (array-ref ins 1) (ir.CompilerIrInstr.AddrOf 1 0 1))
    (set!
      (array-ref blocks 0)
      (ir.CompilerIrBlock.Block 0 (ir.CompilerIrInstrSeq ins 2)))
    (set! (array-ref tys 0) mir_leaf.grp-t)
    (set! (array-ref tys 1) 8)
    (let
      [seq (ir.CompilerIrBlockSeq blocks 1)]
      (for [taken (iterator.range 0 2)]
        (let
          [fstack (__tl_make-array bool 2)]
          [regs (__tl_make-array i64 2)]
          [remats (__tl_make-array ir.CompilerIrValue 2)]
          [remats1 (__tl_make-array ir.CompilerIrValue 2)]
          (set! (array-ref fstack 0) (= taken 1))
          (set! (array-ref regs 0) mir_leaf.reg-spill)
          (set! (array-ref regs 1) mir_leaf.reg-spill)
          (mir_leaf.const-packs!
            (& seq)
            (& params)
            (& tys)
            (& fstack)
            (&mut regs)
            (&mut remats)
            (&mut remats1))
          (test.assert-i64-eq
            (array-ref regs 0)
            (if (= taken 1)
              mir_leaf.reg-spill
              mir_leaf.reg-remat)
            "only a non-address-taken constant Pack rematerializes"))))))

;; Review cases: a SysV group param past the register boundary (legacy caller,
;; stack words, later scalar backfills r9), a tail call whose words exceed the
;; registers while its arg count does not, an address-taken Pair written by a
;; callee, and string literal descriptors (Phi inputs, call args).
(define (mir-group-review-source) : String
  "(import stdlib.string as string)
(defstruct Pair (x i64) (y i64))
(define (straddle [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [p : Pair] [g : i64]) (:cold) : i64
  (+ (- a b) (+ (* c d) (+ e (+ (* 3 p.x) (+ (* 5 p.y) (* 7 g)))))))
(define (four [p : Pair] [q : Pair] [r : Pair] [k : i64]) (:cold) : i64
  (if (< k 0)
    (four q r p (+ k 1))
    (+ (* p.x q.y) (+ (* r.x k) (+ p.y (+ q.x r.y))))))
(define (tail-words [p : Pair] [q : Pair] [r : Pair]) (:cold) : i64
  (four p q r 7))
(define (keep-across [n : i64]) (:cold) : i64
  (let [k : i64 (* n 3)]
    [w : i64 (tail-words (Pair n 1) (Pair 2 3) (Pair 4 5))]
    (+ (* k 11) w)))
(define (bump-pair [p : (&mut Pair)] [n : i64]) (:cold) : unit
  (if (> n 0)
    (bump-pair p (- n 1))
    (set! (deref p) (Pair (+ (deref p).x 10) (+ (deref p).y 20)))))
(define (peek [p : (& Pair)] [n : i64]) (:cold) : i64
  (if (> n 0)
    (peek p (- n 1))
    (+ (deref p).x (* 2 (deref p).y))))
(define (addr-const [n : i64]) (:cold) : i64
  (let [p : Pair (Pair 3 4)]
    [before : i64 (peek (& p) n)]
    (bump-pair (&mut p) n)
    (+ before (+ (* 100 p.x) (+ p.y n)))))
(define (lit-pick [c : bool]) (:cold) : i64
  (let [s (if c \"yes\" \"nope!\")]
    (+ (string.string-length s) (string.string-length \"abcdefg\"))))
(define (main) : i64
  (let [w : i64 (+ (tail-words (Pair 1 2) (Pair 3 4) (Pair 5 6)) (keep-across 9))]
    [s : i64 (straddle 1 2 3 4 5 (Pair 6 7) 8)]
    [c : i64 (addr-const 1)]
    [l : i64 (+ (lit-pick true) (* 10 (lit-pick false)))]
    (bit-and (+ w (+ (* 3 s) (+ (* 5 c) (* 7 l)))) 255)))")

(test
  mir-two-word-review-cases-parity
  (for [opt-lvl (iterator.range 1 3)]
    (let
      [src : String (mir-group-review-source)]
      [cnt : i64 0]
      [wcnt : i64 0]
      [mir-obj : String
        (mir-group-emit-object
          (& src)
          (be_state.CompilerBackendTarget.Linux)
          opt-lvl
          true
          (&mut cnt))]
      [_win : String
        (mir-group-emit-object
          (& src)
          (be_state.CompilerBackendTarget.Windows)
          opt-lvl
          true
          (&mut wcnt))]
      (test.assert-true
        (or (> opt-lvl 1) (>= cnt 4))
        "review-case functions must route through MIR")
      (when
        (cfg linux true false)
        (let
          [_mk (fs.mkdir-status "target")]
          [_mk2 (fs.mkdir-status "target/exp")]
          [_mk3 (fs.mkdir-status "target/exp/c288")]
          [txt-obj : String
            (mir-group-emit-object
              (& src)
              (be_state.CompilerBackendTarget.Linux)
              opt-lvl
              false
              (&mut wcnt))]
          (test.assert-i64-eq
            (mir-group-link-run
              (& mir-obj)
              "target/exp/c288/review_mir.o"
              "target/exp/c288/review_mir.bin")
            (mir-group-link-run
              (& txt-obj)
              "target/exp/c288/review_txt.o"
              "target/exp/c288/review_txt.bin")
            "review-case MIR binary exit code must match legacy"))))))

;; Group words past the Internal argument registers: SysV moves a straddling
;; Pair wholly onto the stack and backfills r9 with the next scalar, Win64
;; splits it between rdi and the first stack slot. Covers stack-only group
;; params, a direct self tail call permuting stack groups in the incoming area,
;; a tail call whose stack words exceed the caller's (plain call fallback), and
;; legacy (float) callers/callees on both sides of the boundary.
(define (mir-group-stack-source) : String
  "(defstruct Pair (x i64) (y i64))
(define (straddle [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [p : Pair] [g : i64]) (:cold) : i64
  (+ (- a b) (+ (* c d) (+ e (+ (* 3 p.x) (+ (* 5 p.y) (* 7 g)))))))
(define (deep [p : Pair] [q : Pair] [r : Pair] [s : Pair] [k : i64]) (:cold) : i64
  (+ (* p.x 2) (+ (* p.y 3) (+ (* q.x 5) (+ (* q.y 7) (+ (* r.x 11) (+ (* r.y 13) (+ (* s.x 17) (+ (* s.y 19) (* k 23))))))))))
(define (rot [p : Pair] [q : Pair] [r : Pair] [s : Pair] [k : i64]) (:cold) : i64
  (if (> k 0)
    (rot q r s p (- k 1))
    (deep p q r s 1)))
(define (grow [p : Pair] [k : i64]) (:cold) : i64
  (rot p (Pair k 1) p (Pair 2 k) 3))
(define (fdeep [a : i64] [p : Pair] [q : Pair] [r : Pair] [k : i64]) (:cold) : i64
  (+ (cast (* (cast a : f64) 1.5) : i64) (+ (* p.x q.y) (+ (* r.x k) (+ p.y (+ q.x r.y))))))
(define (to-legacy [a : i64] [p : Pair] [b : i64]) (:cold) : i64
  (+ (fdeep a p (Pair b a) p b) (straddle a b a b a p b)))
(define (from-legacy [a : i64] [p : Pair]) (:cold) : i64
  (+ (cast (* (cast a : f64) 0.5) : i64)
    (+ (straddle 1 a 3 a 5 p 8) (deep p (Pair a 2) p (Pair 3 a) a))))
(define (main) : i64
  (let [r1 : i64 (straddle 1 2 3 4 5 (Pair 6 7) 8)]
    [r2 : i64 (rot (Pair 1 2) (Pair 3 4) (Pair 5 6) (Pair 7 8) 5)]
    [r3 : i64 (grow (Pair 4 9) 6)]
    [r4 : i64 (to-legacy 3 (Pair 4 5) 6)]
    [r5 : i64 (from-legacy 7 (Pair 2 3))]
    (bit-and (+ r1 (+ (* 3 r2) (+ (* 5 r3) (+ (* 7 r4) (* 11 r5))))) 255)))")

(test
  mir-group-stack-words-parity
  (for [opt-lvl (iterator.range 1 3)]
    (let
      [src : String (mir-group-stack-source)]
      [cnt : i64 0]
      [wcnt : i64 0]
      [mir-obj : String
        (mir-group-emit-object
          (& src)
          (be_state.CompilerBackendTarget.Linux)
          opt-lvl
          true
          (&mut cnt))]
      [_win : String
        (mir-group-emit-object
          (& src)
          (be_state.CompilerBackendTarget.Windows)
          opt-lvl
          true
          (&mut wcnt))]
      (test.assert-true
        (or (> opt-lvl 1) (>= cnt 5))
        "-O1 stack-passed group params/args must route through MIR")
      (test.assert-true
        (or (> opt-lvl 1) (>= wcnt 5))
        "Win64 stack-passed group params/args must route through MIR")
      (when
        (cfg linux true false)
        (let
          [_mk (fs.mkdir-status "target")]
          [_mk2 (fs.mkdir-status "target/exp")]
          [_mk3 (fs.mkdir-status "target/exp/c293")]
          [txt-obj : String
            (mir-group-emit-object
              (& src)
              (be_state.CompilerBackendTarget.Linux)
              opt-lvl
              false
              (&mut wcnt))]
          (test.assert-i64-eq
            (mir-group-link-run
              (& mir-obj)
              "target/exp/c293/stack_mir.o"
              "target/exp/c293/stack_mir.bin")
            (mir-group-link-run
              (& txt-obj)
              "target/exp/c293/stack_txt.o"
              "target/exp/c293/stack_txt.bin")
            "stack-passed group MIR binary exit code must match legacy"))))))

;; -Os never routes framed or calling functions (groups included) through MIR,
;; so typed MIR cannot widen size-optimized code (#11479 is the leaf case).
(test
  mir-os-routes-no-framed-functions
  (let
    [src
      "(defstruct Pair (x i64) (y i64))
(define (spin [n : i64] [p : Pair]) : Pair
  (if (> n 0)
    (spin (- n 1) (Pair p.y (+ p.x n)))
    p))
(define (outer [n : i64]) : i64
  (let [p : Pair (spin n (Pair n 1))]
    (+ p.x (* 3 p.y))))
(define (main) : i64
  (bit-and (outer 7) 255))
"]
    [cnt : i64 -1]
    [_obj : String
      (mir-group-emit-object
        (& src)
        (be_state.CompilerBackendTarget.Linux)
        3
        true
        (&mut cnt))]
    (test.assert-i64-eq cnt 0 "-Os must not emit framed MIR functions")))

(defstruct MirBackEdges
  (found bool)
  (jmp i64)
  (jcc i64))

;; Backward `jmp`s and `jcc`s (to a block at or above the branch) of the MIR
;; function of `u` whose symbol contains `needle`.
(define (unit-back-edges [u : (& mir_obj.MirObjectUnit)] [needle : (& str)]) : MirBackEdges
  (let
    [e : MirBackEdges (MirBackEdges false 0 0)]
    (for [fi (iterator.range 0 u.fn-units.len)]
      (let
        [fu (& (array-ref u.fn-units.slots fi))]
        (when
          (string.contains (& fu.symbol) needle)
          (set! e.found true)
          (for [bi (iterator.range 0 fu.block-count)]
            (let
              [k : i64 (+ fu.block-start bi)]
              [lo : i64 (array-ref u.fn-block-starts.slots k)]
              [hi : i64
                (if (< (+ bi 1) fu.block-count)
                  (array-ref u.fn-block-starts.slots (+ k 1))
                  (+ fu.instr-start fu.instr-len))]
              (for [ii (iterator.range lo hi)]
                (let
                  [ins : mir_obj.MirInstr (array-ref u.fn-instrs.slots ii)]
                  [op : i64 (cast ins.op : i64)]
                  (when
                    (<= ins.imm bi)
                    (when (= op mir_obj.mir-op-jmp) (+= e.jmp 1))
                    (when (= op mir_obj.mir-op-jcc) (+= e.jcc 1))))))))))
    e))

;; The loop function `needle` emits through MIR with only bottom tests.
(define (assert-rotated [u : (& mir_obj.MirObjectUnit)] [needle : (& str)]) : unit
  (let
    [e : MirBackEdges (unit-back-edges u needle)]
    (test.assert-true e.found "loop function must emit via -O1 MIR")
    (test.assert-i64-eq e.jmp 0 "a rotated loop has no backward jmp")
    (test.assert-true (>= e.jcc 1) "a rotated loop's back edge is a jcc")))

(test
  mir-block-layout-rotates-loops-with-phi-edges
  ;; Every loop below is laid out bottom-tested: its back edge is a `jcc` and
  ;; no `jmp` goes backward. `swap-fib` carries a Phi swap cycle around the
  ;; back edge, `find-key` sinks the return out of its loop, `nested` rotates
  ;; both levels, and `two-test` moves its two-test exit chain to the bottom.
  (let
    [src
      "(define (die [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (die code))
(unsafe
  (define (stub-oob-at [site : (Ptr i64)] [i : i64] [n : i64])
    (:export-symbol \"tl_oob_abort_at\") : never
    (die (+ 100 i))))
(define (swap-fib [n : i64]) (:cold) : i64
  (let [a : i64 0] [b : i64 1] [i : i64 0]
    (while (< i n)
      (let [t : i64 b]
        (set! b (bit-and (+ a b) 0xffff))
        (set! a t)
        (set! i (+ i 1))))
    (+ a (* b 3))))
(define (find-key [xs : (& (Array i64 8))] [k : i64]) (:cold) : i64
  (let [i : i64 0]
    (while (< i 8)
      (when (= (array-ref (deref xs) i) k) (return (* i 10)))
      (set! i (+ i 1)))
    -1))
(define (nested [n : i64]) (:cold) : i64
  (let [s : i64 0] [i : i64 0]
    (while (< i n)
      (let [j : i64 0]
        (while (< j i)
          (set! s (+ s (bit-xor i j)))
          (set! j (+ j 1))))
      (set! i (+ i 1)))
    s))
(define (two-test [n : i64]) (:cold) : i64
  (let [s : i64 0] [i : i64 0]
    (while (if (< i n) (< s 300) false)
      (set! s (+ s i))
      (set! i (+ i 1)))
    s))
(define (main) : i64
  (let [xs : (Array i64 8) (array 5 3 9 1 7 2 8 4)]
    (bit-and
      (+ (swap-fib 19) (+ (find-key (& xs) 7) (+ (find-key (& xs) 6) (+ (nested 9) (two-test 30)))))
      127)))
"]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy src)
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bst
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bst 1)
              (let
                [u
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bst
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "layout mir emit failed")])]
                (assert-rotated (& u) "swap_fib")
                (assert-rotated (& u) "find_key")
                (assert-rotated (& u) "nested")
                (assert-rotated (& u) "two_test")
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)])
    (let
      [cnt : i64 0]
      [win : String
        (mir-group-emit-object
          src
          (be_state.CompilerBackendTarget.Windows)
          1
          true
          (&mut cnt))]
      (test.assert-true (>= cnt 4) "Win64 loop functions route through MIR")
      (test.assert-true
        (string.contains (& win) ".pdata")
        "Win64 rotated-loop COFF64 must emit .pdata"))
    (when
      (cfg linux true false)
      (let
        [cnt : i64 0]
        [_mk (fs.mkdir-status "target")]
        [_mk2 (fs.mkdir-status "target/exp")]
        [_mk3 (fs.mkdir-status "target/exp/c293")]
        [mir-obj : String
          (mir-group-emit-object
            src
            (be_state.CompilerBackendTarget.Linux)
            1
            true
            (&mut cnt))]
        [txt-obj : String
          (mir-group-emit-object
            src
            (be_state.CompilerBackendTarget.Linux)
            1
            false
            (&mut cnt))]
        (test.assert-i64-eq
          (mir-group-link-run
            (& mir-obj)
            "target/exp/c293/layout_mir.o"
            "target/exp/c293/layout_mir.bin")
          (mir-group-link-run
            (& txt-obj)
            "target/exp/c293/layout_txt.o"
            "target/exp/c293/layout_txt.bin")
          "rotated-loop MIR binary exit code must match legacy")))))

;; The blocks of a loop whose body (block 3) has no terminator and falls
;; through into its latch (block 4), or with `die?` ends in a `never` call; the entry jumps to the header (block 2),
;; which exits to block 1. `lbls` maps each label to its block.
(define (fallthrough-loop-blocks [lbls : (&mut lmap.Map)] [die? : bool]) : ir.CompilerIrBlockList
  (let
    [bb (ir.compiler-ir-block-builder-with-capacity 5)]
    [l0 (ir.compiler-ir-label "entry")]
    [l1 (ir.compiler-ir-label "exit")]
    [l2 (ir.compiler-ir-label "head")]
    [l3 (ir.compiler-ir-label "body")]
    [l4 (ir.compiler-ir-label "latch")]
    [ib0 (ir.compiler-ir-instr-builder-with-capacity 1)]
    [ib1 (ir.compiler-ir-instr-builder-with-capacity 1)]
    [ib2 (ir.compiler-ir-instr-builder-with-capacity 1)]
    [ib3 (ir.compiler-ir-instr-builder-with-capacity 1)]
    [ib4 (ir.compiler-ir-instr-builder-with-capacity 1)]
    (ir.compiler-ir-instr-builder-push! (&mut ib0) (ir.CompilerIrInstr.Jump l2))
    (ir.compiler-ir-instr-builder-push!
      (&mut ib1)
      (ir.CompilerIrInstr.Return
        (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.Var 1))))
    (ir.compiler-ir-instr-builder-push!
      (&mut ib2)
      (ir.CompilerIrInstr.Branch (ir.CompilerIrValue.Var 2) l3 l1))
    (ir.compiler-ir-instr-builder-push!
      (&mut ib3)
      (if die?
        (ir.CompilerIrInstr.Call
          1
          0
          (ir.CompilerIrCallArgs.One (ir.CompilerIrValue.Var 0))
          (ast.AstType.Never))
        (ir.CompilerIrInstr.Mov 1 (ir.CompilerIrValue.Var 0) (ast.AstType.I64))))
    (ir.compiler-ir-instr-builder-push! (&mut ib4) (ir.CompilerIrInstr.Jump l2))
    (ir.compiler-ir-block-builder-push!
      (&mut bb)
      (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib0)))
    (ir.compiler-ir-block-builder-push!
      (&mut bb)
      (ir.CompilerIrBlock.Block l1 (ir.compiler-ir-instr-builder-to-seq ib1)))
    (ir.compiler-ir-block-builder-push!
      (&mut bb)
      (ir.CompilerIrBlock.Block l2 (ir.compiler-ir-instr-builder-to-seq ib2)))
    (ir.compiler-ir-block-builder-push!
      (&mut bb)
      (ir.CompilerIrBlock.Block l3 (ir.compiler-ir-instr-builder-to-seq ib3)))
    (ir.compiler-ir-block-builder-push!
      (&mut bb)
      (ir.CompilerIrBlock.Block l4 (ir.compiler-ir-instr-builder-to-seq ib4)))
    (lmap.insert-ref! lbls l0 0)
    (lmap.insert-ref! lbls l1 1)
    (lmap.insert-ref! lbls l2 2)
    (lmap.insert-ref! lbls l3 3)
    (lmap.insert-ref! lbls l4 4)
    (ir.compiler-ir-block-builder-to-list bb)))

(test
  mir-block-layout-keeps-unterminated-block-order
  ;; A block with no terminator falls through to its IR successor, so the
  ;; whole function keeps IR order: every block is laid out exactly once.
  (let
    [lbls : lmap.Map (lmap.with-capacity 5)]
    [blocks : ir.CompilerIrBlockList
      (fallthrough-loop-blocks (&mut lbls) false)]
    [order : (__tl_dyn-array i64) (__tl_make-array i64 5)]
    [pos : (__tl_dyn-array i64) (__tl_make-array i64 5)]
    (match (& blocks)
      [(Array seq)
        (mir_leaf.layout-blocks! seq (& lbls) (&mut order) (&mut pos))])
    (for [bi (iterator.range 0 5)]
      (test.assert-i64-eq
        (array-ref order bi)
        bi
        "an unterminated block keeps every block in IR order")
      (test.assert-i64-eq
        (array-ref pos bi)
        bi
        "an unterminated block keeps every block at its IR position"))))

(test
  mir-block-layout-sinks-noreturn-block
  ;; A loop body ending in a `never` call branches nowhere: it is terminated,
  ;; so the function is laid out, and the cold block sinks to the end.
  (let
    [lbls : lmap.Map (lmap.with-capacity 5)]
    [blocks : ir.CompilerIrBlockList (fallthrough-loop-blocks (&mut lbls) true)]
    [order : (__tl_dyn-array i64) (__tl_make-array i64 5)]
    [pos : (__tl_dyn-array i64) (__tl_make-array i64 5)]
    (match (& blocks)
      [(Array seq)
        (mir_leaf.layout-blocks! seq (& lbls) (&mut order) (&mut pos))])
    (test.assert-i64-eq (array-ref order 4) 3 "the noreturn block sinks last")
    (test.assert-i64-eq (array-ref pos 3) 4 "pos is the inverse of order")))

;; C293: noreturn block ends, Global Gep offsets and fixed-size `tl_alloc` bump
;; stubs through -O1 MIR. `(:cold)` keeps each shape out of line.
(define (noreturn-gep-alloc-program-source [die? : bool]) : String
  (str_cat.str-cat
    "(define (stub-exit [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (stub-exit code))
(define (stub-oom) (:export-symbol \"tl_oom_abort\") : never
  (stub-exit 99))
(defstruct Box2 (a i64) (b i64))
(define g_slot : i64 2)
(define (die_if_neg [x : i64]) (:cold) : i64
  (if (< x 0) (stub-exit 77) (+ x 1)))
(define (slot_read [p : (Ptr i64)]) (:cold) : i64
  (unsafe (ptr-read (ptr-offset p g_slot))))
(define (mk_box [a : i64]) (:cold) : (Box Box2)
  (box (Box2 a 5)))
(define (main) : i64
  (let [ns : (Array i64 4) (array 10 20 30 40)]
       [bx : (Box Box2) (mk_box 9)]
    (+ (die_if_neg (- (deref bx).b "
    (if die?
      "6"
      "3")
    "))
       (+ (slot_read (unsafe (ptr-cast (ptr-addr-of ns) : (Ptr i64))))
          (deref bx).a))))
"))

;; MIR opcode `op` count in the function of `u` whose symbol contains `needle`,
;; or -1 when no MIR function matches.
(define (unit-fn-op-count
  [u : (& mir_obj.MirObjectUnit)]
  [needle : (& str)]
  [op : i64]) : i64
  (for [fi (iterator.range 0 u.fn-units.len)]
    (when
      (string.contains (& (array-ref u.fn-units.slots fi).symbol) needle)
      (let
        [istart : i64 (array-ref u.fn-units.slots fi).instr-start]
        [ilen : i64 (array-ref u.fn-units.slots fi).instr-len]
        [n : i64 0]
        (for [ii (iterator.range istart (+ istart ilen))]
          (when
            (= (cast (array-ref u.fn-instrs.slots ii).op : i64) op)
            (+= n 1)))
        (return n))))
  -1)

(test
  mir-rip-image-headroom-and-packed-store-identity
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [cell (ir.CompilerIrValue.GlobalAddr (ir.compiler-ir-test-symbol "cell"))]
    [state
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [b (mir_obj.mir-fn-builder-new)]
    [lo (+ -2147483648 mir_leaf.rip-image-span)]
    [hi (- 2147483647 mir_leaf.rip-image-span)]
    [limits : (Array i64 9)
      (array
        lo
        hi
        (- lo 1)
        (+ hi 1)
        -2147483648
        2147483647
        -2147483649
        2147483648
        2147483640)]
    (test.assert-true
      (and
        (>= mir_leaf.rip-image-span elf_layout.max-image)
        (>= mir_leaf.rip-image-span pe_input.max-bytes))
      "cover both linkers' virtual image bounds")
    (be_state.compiler-backend-state-set-opt-level! state 2)
    (let
      [pi
        (facts.compiler-backend-program-index-build-with-backend-state-and-profile-state
          state
          (ast.ast-node-pool-reader-type-segment-bases)
          (ir.compiler-ir-function-seq-empty)
          (ir.compiler-ir-extern-seq-empty)
          (profile_state.compiler-profile-state-new))]
      (test.assert-false
        (mir_leaf.rip-addr! (&mut b) pi (& cell) 8 -1).ok
        "a missing scratch disables the fold")
      (for [i (iterator.range 0 (array-length limits))]
        (let
          [off (array-ref limits i)]
          [a (mir_leaf.rip-addr! (&mut b) pi (& cell) off 10)]
          (test.assert-true
            (= a.ok (< i 2))
            "reserve symbol-to-instruction distance before packing")
          (when
            a.ok
            (test.assert-i64-eq
              (mir_obj.mir-unpack-disp a.disp)
              i
              "independent symbol slot")
            (test.assert-i64-eq
              (mir_obj.mir-unpack-imm a.disp 8)
              off
              "signed displacement")
            (test.assert-false
              (mir_leaf.packed-disp-ok? a.base a.disp)
              "addend needs its half")))))
    (mir_leaf.rsp-store-i! (&mut b) -1 8)
    (mir_leaf.rsp-store-i! (&mut b) -1 16)
    (test.assert-false
      (mir_leaf.ins=? (& b) 0 1)
      "preserve both halves of a stack store")
    (for [i (iterator.range 0 3)]
      (mir_leaf.mem-imm!
        (&mut b)
        mir_obj.mir-op-store-i
        8
        mir_obj.mir-rip-reg
        mir_obj.mir-no-reg
        0
        (shl (bit-and i 1) 32)
        (if (= i 2)
          0
          -1)))
    (test.assert-true
      (mir_leaf.ins=? (& b) 2 3)
      "equal symbols in separate slots")
    (test.assert-false (mir_leaf.ins=? (& b) 2 4) "different immediates")
    (test.assert-i64-eq
      (mir_obj.mir-host-addr-reg (& (array-ref b.instrs.slots 4)))
      0
      "even a zero immediate follows the relocation field")
    (test.assert-false
      (mir_leaf.zero-store-ok? (array-ref b.instrs.slots 4))
      "symbol slots are not consecutive addresses")
    (backend.compiler-backend-state-release-final-arenas! state)))

(test
  mir-rip-global-addresses-and-fallbacks
  (cbi.compiler-builtin-initialize-for-parse!)
  (for [mode (iterator.range 0 4)]
    (let
      [level
        (if (= mode 0)
          2
          mode)]
      [fold? (>= mode 2)]
      [prog
        (irt.program
          "global @cell : i64 = 7
global @buf : (Array i64 4) = 0 inline 32 8
extern @foreign symbol \"foreign\" : i64 abi c
function @outside() -> i64 vars 2 {
entry:
  %0 = gep &@foreign, 1 : i64
  %1 = load %0 : i64
  return %1
}
function @fixed() -> i64 vars 2 {
entry:
  store_ptr &@cell, -1 : i64
  %0 = gep @buf, 2 : i64
  %1 = load %0 : i64
  return %1
}
function @indexed(i=%0:i64) -> i64 vars 3 {
entry:
  %1 = gep @buf, %0 : i64
  %2 = load %1 : i64
  return %2
}
function @positive() -> i64 vars 2 {
entry:
  %0 = gep &@cell, 268435455 : i64
  %1 = load %0 : i64
  return %1
}
function @negative(x=%0:i64) -> i64 vars 2 {
entry:
  %1 = gep &@cell, -268435456 : i64
  store_ptr %1, %0 : i64
  return 0
}
function @indirect() -> i64 vars 1 {
entry:
  %0 = load @cell : i64
  return %0
}
function @wide() -> i64 vars 1 {
entry:
  %0 = gep &@cell, -1 : i64
  store_ptr %0, -1 : i64
  store_ptr &@cell, 2147483648 : i64
  return 0
}
function @compare(x=%0:i64) -> bool vars 2 {
entry:
  %1 = lt %0, @cell : i64
  return %1
}")]
      [state
        (be_state.compiler-backend-state-new
          (ci.intern-compat-state-capture-active))]
      (be_state.compiler-backend-state-set-opt-level! state level)
      (be_state.compiler-backend-state-set-closed-link! state (!= mode 0))
      (let
        [u
          (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
            state
            (ast.ast-node-pool-reader-context-current)
            prog
            (be_state.CompilerBackendTarget.Linux)
            (be_state.CompilerBackendMode.Scalar)
            (ir.compiler-source-spans-empty)
            false
            false
            (profile_state.compiler-profile-state-new))
            [(Ok u) u]
            [(Err diag) (io.panic (deref diag).message)])]
        [n : i64 0]
        (for [i (iterator.range 0 u.fn-instrs.len)]
          (let
            [ins (array-ref u.fn-instrs.slots i)]
            (when
              (= (cast ins.src1 : i64) mir_obj.mir-rip-reg)
              (+= n 1)
              (when
                (= (cast ins.op : i64) mir_obj.mir-op-store-r)
                (test.assert-true
                  (!= (mir_obj.mir-host-addr-reg (& ins)) (cast ins.src2 : i64))
                  "host address must not overwrite the store source"))
              (when
                (= (cast ins.op : i64) mir_obj.mir-op-load)
                (test.assert-i64-eq
                  (mir_obj.mir-instr-disp ins)
                  16
                  "scaled global offset"))
              (when
                (= (cast ins.op : i64) mir_obj.mir-op-cmp-mr)
                (test.assert-i64-eq
                  (cast (array-ref u.fn-instrs.slots (+ i 1)).cc : i64)
                  15
                  "register < memory reverses to memory > register")))))
        (test.assert-i64-eq
          n
          (if fold?
            5
            0)
          "only a closed, fully optimized image uses RIP operands")
        (when
          fold?
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "outside" mir_obj.mir-op-lea-sym)
            1
            "an external symbol has no guaranteed image offset")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "positive" mir_obj.mir-op-lea-sym)
            1
            "large positive displacement stays on a register")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "negative" mir_obj.mir-op-lea-sym)
            1
            "large negative displacement stays on a register")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "fixed" mir_obj.mir-op-store-i)
            1
            "a signed imm32 fits at zero offset")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "wide" mir_obj.mir-op-store-r)
            2
            "nonzero addend and non-sign-extending qword need a register")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "indexed" mir_obj.mir-op-lea-sym)
            1
            "RIP cannot carry an index")
          (test.assert-i64-eq
            (unit-fn-op-count (& u) "indirect" mir_obj.mir-op-load-sym)
            1
            "read the pointer stored in a scalar global")))
      (backend.compiler-backend-state-release-final-arenas! state))))

(test
  mir-rip-near-limit-guarded-load-links
  (let
    [src
      "(define cell : i64 42)
(define (guarded [i : i64]) : i64
  (if (< i 0)
    (unsafe (ptr-read (ptr-offset (ptr-addr-of cell) 268435455)))
    cell))
(define (main) : i64 (guarded cell))
"]
    (for [level (iterator.range 2 4)]
      (let
        [result (checked-ops-build-run (& src) level true 1)]
        (when
          (cfg linux true false)
          (test.assert-true
            (string.eq (& result) "42|")
            "the unexecuted load must still link"))))))

(test
  mir-noreturn-global-gep-fast-alloc-o1-parity
  (let
    [src (noreturn-gep-alloc-program-source false)]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs-mir
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs-mir 1)
              (let
                [u
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bs-mir
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "noreturn/gep/alloc mir emit failed")])]
                ;; The noreturn arm ends in its call: no jmp or ret follows it.
                (test.assert-true
                  (>=
                    (unit-fn-op-count
                      (& u)
                      "die_if_neg"
                      mir_obj.mir-op-call-sym)
                    1)
                  "a block ending in a noreturn call must emit via -O1 MIR")
                (test.assert-true
                  (>=
                    (unit-fn-op-count (& u) "slot_read" mir_obj.mir-op-load-sym)
                    1)
                  "a Global Gep offset must load from its symbol in MIR")
                (test.assert-i64-eq
                  (unit-fn-op-count (& u) "mk_box" mir_obj.mir-op-call-sym)
                  1
                  "a fixed-size tl_alloc must call its bump stub from MIR")
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)]))
  (for [die (iterator.range 0 2)]
    (let
      [src (noreturn-gep-alloc-program-source (= die 1))]
      [mir-out (checked-ops-build-run (& src) 1 true 3)]
      [txt-out (checked-ops-build-run (& src) 1 false 0)]
      (test.assert-true
        (string.eq (& mir-out) (& txt-out))
        "noreturn/gep/alloc MIR must match legacy exit code")
      (when
        (cfg linux true false)
        (test.assert-true
          (string.is-string-prefix-at
            (& mir-out)
            (if (= die 1)
              "77|"
              "42|")
            0)
          "noreturn/gep/alloc program exit code")))))

(test
  mir-string-stride-gep-shifts-staged-index
  ;; fn ir_str_gep(p, i): %2 = gep %0, %1 : String; return %2
  ;; The 16-byte stride is no SIB scale: MIR stages `i`, shifts it by 4 and
  ;; adds it to `p`, as legacy does.
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [pools (ast.ast-node-pool-reader-context-current)]
    [ps (profile_state.compiler-profile-state-new)]
    [bs-mir
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    (be_state.compiler-backend-state-set-opt-level! bs-mir 1)
    (let
      [f-name (ci.intern "ir_str_gep")]
      [f-main-name (ci.intern "main")]
      [l0 (ir.compiler-ir-label "entry")]
      [pb (ir.compiler-ir-param-builder-with-capacity 2)]
      [ib0 (ir.compiler-ir-instr-builder-with-capacity 2)]
      [ibm (ir.compiler-ir-instr-builder-with-capacity 1)]
      [bb (ir.compiler-ir-block-builder-with-capacity 1)]
      [bbm (ir.compiler-ir-block-builder-with-capacity 1)]
      [fn-arr (__tl_make-array ir.CompilerIrFunction 2)]
      (ir.compiler-ir-param-builder-push!
        (&mut pb)
        (ir.CompilerIrParam.Param "p" (ast.AstType.I64) 0))
      (ir.compiler-ir-param-builder-push!
        (&mut pb)
        (ir.CompilerIrParam.Param "i" (ast.AstType.I64) 1))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib0)
        (ir.CompilerIrInstr.Gep
          2
          (ir.CompilerIrValue.Var 0)
          (ir.CompilerIrValue.Var 1)
          (ast.AstType.String)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ib0)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.Var 2))))
      (ir.compiler-ir-block-builder-push!
        (&mut bb)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ib0)))
      (ir.compiler-ir-instr-builder-push!
        (&mut ibm)
        (ir.CompilerIrInstr.Return
          (ir.CompilerIrMaybeValue.Some (ir.CompilerIrValue.I64 0))))
      (ir.compiler-ir-block-builder-push!
        (&mut bbm)
        (ir.CompilerIrBlock.Block l0 (ir.compiler-ir-instr-builder-to-seq ibm)))
      (set!
        (array-ref fn-arr 0)
        (ir.CompilerIrFunction.Function
          f-name
          (ir.compiler-ir-param-builder-to-seq pb)
          (ast.AstType.I64)
          3
          (ir.compiler-ir-block-builder-to-list bb)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (set!
        (array-ref fn-arr 1)
        (ir.CompilerIrFunction.Function
          f-main-name
          (ir.compiler-ir-param-seq-empty)
          (ast.AstType.I64)
          1
          (ir.compiler-ir-block-builder-to-list bbm)
          (ir.CompilerIrFunctionAbi.Ordinary)
          false))
      (let
        [prog
          (ir.CompilerIrProgram.Program
            (ir.compiler-ir-global-seq-empty)
            (ir.CompilerIrFunctionSeq fn-arr 2)
            (ir.compiler-ir-extern-seq-empty)
            (ir.CompilerIrReturnStorageAuthority.None))]
        [u
          (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
            bs-mir
            pools
            prog
            (be_state.CompilerBackendTarget.Linux)
            (be_state.CompilerBackendMode.Scalar)
            (ir.compiler-source-spans-empty)
            true
            false
            ps)
            [(Ok u) u]
            [(Err _) (io.panic "string stride gep mir emit failed")])]
        (test.assert-i64-eq
          (unit-fn-op-count (& u) "ir_str_gep" mir_obj.mir-op-shift-imm)
          1
          "a 16-byte Gep stride must shift a staged index in -O1 MIR")
        (test.assert-i64-eq
          (unit-fn-op-count (& u) "ir_str_gep" mir_obj.mir-op-lea-idx)
          1
          "the shifted index must be added with one lea")))))

;; The rsp stores at displacement `disp` left in `b`.
(define (rsp-stores-at [b : (& mir_obj.MirFnBuilder)] [disp : i64]) : i64
  (let
    [n : i64 0]
    (for [i (iterator.range 0 b.instrs.len)]
      (let
        [ins : mir_obj.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        (when
          (and
            (or (= op mir_obj.mir-op-store-r) (= op mir_obj.mir-op-store-i))
            (= (cast ins.src1 : i64) mir_leaf.r-rsp)
            (= (mir_obj.mir-instr-disp ins) disp))
          (+= n 1))))
    n))

(test
  mir-leaf-dead-spill-store-elimination-keeps-read-slots
  ;; Six spill words at rsp+16.. : word 0 read by a lea, word 1 by a 4-byte
  ;; load of its upper half, word 2 by an alu-mr, word 3 (a packed-disp
  ;; store-i) by a packed-disp cmp-mi; words 4 and 5 are never read. The line
  ;; rows (packed 1..3) move with the instructions they start at.
  (let
    [b (mir_obj.mir-fn-builder-new)]
    [cand : (__tl_dyn-array bool) (__tl_make-array bool 6)]
    [rsp : i64 mir_leaf.r-rsp]
    [rax : i64 mir_leaf.r-rax]
    [rcx : i64 mir_leaf.r-rcx]
    (for [k (iterator.range 0 6)]
      (set! (array-ref cand k) true))
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_leaf.rsp-store-r! (&mut b) rax 16)
    (mir_leaf.rsp-store-r! (&mut b) rax 24)
    (mir_leaf.rsp-store-r! (&mut b) rax 32)
    (mir_leaf.rsp-store-i! (&mut b) 7 40)
    (mir_obj.mir-fn-builder-note-loc! (&mut b) 1)
    (mir_leaf.rsp-store-r! (&mut b) rax 48)
    (mir_leaf.rsp-store-i! (&mut b) 9 56)
    (mir_obj.mir-fn-builder-note-loc! (&mut b) 2)
    (mir_leaf.mem!
      (&mut b)
      mir_obj.mir-op-lea-idx
      8
      rcx
      rsp
      mir_leaf.no-reg
      0
      0
      16)
    (mir_leaf.mem!
      (&mut b)
      mir_obj.mir-op-load
      4
      rcx
      rsp
      mir_leaf.no-reg
      0
      0
      28)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-alu-mr
      8
      mir_obj.mir-alu-add
      rcx
      rsp
      mir_leaf.no-reg
      0
      0
      32)
    (mir_leaf.rsp-cmp-i! (&mut b) 4 40 0)
    (mir_obj.mir-fn-builder-note-loc! (&mut b) 3)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-ret
      0
      0
      0
      0
      0
      0
      0
      0)
    (let
      [ends (mir_leaf.tail-ends-new)]
      (mir_leaf.drop-dead-spill-stores!
        (&mut b)
        (& (mir_leaf.DseSlots 16 cand))
        (&mut ends)))
    (test.assert-i64-eq b.instrs.len 9 "only the two unread stores go")
    (for [d (iterator.range 0 4)]
      (test.assert-i64-eq
        (rsp-stores-at (& b) (+ 16 (* d 8)))
        1
        "a store to a read spill word stays"))
    (test.assert-i64-eq (rsp-stores-at (& b) 48) 0 "unread store-r is dropped")
    (test.assert-i64-eq (rsp-stores-at (& b) 56) 0 "unread store-i is dropped")
    (test.assert-i64-eq b.locs.len 6 "every line row stays")
    (test.assert-i64-eq
      (array-ref b.locs.slots 0)
      4
      "a dropped store's row moves to the next kept instruction")
    (test.assert-i64-eq
      (array-ref b.locs.slots 2)
      4
      "a row after the dropped stores follows its instruction")
    (test.assert-i64-eq
      (array-ref b.locs.slots 4)
      8
      "the last row still starts at the ret")))

(define (push-ins!
  [b : (&mut mir_obj.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [d : i64]
  [s1 : i64]
  [s2 : i64]
  [imm : i64]) : unit
  (mir_obj.mir-fn-builder-push-instr! b op w 0 d s1 s2 0 0 imm))

(define (count-ops [b : (& mir_obj.MirFnBuilder)] [op : i64]) : i64
  (let
    [n : i64 0]
    (for [i (iterator.range 0 b.instrs.len)]
      (when (= (cast (array-ref b.instrs.slots i).op : i64) op) (+= n 1)))
    n))

;; Two framed returns: block 0 tests %rdi and returns `v0` unless the `jcc`
;; skips to block 1, which returns 2; each through its own
;; `add $16, %rsp; pop %rbx; ret`.
(define (two-return-fn [v0 : i64]) : mir_obj.MirFnBuilder
  (let
    [b (mir_obj.mir-fn-builder-new)]
    [rsp : i64 abi.compiler-reg-id-rsp]
    [rbx : i64 abi.compiler-reg-id-rbx]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (push-ins! (&mut b) mir_obj.mir-op-push-r 8 0 rbx 0 0)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-alu-ri
      8
      mir_obj.mir-alu-sub
      rsp
      0
      0
      0
      0
      16)
    (push-ins! (&mut b) mir_obj.mir-op-cmp-ri 8 0 abi.compiler-reg-id-rdi 0 0)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-jcc
      0
      5
      0
      0
      0
      0
      0
      1)
    (push-ins! (&mut b) mir_obj.mir-op-mov-ri 8 0 0 0 v0)
    (for [k (iterator.range 0 2)]
      (when
        (= k 1)
        (mir_obj.mir-fn-builder-begin-block! (&mut b))
        (push-ins! (&mut b) mir_obj.mir-op-mov-ri 8 0 0 0 2))
      (mir_obj.mir-fn-builder-push-instr!
        (&mut b)
        mir_obj.mir-op-alu-ri
        8
        mir_obj.mir-alu-add
        rsp
        0
        0
        0
        0
        16)
      (push-ins! (&mut b) mir_obj.mir-op-pop-r 8 rbx 0 0 0)
      (push-ins! (&mut b) mir_obj.mir-op-ret 0 0 0 0 0))
    b))

;; The `ret`s of `b`, as `compact-block!` records them.
(define (tail-ends-of [b : (& mir_obj.MirFnBuilder)]) : mir_leaf.TailEnds
  (let
    [t (mir_leaf.tail-ends-new)]
    [bi : i64 0]
    (for [i (iterator.range 0 b.instrs.len)]
      (while (and
        (< (+ bi 1) b.block-starts.len)
        (<= (array-ref b.block-starts.slots (+ bi 1)) i))
        (+= bi 1))
      (when
        (= (cast (array-ref b.instrs.slots i).op : i64) mir_obj.mir-op-ret)
        (i64_vec.push-ref! (&mut t.at) i)
        (i64_vec.push-ref! (&mut t.lo) (array-ref b.block-starts.slots bi))))
    t))

(test
  mir-tail-merge-folds-a-skipped-copy-into-its-jcc
  (let
    [same (two-return-fn 2)]
    [split (two-return-fn 1)]
    (let
      [same-ends (tail-ends-of (& same))]
      [split-ends (tail-ends-of (& split))]
      (mir_leaf.merge-tails! (&mut same) (& same-ends))
      (mir_leaf.merge-tails! (&mut split) (& split-ends)))
    (test.assert-i64-eq
      (count-ops (& same) mir_obj.mir-op-ret)
      1
      "the skipped copy of `mov $2; add; pop; ret` is dropped")
    (test.assert-i64-eq
      (count-ops (& same) mir_obj.mir-op-jcc)
      0
      "its `jcc` is gone")
    (test.assert-i64-eq
      (count-ops (& same) mir_obj.mir-op-jcc-local)
      1
      "an inverted `jcc` jumps to the kept copy instead")
    (test.assert-i64-eq
      (count-ops (& same) mir_obj.mir-op-local)
      1
      "the kept copy gets one local label")
    (test.assert-i64-eq
      (array-ref same.instrs.slots (+ (array-ref same.block-starts.slots 1) 1)).imm
      2
      "block 1 starts at that label, then its own `mov $2, %eax`")
    (test.assert-i64-eq
      (count-ops (& split) mir_obj.mir-op-ret)
      2
      "a shared epilogue after different results would cost a `jmp`: kept")))

(test
  mir-dead-store-drop-then-tail-merge-keeps-a-noreturn-end
  ;; A last block that stores a dead and a read spill word, then ends in a
  ;; `never` call: it records no tail, and Win64 closes on its final call.
  (let
    [b (two-return-fn 2)]
    [cand : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    (set! (array-ref cand 0) true)
    (set! (array-ref cand 1) true)
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_leaf.rsp-store-r! (&mut b) mir_leaf.r-rax 0)
    (mir_leaf.rsp-store-r! (&mut b) mir_leaf.r-rax 8)
    (mir_leaf.rsp-cmp-i! (&mut b) 4 8 0)
    (push-ins! (&mut b) mir_obj.mir-op-call-sym 0 0 0 0 0)
    (let
      [ends (tail-ends-of (& b))]
      (mir_leaf.drop-dead-spill-stores!
        (&mut b)
        (& (mir_leaf.DseSlots 0 cand))
        (&mut ends))
      (mir_leaf.merge-tails! (&mut b) (& ends)))
    (test.assert-i64-eq
      (count-ops (& b) mir_obj.mir-op-ret)
      1
      "the skipped epilogue copy still folds")
    (test.assert-i64-eq (rsp-stores-at (& b) 0) 0 "the unread store is dropped")
    (test.assert-i64-eq (rsp-stores-at (& b) 8) 1 "the read store stays")
    (test.assert-i64-eq
      (cast (array-ref b.instrs.slots (- b.instrs.len 1)).op : i64)
      mir_obj.mir-op-call-sym
      "the function still ends in its call")
    (test.assert-i64-eq
      (- b.instrs.len (array-ref b.block-starts.slots 2))
      3
      "block 2 starts at its kept store")))

;; `two-return-fn` with --debug line rows and a dead spill store before its
;; `cmp` and between each `mov $2` and its epilogue. Block 1 starts at row 7, or
;; on the row its skipped copy left (6).
(define (two-return-fn-with-rows [own-row? : bool]) : mir_obj.MirFnBuilder
  (let
    [src (two-return-fn 2)]
    [b (mir_obj.mir-fn-builder-new)]
    [row-at : (Array i64 12)
      (array
        1
        0
        3
        0
        5
        0
        6
        0
        (if own-row?
          7
          0)
        0
        0
        9)]
    [store-row : (Array i64 12) (array 0 0 2 0 0 0 0 0 0 8 0 0)]
    (for [i (iterator.range 0 src.instrs.len)]
      (let
        [ins (array-ref src.instrs.slots i)]
        (when
          (or (= i 0) (= i 8))
          (mir_obj.mir-fn-builder-begin-block! (&mut b)))
        (when
          (or (= i 2) (= i 5) (= i 9))
          (mir_obj.mir-fn-builder-note-loc! (&mut b) (array-ref store-row i))
          (mir_leaf.rsp-store-r! (&mut b) mir_leaf.r-rax 0))
        (mir_obj.mir-fn-builder-note-loc! (&mut b) (array-ref row-at i))
        (mir_obj.mir-fn-builder-push-instr!
          (&mut b)
          (cast ins.op : i64)
          (cast ins.width : i64)
          (cast ins.cc : i64)
          (cast ins.dst : i64)
          (cast ins.src1 : i64)
          (cast ins.src2 : i64)
          (cast ins.scale : i64)
          (cast ins.flags : i64)
          ins.imm)))
    b))

(test
  mir-line-rows-follow-dead-store-drop-and-tail-merge
  (for [own (iterator.range 0 2)]
    (let
      [b (two-return-fn-with-rows (= own 1))]
      [cand : (__tl_dyn-array bool) (__tl_make-array bool 1)]
      [ends (tail-ends-of (& b))]
      ;; (instruction, row) pairs: the dropped copy's rows 5 and 6 go; row 6
      ;; stays only where block 1 relied on it.
      [want : (Array i64 12)
        (array
          0
          1
          2
          2
          2
          3
          4
          (if (= own 1)
            7
            6)
          6
          8
          8
          9)]
      (set! (array-ref cand 0) true)
      (mir_leaf.drop-dead-spill-stores!
        (&mut b)
        (& (mir_leaf.DseSlots 0 cand))
        (&mut ends))
      (test.assert-i64-eq (rsp-stores-at (& b) 0) 0 "the dead stores go")
      (mir_leaf.merge-tails! (&mut b) (& ends))
      (test.assert-i64-eq
        (count-ops (& b) mir_obj.mir-op-ret)
        1
        "the copies match once their dead stores are gone")
      (test.assert-i64-eq b.instrs.len 9 "the kept copy ends the function")
      (test.assert-i64-eq b.locs.len 12 "rows of the dropped copy go")
      (for [k (iterator.range 0 12)]
        (test.assert-i64-eq
          (array-ref b.locs.slots k)
          (array-ref want k)
          "each row starts at its own instruction")))))

;; The same function behind a page-probing prologue (row 20; its loop is block
;; 1), with the dead spill word above the one each page touch reads.
(define (page-probed-fn) : mir_obj.MirFnBuilder
  (let
    [src (two-return-fn-with-rows true)]
    [b (mir_obj.mir-fn-builder-new)]
    [none : (Array i64 8) (array 0 0 0 0 0 0 0 0)]
    [lc : i64 0]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) 20)
    (mir_leaf.emit-prologue! (&mut b) false (& none) 0 12304 false)
    (for [i (iterator.range 0 src.instrs.len)]
      (let
        [ins (array-ref src.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        (for [bi (iterator.range 0 src.block-starts.len)]
          (when
            (= (array-ref src.block-starts.slots bi) i)
            (mir_obj.mir-fn-builder-begin-block! (&mut b))))
        (when
          (and (< lc src.locs.len) (= (array-ref src.locs.slots lc) i))
          (mir_obj.mir-fn-builder-note-loc!
            (&mut b)
            (array-ref src.locs.slots (+ lc 1)))
          (+= lc 2))
        (if (= op mir_obj.mir-op-store-r)
          (mir_leaf.rsp-store-r! (&mut b) mir_leaf.r-rax 8)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            op
            (cast ins.width : i64)
            (cast ins.cc : i64)
            (cast ins.dst : i64)
            (cast ins.src1 : i64)
            (cast ins.src2 : i64)
            (cast ins.scale : i64)
            (cast ins.flags : i64)
            (if (= op mir_obj.mir-op-jcc)
              (+ ins.imm 3)
              ins.imm)))))
    b))

(test
  mir-dead-store-drop-and-tail-merge-behind-a-page-probe
  (let
    [b (page-probed-fn)]
    [cand : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [ends (tail-ends-of (& b))]
    [probe : i64 (array-ref b.block-starts.slots 3)]
    [want : (Array i64 12) (array 0 1 2 2 2 3 4 7 6 8 8 9)]
    (set! (array-ref cand 0) true)
    (set! (array-ref cand 1) true)
    (test.assert-i64-eq
      (count-ops (& b) mir_obj.mir-op-cmp-rr)
      1
      "the prologue probes its pages in a loop")
    (mir_leaf.drop-dead-spill-stores!
      (&mut b)
      (& (mir_leaf.DseSlots 0 cand))
      (&mut ends))
    (test.assert-i64-eq (rsp-stores-at (& b) 8) 0 "the dead stores go")
    (mir_leaf.merge-tails! (&mut b) (& ends))
    (test.assert-i64-eq
      (count-ops (& b) mir_obj.mir-op-ret)
      1
      "the recorded tails still name the returns")
    (test.assert-i64-eq
      (count-ops (& b) mir_obj.mir-op-jcc)
      1
      "only the probe loop's `jcc` is left")
    (test.assert-i64-eq
      (array-ref b.block-starts.slots 1)
      1
      "the probe loop still starts after its bound")
    (test.assert-i64-eq
      (array-ref b.block-starts.slots 3)
      probe
      "the body still starts after the probe")
    (test.assert-i64-eq b.instrs.len (+ probe 9) "the kept copy ends the code")
    (test.assert-i64-eq (array-ref b.locs.slots 1) 20 "the prologue's row")
    (test.assert-i64-eq b.locs.len 14 "rows of the dropped copy go")
    (for [k (iterator.range 0 6)]
      (test.assert-i64-eq
        (array-ref b.locs.slots (+ (* k 2) 2))
        (+ probe (array-ref want (* k 2)))
        "each row starts at its own instruction")
      (test.assert-i64-eq
        (array-ref b.locs.slots (+ (* k 2) 3))
        (array-ref want (+ (* k 2) 1))
        "rows keep their order"))))

(test
  mir-tail-merge-matches-calls-by-symbol-past-dead-stores
  ;; Each copy of `(g a b)` interns `g` anew and stores its result to a dead
  ;; spill word of its own.
  (let
    [src
      "(define (g [a : i64] [b : i64]) (:cold) : i64
  (if (> a b) (- a b) (+ (* a 3) b)))
(define (f [a : i64] [b : i64]) (:cold) : i64
  (if (> a b) (- a 1) (+ (* a 5) b)))
(define (same_callee [a : i64] [b : i64]) (:cold) : i64
  (when (= a 5) (return (g a b)))
  (when (= b 9) (return (g a b)))
  (g a b))
(define (two_callees [a : i64] [b : i64]) (:cold) : i64
  (when (= a 5) (return (g a b)))
  (when (= b 9) (return (f a b)))
  (g a b))
(define (main) : i64
  (bit-and
    (+ (+ (same_callee 5 2) (same_callee 1 9))
       (+ (two_callees 5 2) (two_callees 1 9)))
    127))
"]
    [same : MirFnShape (src-fn-shape src 1 "same_callee")]
    [two : MirFnShape (src-fn-shape src 1 "two_callees")]
    (test.assert-true (and same.found two.found) "both emit via MIR")
    (test.assert-i64-eq same.calls 1 "the two early calls of `g` share a copy")
    (test.assert-i64-eq two.calls 2 "calls of different functions stay apart")))

(test
  mir-tail-merge-runs-like-legacy
  ;; Several framed returns that share result stores and epilogues run to
  ;; the legacy exit code at -O1.
  (let
    [src
      "(defstruct Pair (a i64) (b i64))
(define (mk [x : i64]) (:cold) : Pair
  (Pair (* x 3) (+ x 7)))
(define (pick3 [x : i64] [y : i64] [z : i64]) (:cold) : Pair
  (let [p : Pair (mk x)] [q : Pair (mk y)]
    (when (< x 0) (return (Pair (+ p.a z) q.b)))
    (when (= y 3) (return (Pair (+ q.b p.b) z)))
    (when (> z 10) (return (Pair (- p.a q.a) z)))
    (Pair (+ (+ p.a q.b) z) (+ p.b 1))))
(define (sum3 [x : i64] [y : i64] [z : i64]) (:cold) : i64
  (let [r : Pair (pick3 x y z)]
    (when (= r.a 0) (return (+ r.b 5)))
    (when (= r.b 0) (return (+ r.a 9)))
    (+ (* r.a 2) r.b)))
(define (sum3_of [x : i64] [y : i64]) (:cold) : i64
  (when (= x 5) (return (sum3 x y 2)))
  (when (= y 9) (return (sum3 x y 2)))
  (sum3 x y 2))
(define (main) : i64
  (bit-and
    (+
      (+ (sum3 -2 4 1) (+ (sum3 2 3 4) (+ (sum3 5 6 20) (sum3 1 2 3))))
      (+ (sum3_of 5 3) (+ (sum3_of 4 9) (* (sum3_of 2 8) 3))))
    127))
"]
    (when
      (cfg linux true false)
      (let
        [cnt : i64 0]
        [_mk (fs.mkdir-status "target")]
        [_mk2 (fs.mkdir-status "target/exp")]
        [_mk3 (fs.mkdir-status "target/exp/c293")]
        [mir-obj : String
          (mir-group-emit-object
            src
            (be_state.CompilerBackendTarget.Linux)
            1
            true
            (&mut cnt))]
        [txt-obj : String
          (mir-group-emit-object
            src
            (be_state.CompilerBackendTarget.Linux)
            1
            false
            (&mut cnt))]
        (test.assert-true (>= cnt 3) "the test functions route through MIR")
        (test.assert-i64-eq
          (mir-group-link-run
            (& mir-obj)
            "target/exp/c293/tails_mir.o"
            "target/exp/c293/tails_mir.bin")
          (mir-group-link-run
            (& txt-obj)
            "target/exp/c293/tails_txt.o"
            "target/exp/c293/tails_txt.bin")
          "tail-merged MIR binary exit code must match legacy")))))

;; C293: the remaining common -O1 fallbacks: a Global branch condition,
;; unproven shift counts (guarded, also from a Global), String words to a
;; Platform callee, function descriptors, a tag compare on a word group and a
;; copy whose tail has no free GP register. `(:cold)` keeps each out of line.
(define (coverage-tail-program-source [mode : i64]) : String
  (str_cat.str-cat
    "(define (stub-exit [code : i64]) : never
  (cfg windows unit (unsafe (syscall 231 code)))
  (stub-exit code))
(unsafe
  (define (stub-shift-at [site : (Ptr i64)] [n : i64] [w : i64] [u? : bool])
    (:export-symbol \"tl_shift_abort_at\") : never
    (stub-exit (bit-and (+ (+ (* n 3) w) (if u? 100 0)) 255))))
(defenum MaybeI (Nothing) (Just i64))
(defstruct Rec3 (a i64) (b i64) (c i64))
(defenum Holder (Wrap i64 MaybeI) (Flat i64 i64 i64))
(define g_on : bool false)
(define g_cnt : i64 3)
(define g_cnt8 : u8 (cast 2 : u8))
(define (set_globals [n : i64]) (:cold) : unit
  (set! g_on (> n 0))
  (set! g_cnt n))
(define (flag_branch [x : i64]) (:cold) : i64
  (if g_on (+ x 1) (- x 1)))
(define (shift_global [x : i64] [y : u32]) (:cold) : i64
  (+ (shl x g_cnt) (cast (shr y g_cnt8) : i64)))
(define (shift_i64 [x : i64] [n : i64]) (:cold) : i64
  (bit-xor (shl x n) (shr x n)))
(define (shift_i32 [x : i32] [n : i32]) (:cold) : i32
  (shl x n))
(define (shift_u64 [x : u64] [n : u64]) (:cold) : u64
  (shr x n))
(define (fn_inc [x : i64]) (:cold) : i64 (+ x 1))
(define (fn_dec [x : i64]) (:cold) : i64 (- x 1))
(define (fn_pick [c : bool]) (:cold) : (-> i64 i64)
  (if c fn_inc fn_dec))
(define (tag_compare [h : (& Holder)]) (:cold) : i64
  (match (deref h) [(Wrap k (Just v)) (+ k v)] [(Wrap k (Nothing)) (* k 5)] [(Flat a b c) (+ a (* b c))]))
(unsafe
  (define (copy_no_gp [pp : (Ptr (MutPtr Rec3))] [w : (Ptr i64)]) (:cold) : i64
    (unsafe
      (let
        [a : i64 (ptr-read w)] [b : i64 (ptr-read (ptr-offset w 1))]
        [c : i64 (ptr-read (ptr-offset w 2))] [d : i64 (ptr-read (ptr-offset w 3))]
        [e : i64 (* a b)] [f : i64 (* c d)] [g : i64 (* a c)] [h : i64 (* b d)]
        [i : i64 (* a d)] [j : i64 (* b c)]
        [dst : (MutPtr Rec3) (ptr-read pp)] [src : (MutPtr Rec3) (ptr-read (ptr-offset pp 1))]
        (ptr-write! dst (ptr-read src))
        (+ (+ (+ e f) (+ g h)) (+ (+ i j) (+ (+ a b) (+ c d))))))))
(define (main) : i64
  (let
    [mode : i64 "
    (string.int->string mode)
    "]
    [h1 : Holder (Wrap 1 (Just 7))] [h2 : Holder (Flat 2 3 4)]
    [h3 : Holder (Wrap 3 (Nothing))]
    [r1 : Rec3 (Rec3 4 5 6)] [r2 : Rec3 (Rec3 0 0 0)]
    [ws : (Array i64 4) (array 1 2 3 4)]
    [ps : (Array (MutPtr Rec3) 2) (array (unsafe (ptr-addr-of r2)) (unsafe (ptr-addr-of r1)))]
    [ov : (Array i32 7) (array 10 11 12 13 14 15 16)]
    [ovp : (Ptr i32) (unsafe (ptr-cast (ptr-addr-of ov) : (Ptr i32)))]
    [ops : (Array (Ptr i32) 2) (array ovp (unsafe (ptr-offset ovp 1)))]
    [s : i64 0]
    (set_globals 0)
    (set! s (+ s (flag_branch 10)))
    (set_globals 4)
    (set! s (+ s (+ (flag_branch 10) (shift_global 3 (cast 40 : u32)))))
    (set! s (+ s (+ (shift_i64 -77 5) (cast (shift_i32 (cast 3 : i32) (cast 31 : i32)) : i64))))
    (set! s (+ s (cast (shift_u64 (cast -1 : u64) (cast 60 : u64)) : i64)))
    (set! s (+ s (+ ((fn_pick true) 100) (* 3 ((fn_pick false) 100)))))
    (set! s (+ s (+ (tag_compare (& h1)) (+ (tag_compare (& h2)) (tag_compare (& h3))))))
    (set! s (+ s (unsafe (copy_no_gp (ptr-cast (ptr-addr-of ps) : (Ptr (MutPtr Rec3)))
                                     (ptr-cast (ptr-addr-of ws) : (Ptr i64))))))
    (set! s (+ s (+ r2.a (+ (* r2.b 2) (* r2.c 3)))))
    ;; An overlapping copy to a lower address must not reload stored bytes.
    (set! s (+ s (unsafe (copy_no_gp (ptr-cast (ptr-addr-of ops) : (Ptr (MutPtr Rec3)))
                                     (ptr-cast (ptr-addr-of ws) : (Ptr i64))))))
    (let [k : i64 0]
      (while (< k 7) (set! s (+ s (* k (cast (unsafe (ptr-read (ptr-offset ovp k))) : i64)))) (set! k (+ k 1))))
    (when (= mode 1) (set! s (shift_i64 s (- 0 mode))))
    (when (= mode 2) (set! s (shift_i64 s (* mode 33))))
    (when (= mode 3) (set! s (cast (shift_i32 (cast s : i32) (cast (+ mode 30) : i32)) : i64)))
    (when (= mode 4) (set! s (cast (shift_u64 (cast s : u64) (cast (- 0 mode) : u64)) : i64)))
    (when (= mode 5) (set_globals 65) (set! s (shift_global s (cast 1 : u32))))
    (bit-and s 127)))
"))

(test
  mir-coverage-tail-shapes-match-legacy
  (let
    [src0 (coverage-tail-program-source 0)]
    (match (backend.compiler-backend-lower-source-for-target
      (string.copy (& src0))
      (be_state.CompilerBackendTarget.Linux))
      [(Ok prog spans owner)
        (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
          [(Program opt-prog opt-spans)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [st
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! st 1)
              (be_state.compiler-backend-state-set-closed-link! st true)
              (let
                [u
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    st
                    pools
                    opt-prog
                    (be_state.CompilerBackendTarget.Linux)
                    (be_state.CompilerBackendMode.Scalar)
                    opt-spans
                    true
                    false
                    ps)
                    [(Ok u) u]
                    [(Err e) (io.panic (deref e).message)])]
                [shifts : (Array String 4)
                  (array "shift_global" "shift_i64" "shift_i32" "shift_u64")]
                [plain : (Array String 4)
                  (array "flag_branch" "fn_pick" "tag_compare" "copy_no_gp")]
                (for [k (iterator.range 0 4)]
                  (test.assert-true
                    (and
                      (>=
                        (unit-fn-op-count
                          (& u)
                          (& (array-ref shifts k))
                          mir_obj.mir-op-shift-cl)
                        1)
                      (>=
                        (unit-fn-op-count
                          (& u)
                          (& (array-ref shifts k))
                          mir_obj.mir-op-call-sym)
                        1))
                    (str_cat.str-cat
                      "a guarded shift must emit via -O1 MIR: "
                      (string.copy (& (array-ref shifts k))))))
                (for [k (iterator.range 0 4)]
                  (test.assert-true
                    (>=
                      (unit-fn-op-count
                        (& u)
                        (& (array-ref plain k))
                        mir_obj.mir-op-ret)
                      0)
                    (str_cat.str-cat
                      "must emit via -O1 MIR: "
                      (string.copy (& (array-ref plain k))))))
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))))])]
      [(Err diag) (io.panic (deref diag).message)]))
  (let
    ;; Mode 0 exits with the folded results; every other one aborts in a shift
    ;; guard whose handler exits with `count * 3 + width` (+ 100 if unsigned).
    [codes : (Array i64 6) (array -1 61 6 131 152 3)]
    (for [mode (iterator.range 0 6)]
      (let
        [src (coverage-tail-program-source mode)]
        [mir-out (checked-ops-build-run (& src) 1 true 9)]
        [txt-out (checked-ops-build-run (& src) 1 false 0)]
        (test.assert-true
          (string.eq (& mir-out) (& txt-out))
          "coverage tail MIR must match legacy exit code")
        (when
          (and (cfg linux true false) (> mode 0))
          (test.assert-true
            (string.is-string-prefix-at
              (& mir-out)
              (&
                (str_cat.str-cat
                  (string.int->string (array-ref codes mode))
                  "|"))
              0)
            "a rejected count reaches the handler with its width and sign"))))))

(test
  mir-platform-call-passes-string-words
  ;; The sixth argument's two words do not fit in %r9, so both go to the stack
  ;; and the seventh argument takes %r9, as the legacy bank walk places them.
  (match (backend.compiler-backend-lower-source-for-target
    "(extern (str-sink [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [m : String] [g : i64]) : i64
  (:symbol \"str_sink_c\"))
(define (str_platform [m : String] [k : i64]) (:cold) : i64
  (str-sink 1 2 3 4 5 m k))
(define (main) : i64 (str_platform \"abc\" 7))
"
    (be_state.CompilerBackendTarget.Linux))
    [(Ok prog spans owner)
      (match (opt.optimize-program-with-spans-and-level (& prog) spans 1)
        [(Program opt-prog opt-spans)
          (let
            [pools (ast.ast-node-pool-reader-context-current)]
            [ps (profile_state.compiler-profile-state-new)]
            [st
              (be_state.compiler-backend-state-new
                (ci.intern-compat-state-capture-active))]
            (be_state.compiler-backend-state-set-opt-level! st 1)
            (be_state.compiler-backend-state-set-closed-link! st true)
            (let
              [u
                (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                  st
                  pools
                  opt-prog
                  (be_state.CompilerBackendTarget.Linux)
                  (be_state.CompilerBackendMode.Scalar)
                  opt-spans
                  true
                  false
                  ps)
                  [(Ok u) u]
                  [(Err e) (io.panic (deref e).message)])]
              [words : i64 0]
              [last-reg : bool false]
              (for [fi (iterator.range 0 u.fn-units.len)]
                (when
                  (string.contains
                    (& (array-ref u.fn-units.slots fi).symbol)
                    "str_platform")
                  (let
                    [start : i64 (array-ref u.fn-units.slots fi).instr-start]
                    [len : i64 (array-ref u.fn-units.slots fi).instr-len]
                    (for [ii (iterator.range start (+ start len))]
                      (let
                        [ins : mir_obj.MirInstr
                          (array-ref u.fn-instrs.slots ii)]
                        [op : i64 (cast ins.op : i64)]
                        (when (= op mir_obj.mir-op-call-sym) (break))
                        (when
                          (and
                            (= op mir_obj.mir-op-store-r)
                            (= (cast ins.src1 : i64) mir_leaf.r-rsp)
                            (or (= ins.imm 0) (= ins.imm 8)))
                          (set! words (bit-or words (+ 1 (shr ins.imm 3)))))
                        (when
                          (and
                            (or
                              (= op mir_obj.mir-op-mov-rr)
                              (= op mir_obj.mir-op-load))
                            (= (cast ins.dst : i64) 9))
                          (set! last-reg true)))))))
              (test.assert-i64-eq words 3 "both String words are stack slots")
              (test.assert-true last-reg "the next argument takes %r9")
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas owner))))])]
    [(Err diag) (io.panic (deref diag).message)]))

;; Small COFF programs admit plain guards in function sections. Located
;; ones use MIR above the section limit. Pass the count directly to the
;; production policy so both cases need only one fixture function.
(define (win64-abort-unit [check : (& str)] [caller? : bool] [located? : bool]) : mir_obj.MirObjectUnit
  (let
    [target (be_state.CompilerBackendTarget.Windows)]
    [prog
      (irt.program
        (str_cat.str-cat
          "extern @tl_oob_abort symbol \"six\" : (-> u64 u64 u64 u64 u64 u64 u64) abi c
extern @tl_div_abort symbol \"wrong_div\" : (-> u64) abi c
extern @tl_shift_abort symbol \"wrong_shift\" : (-> u64) abi c
function @probe(x=%0:u64, n=%1:u64) -> u64 vars 4 {
entry:
  "
          (if caller?
            "%2 = call tl_oob_abort(%0, %1, 3, 4, 5, 6) : u64\n  "
            "")
          (string.copy check)
          "\n  return %0\n}"))]
    [spans (ir.compiler-source-spans-empty)]
    [st
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [bases (ast.ast-node-pool-reader-type-segment-bases)]
    [scratch (arena.make)]
    [sink (mir_obj.mir-data-sink-attach! st target)]
    (be_state.compiler-backend-state-set-opt-level! st 1)
    (be_state.compiler-backend-state-set-emission-target-policy!
      st
      (be_state.compiler-backend-target-policy-new target))
    (be_state.compiler-backend-state-set-function-sections!
      st
      (if located?
        (+ 1 be_state.compiler-backend-coff-function-section-limit)
        1))
    (when
      located?
      (set!
        spans
        (ir.compiler-source-spans-insert-instr-located
          spans
          (ir.compiler-ir-symbol-typed-id (ir.compiler-ir-test-symbol "probe"))
          (& (irt.instr (string.copy check)))
          (ci.intern "probe.tl")
          (ast.ast-source-span 2 3 2 4))))
    (match (ir.compiler-ir-clone-program-shell
      (ast.ast-node-pool-reader-context-current)
      (& prog))
      [(Program _ fns exts _)
        ;; IR text gives both identities IR symbols. Source lowering keeps
        ;; the parsed spelling as the source id, where the alias can collide
        ;; with a fixed fault builtin.
        (for [i (iterator.range 0 exts.len)]
          (match (ir.compiler-ir-extern-seq-ref (& exts) i)
            [(Extern
                id
                _
                name
                ty
                abi
                link
                inputs
                provided
                storage
                data?
                global
                cold?)
              (set!
                (array-ref exts.slots i)
                (ir.CompilerIrExtern.Extern
                  id
                  (ci.intern (ir.compiler-ir-symbol-text id))
                  name
                  ty
                  abi
                  link
                  inputs
                  provided
                  storage
                  data?
                  global
                  cold?))]))
        (let
          [func (ir.compiler-ir-function-seq-ref (& fns) 0)]
          [plan
            (match (data.compiler-backend-runtime-plan-with-backend-state
              st
              prog)
              [(Ok p) p]
              [(Err _) (io.panic "abort plan")])]
          [pi
            (facts.compiler-backend-program-index-build-with-backend-state-and-profile-state
              st
              bases
              fns
              exts
              (profile_state.compiler-profile-state-new))]
          [idx
            (be_state.compiler-backend-source-span-index-build-with-backend-state
              st
              (ir.compiler-source-spans-empty))]
          (match (mir_leaf.mir-try-emit-leaf-function!
            bases
            target
            plan
            pi
            (& func)
            (arena.raw-handle scratch)
            0
            -1
            (& spans)
            (& idx))
            [(Some _) unit]
            [(None) (io.panic "Win64 abort probe missed MIR")]))])
    (arena.destroy-safe! scratch)
    (mir_obj.mir-data-sink-finish
      sink
      (text_buf.append
        (text_buf.empty)
        (scalar.compiler-backend-abort-table-trailer
          target
          false
          0
          (mir_obj.mir-data-sink-abort-kinds sink.address)
          false
          false)))))

;; Follow the guard's taken edge. The successful return's stack restores
;; precede the cold stub in layout but never execute on this path.
(define (abort-call-depth [u : (& mir_obj.MirObjectUnit)] [caller? : bool]) : i64
  (let
    [depth : i64 0]
    [args : i64 0]
    [cold? false]
    [i : i64 0]
    (while (< i u.fn-instrs.len)
      (let
        [ins (array-ref u.fn-instrs.slots i)]
        [op (cast ins.op : i64)]
        (+= i 1)
        (cond
          [(= op mir_obj.mir-op-jcc)
            (set! cold? true)
            (set! i (array-ref u.fn-block-starts.slots ins.imm))]
          [(= op mir_obj.mir-op-push-r) (+= depth 8)]
          [(= (mir_obj.mir-instr-written-reg ins) mir_leaf.r-rsp)
            (test.assert-true
              (and
                (= op mir_obj.mir-op-alu-ri)
                (= (cast ins.cc : i64) mir_obj.mir-alu-sub))
              "unexpected stack adjustment")
            (+= depth ins.imm)]
          [(and
              (= op mir_obj.mir-op-store-i)
              (= (cast ins.src1 : i64) mir_leaf.r-rsp))
            (let
              [off (mir_obj.mir-instr-disp ins)]
              (when (= off 32) (set! args (bit-or args 1)))
              (when (= off 40) (set! args (bit-or args 2))))]
          [(= op mir_obj.mir-op-call-sym)
            (if (not cold?)
              (begin
                (test.assert-true
                  (string.eq (& (array-ref u.fn-syms.slots ins.imm)) "six")
                  "explicit calls retain the extern alias")
                (test.assert-i64-eq
                  args
                  3
                  "Win64 arguments 5 and 6 follow the home area"))
              (begin
                (test.assert-i64-eq
                  args
                  (if caller?
                    3
                    0)
                  "outgoing stack arguments")
                (return depth)))]
          [else unit])))
    (io.panic "missing MIR abort call")))

;; The probe ends in call + ud2. Resolve its own .text and unwind record
;; since the lookup stub also has a .text COMDAT and a .pdata record.
(define (abort-unwind-depth
  [bytes : (& str)]
  [located? : bool]
  [handler : (& str)]) : i64
  (let
    [raw (buf.to-array (buf.from-string (string.copy bytes)))]
    [o
      (match (coff.read (& raw) (& (coff.default-limits)))
        [(Object obj) obj]
        [_ (io.panic "invalid abort COFF")])]
    [section : i64 0]
    (for [i (iterator.range 0 o.symbols.len)]
      (let
        [s (& (array-ref o.symbols.slots i))]
        (when (string.eq (& s.name) "_tl_probe") (set! section s.section))))
    (when (= section 0) (io.panic "missing probe symbol"))
    (let
      [code (& (array-ref o.sections.slots (- section 1)))]
      [pc (- code.size 2)]
      [at (+ code.offset pc)]
      [depth : i64 0]
      [row? : bool false]
      [target : String ""]
      ;; The located call reaches a local jump at .text+0. Plain calls
      ;; relocate the call operand itself, even with a same-named extern.
      (for [r
        (iterator.range
          code.first-relocation
          (+ code.first-relocation code.relocation-count))]
        (let
          [rel (& (array-ref o.relocations.slots r))]
          (when
            (=
              rel.offset
              (if located?
                1
                (- pc 4)))
            (set!
              target
              (let
                [sym (coff.slot-symbol (& o) rel.symbol)]
                (string.copy (& sym.name)))))))
      (test.assert-owned-string-eq
        target
        (if located?
          (str_cat.str-cat "tl_site_" (string.copy handler) "_at")
          (string.copy handler))
        "implicit guard relocation must name the runtime")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u8-at bytes (- at 5))
        0xe8
        "abort call")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u16-at bytes at)
        0x0b0f
        "abort return PC")
      (for [i (iterator.range 0 o.sections.len)]
        (let
          [s (& (array-ref o.sections.slots i))]
          (when
            (string.is-string-prefix-at (& s.name) ".rdata$TLAS" 0)
            ;; REL32's base is four bytes beyond the row field.
            (test.assert-i64-eq
              (layout.compiler-object-layout-u32-at bytes (+ s.offset 8))
              (+ pc 4)
              "abort row PC")
            (set! row? true))
          (when
            (string.eq (& s.name) ".pdata")
            (let
              [r s.first-relocation]
              [fn
                (coff.slot-symbol
                  (& o)
                  (array-ref o.relocations.slots r).symbol)]
              (when
                (= fn.section section)
                (let
                  [x
                    (coff.slot-symbol
                      (& o)
                      (array-ref o.relocations.slots (+ r 2)).symbol)]
                  [base
                    (+
                      (array-ref o.sections.slots (- x.section 1)).offset
                      (layout.compiler-object-layout-u32-at
                        bytes
                        (+ s.offset 8)))]
                  [start (layout.compiler-object-layout-u32-at bytes s.offset)]
                  [end
                    (layout.compiler-object-layout-u32-at bytes (+ s.offset 4))]
                  (test.assert-true
                    (and (<= start pc) (< pc end))
                    "SEH must cover the abort return PC")
                  (for [k
                    (iterator.range
                      0
                      (layout.compiler-object-layout-u8-at bytes (+ base 2)))]
                    (let
                      [op
                        (layout.compiler-object-layout-u8-at
                          bytes
                          (+ base (+ 5 (* k 2))))]
                      (match (bit-and op 15)
                        [0 (+= depth 8)] ;; PUSH_NONVOL
                        [2 (+= depth (* 8 (+ 1 (shr op 4))))] ;; ALLOC_SMALL
                        [_ (io.panic "unexpected probe unwind opcode")])))))))))
      (test.assert-true (= row? located?) "only located calls have packed rows")
      depth)))

(test
  mir-win64-abort-unwind
  (cbi.compiler-builtin-initialize-for-parse!)
  ;; A trap only at the end of the function lets a returning provider
  ;; fall through from the first guard into the next one.
  (let
    [u
      (win64-abort-unit
        "bounds_check %0, %1 message \"ok\"\n  %3 = div %0, %1 : u64"
        false
        false)]
    [calls : i64 0]
    (for [i (iterator.range 0 u.fn-instrs.len)]
      (when
        (=
          (cast (array-ref u.fn-instrs.slots i).op : i64)
          mir_obj.mir-op-call-sym)
        (+= calls 1)
        (test.assert-i64-eq
          (cast (array-ref u.fn-instrs.slots (+ i 1)).op : i64)
          mir_obj.mir-op-ud2
          "every plain abort call must trap on return")))
    (test.assert-i64-eq calls 2 "both implicit abort stubs must be present"))
  (let
    [safe
      (array
        "%3 = div %0, 7 : u64"
        "%3 = div %0, -9223372036854775808 : u64"
        "%2 = bit_and %1, 63 : u64\n  %3 = shl %0, %2 : u64")]
    (for [check (& safe)]
      (let
        [u (win64-abort-unit check false false)]
        (test.assert-i64-eq
          (array-ref u.fn-units.slots 0).seh-push-count
          -1
          "guard-free leaves stay frameless"))))
  (let
    [cases
      (array
        "bounds_check %0, %1 message \"ok\""
        "%3 = div %0, %1 : u64"
        "%3 = div %0, -9223372036854775807 : u64"
        "%3 = shl %0, %1 : u64")]
    [handlers
      (array "tl_oob_abort" "tl_div_abort" "tl_div_abort" "tl_shift_abort")]
    (for [i (iterator.range 0 (array-length cases))]
      (for [mode (iterator.range 0 4)]
        (let
          [caller? (< mode 2)]
          [located? (= (% mode 2) 1)]
          [u (win64-abort-unit (& (array-ref cases i)) caller? located?)]
          [live (abort-call-depth (& u) caller?)]
          [obj
            (unwrap-object
              (mir_obj.mir-object-unit-assemble-windows (& u) false))]
          (test.assert-i64-eq
            live
            (abort-unwind-depth
              (& obj.bytes)
              located?
              (& (array-ref handlers i)))
            "abort stack vs SEH")
          (test.assert-i64-eq (% live 16) 8 "aligned Win64 abort call")
          (unless
            caller?
            (test.assert-i64-eq
              live
              (if located?
                8
                40)
              "only the plain external call also needs caller home space")))))))