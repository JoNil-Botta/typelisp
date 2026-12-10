;; compiler_x64_mir_ipra.tl - Structured live-record IPRA clobber folder.
;; Replaces the post-render textual assembly scanner with O(1) decoded-record
;; folding, hot scalar byte dispatch, and compact cold mnemonic tables.
(import compiler_backend_state as be_state)
(import compiler_backend_operands as be_op)
(import compiler_backend_peephole as be_ph)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as backend_string_i64_map)

(defstruct MirIpraClobberAcc
  (gp i64)
  (xmm i64)
  (fail-closed? bool))

(defstruct MirIpraCallEnv
  (state-addr i64)
  (scc-id (MutPtr i64))
  (emitted-known (MutPtr bool))
  (emitted-gp (MutPtr i64))
  (emitted-xmm (MutPtr i64))
  (current-scc i64)
  (has-tail-indirect? bool))

(defstruct MirIpraStreamFoldCtx
  (batch-s-lo i64)
  (batch-s-hi i64)
  (scc-needs-scan (MutPtr bool))
  (scc-gp (MutPtr i64))
  (scc-xmm (MutPtr i64))
  (scc-fail (MutPtr bool))
  (fn-seen (MutPtr bool))
  (has-tail-indirect (MutPtr bool))
  (sym-to-fn (MutPtr backend_string_i64_map.Map))
  (scc-id (MutPtr i64))
  (emitted-known (MutPtr bool))
  (emitted-gp (MutPtr i64))
  (emitted-xmm (MutPtr i64)))

(define (b-at [d : (Ptr u8)] [i : i64]) : i64
  (cast
    (unsafe
      (ptr-read (ptr-offset d i)))
    : i64))

(define (has-bits? [v : i64] [m : i64]) : bool
  (!= (bit-and v m) 0))

(define (scan-byte [d : (Ptr u8)] [s : i64] [e : i64] [b : i64]) : i64
  (be_op.compiler-backend-peephole-scan-byte-range d s e b))

(define (ws-skip [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [p : i64 s]
    (while (and
      (< p e)
      (let
        [b : i64 (b-at d p)]
        (or (= b 32) (= b 9))))
      (+= p 1))
    p))

(define (ws-trim [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [p : i64 e]
    (while (and
      (> p s)
      (let
        [b : i64 (b-at d (- p 1))]
        (or (= b 32) (= b 9) (= b 13))))
      (-= p 1))
    p))

(define (tok-end [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [p : i64 s]
    (while (and
      (< p e)
      (let
        [b : i64 (b-at d p)]
        (and (!= b 32) (!= b 9))))
      (+= p 1))
    p))

(define (pfx? [d : (Ptr u8)] [s : i64] [e : i64] [lit : (& lit str)]) : bool
  (let
    [ln : i64 (string.string-length lit)]
    (and
      (<= (+ s ln) e)
      (unsafe
        (be_op.compiler-backend-peephole-bytes-eq?
          (ptr-offset d s)
          (string-data lit)
          ln)))))

(define (mlist?
  [d : (Ptr u8)]
  [s : i64]
  [e : i64]
  [list : (& str)]
  [prefix? : bool]) : bool
  (let
    [tlen : i64 (- e s)]
    [slen : i64 (string.string-length list)]
    [sd : (Ptr u8)
      (unsafe
        (string-data list))]
    [i : i64 0]
    (while (< i slen)
      (let
        [sp : i64 (scan-byte sd i slen 32)]
        [plen : i64 (- sp i)]
        (when
          (and
            (if prefix?
              (<= plen tlen)
              (= plen tlen))
            (be_op.compiler-backend-peephole-ranges-eq? d s (+ s plen) sd i sp))
          (return true))
        (set! i (+ sp 1))))
    false))

;; True iff `[s, e)` contains a `;` statement separator before any `#` comment.
(define (has-semi? [d : (Ptr u8)] [s : i64] [e : i64]) : bool
  (let
    [semi : i64 (scan-byte d s e 59)]
    (and (< semi e) (>= (scan-byte d s semi 35) semi))))

(define (outline-label? [d : (Ptr u8)] [s : i64] [e : i64]) : bool
  (and
    (< s e)
    (= (b-at d s) 95)
    (or (pfx? d s e "_tl_outline_") (pfx? d s e "_tl_stdlib_outline_"))))

;; Intra-function local label target: leading `.` (excluding `.L_tl_tail_`) or digit.
(define (local-target? [d : (Ptr u8)] [os : i64] [e : i64]) : bool
  (and
    (< os e)
    (let
      [b0 : i64 (b-at d os)]
      (or
        (and (= b0 46) (not (pfx? d os e ".L_tl_tail_")))
        (and (>= b0 48) (<= b0 57))))))

(define (parse-uint [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (if (>= s e)
    -1
    (let
      [val : i64 0]
      (for [i (iterator.range s e)]
        (let
          [b : i64 (b-at d i)]
          (if (or (< b 48) (> b 57))
            (return -1)
            (set! val (+ (* val 10) (- b 48))))))
      val)))

;; O(1) AT&T register parser for `[s, end)` without `{...}`:
;; 0..15 GP, 32..47 xmm/ymm/zmm0..15, 48 zmm16..31/k0..7, -1 unrecognized.
(define (parse-reg-plain [d : (Ptr u8)] [s : i64] [end : i64]) : i64
  (let
    [len : i64 (- end s)]
    (if (or (< len 3) (> len 6) (!= (b-at d s) 37))
      -1
      (let
        [b1 : i64 (b-at d (+ s 1))]
        [b2 : i64 (b-at d (+ s 2))]
        (cond
          [(= len 4)
            (let
              [b3 : i64 (b-at d (+ s 3))]
              (cond
                [(or (= b1 114) (= b1 101))
                  (cond
                    [(= b3 120)
                      (cond
                        [(= b2 97) 0]
                        [(= b2 99) 1]
                        [(= b2 100) 2]
                        [(= b2 98) 3]
                        [else -1])]
                    [(= b3 112) (cond [(= b2 115) 4] [(= b2 98) 5] [else -1])]
                    [(= b3 105) (cond [(= b2 115) 6] [(= b2 100) 7] [else -1])]
                    [(and (= b1 114) (= b2 49) (>= b3 48) (<= b3 53))
                      (+ 10 (- b3 48))]
                    [(and
                        (= b1 114)
                        (or (= b2 56) (= b2 57))
                        (or (= b3 100) (= b3 119) (= b3 98)))
                      (- b2 48)]
                    [else -1])]
                [(= b3 108)
                  (cond
                    [(and (= b1 115) (= b2 112)) 4]
                    [(and (= b1 98) (= b2 112)) 5]
                    [(and (= b1 115) (= b2 105)) 6]
                    [(and (= b1 100) (= b2 105)) 7]
                    [else -1])]
                [else -1]))]
          [(= len 3)
            (let
              [sub? : bool (or (= b2 120) (= b2 108) (= b2 104))]
              (cond
                [(and (= b1 114) (or (= b2 56) (= b2 57))) (- b2 48)]
                [(and sub? (= b1 97)) 0]
                [(and sub? (= b1 99)) 1]
                [(= b1 100) (cond [sub? 2] [(= b2 105) 7] [else -1])]
                [(= b1 98) (cond [sub? 3] [(= b2 112) 5] [else -1])]
                [(= b1 115) (cond [(= b2 112) 4] [(= b2 105) 6] [else -1])]
                [(and (= b1 107) (>= b2 48) (<= b2 55)) 48]
                [else -1]))]
          [(and (= len 5) (= b1 114))
            (let
              [b3 : i64 (b-at d (+ s 3))]
              [b4 : i64 (b-at d (+ s 4))]
              (if (and
                (= b2 49)
                (>= b3 48)
                (<= b3 53)
                (or (= b4 100) (= b4 119) (= b4 98)))
                (+ 10 (- b3 48))
                -1))]
          [else
            (let
              [b3 : i64 (b-at d (+ s 3))]
              [b4 : i64 (b-at d (+ s 4))]
              (if (and
                (or (= b1 120) (= b1 121) (= b1 122))
                (= b2 109)
                (= b3 109)
                (>= b4 48)
                (<= b4 57))
                (if (= len 5)
                  (+ 32 (- b4 48))
                  (let
                    [b5 : i64 (b-at d (+ s 5))]
                    (if (and (>= b5 48) (<= b5 57))
                      (let
                        [n : i64 (+ (* (- b4 48) 10) (- b5 48))]
                        (cond [(< n 16) (+ 32 n)] [(< n 32) 48] [else -1]))
                      -1)))
                -1))])))))

(define (parse-reg [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [plain : i64 (parse-reg-plain d s e)]
    (if (>= plain 0)
      plain
      (if (< (- e s) 4)
        -1
        (let
          [br : i64 (scan-byte d s e 123)]
          (if (< br e)
            (parse-reg-plain d s br)
            -1))))))

(define (record-reg! [acc : (&mut acc MirIpraClobberAcc)] [rid : i64]) : unit
  (cond
    [(and (>= rid 0) (< rid 16)) (set! acc.gp (bit-or acc.gp (shl 1 rid)))]
    [(and (>= rid 32) (< rid 48))
      (set! acc.xmm (bit-or acc.xmm (shl 1 (- rid 32))))]
    [(= rid 48) unit]
    [else (set! acc.fail-closed? true)]))

(define (record-dst!
  [acc : (&mut acc MirIpraClobberAcc)]
  [d : (Ptr u8)]
  [s : i64]
  [e : i64]) : unit
  (let
    [lo : i64 (ws-skip d s e)]
    [hi : i64 (ws-trim d lo e)]
    (if (>= lo hi)
      (set! acc.fail-closed? true)
      (let
        [b0 : i64 (b-at d lo)]
        (cond
          [(= b0 37)
            (let
              [rid : i64 (parse-reg d lo hi)]
              (if (>= rid 0)
                (record-reg! acc rid)
                (unless
                  (< (scan-byte d lo hi 58) hi)
                  (set! acc.fail-closed? true))))]
          [(= b0 36) (set! acc.fail-closed? true)]
          [else
            (let
              [depth : i64 0]
              [paren? : bool false]
              [bad? : bool false]
              (for [i (iterator.range lo hi)]
                (let
                  [b : i64 (b-at d i)]
                  (cond
                    [(= b 40)
                      (+= depth 1)
                      (set! paren? true)]
                    [(= b 41) (-= depth 1)]
                    [(and (= b 37) (= depth 0)) (set! bad? true)]
                    [else unit])))
              (when (or bad? (not paren?)) (set! acc.fail-closed? true)))])))))

(define (last-comma [d : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [depth : i64 0]
    [i : i64 (- e 1)]
    (while (>= i s)
      (let
        [b : i64 (b-at d i)]
        (cond
          [(= b 41) (+= depth 1)]
          [(= b 40) (-= depth 1)]
          [(and (= b 44) (= depth 0)) (return i)]
          [else unit]))
      (-= i 1))
    -1))

(define (record-write-last!
  [acc : (&mut acc MirIpraClobberAcc)]
  [d : (Ptr u8)]
  [os : i64]
  [e : i64]) : unit
  (when
    (and (< os e) (!= (b-at d (- e 1)) 41))
    (let
      [p : i64 (- e 1)]
      [lim : i64
        (if (> (- e 8) os)
          (- e 8)
          os)]
      (while (and (>= p lim) (!= (b-at d p) 37))
        (-= p 1))
      (when
        (and
          (>= p os)
          (= (b-at d p) 37)
          (or
            (= p os)
            (let
              [pr : i64 (b-at d (- p 1))]
              (or (= pr 32) (= pr 44)))))
        (let
          [rid : i64 (parse-reg-plain d p e)]
          (when (>= rid 0) (record-reg! acc rid) (return unit))))))
  (let
    [lc : i64 (last-comma d os e)]
    (record-dst!
      acc
      d
      (if (< lc 0)
        os
        (+ lc 1))
      e)))

(define (size-suf? [b : i64]) : bool
  (or (= b 98) (= b 119) (= b 108) (= b 113)))

(define (jmp-op? [d : (Ptr u8)] [ms : i64] [mlen : i64]) : bool
  (and
    (or (= mlen 3) (and (= mlen 4) (= (b-at d (+ ms 3)) 113)))
    (pfx? d ms (+ ms mlen) "jmp")))

;; Exact x86-64 conditional jump check (caller verified `b0 == 'j'`).
(define (jcc-op? [d : (Ptr u8)] [ms : i64] [mlen : i64]) : bool
  (and
    (>= mlen 2)
    (<= mlen 5)
    (mlist?
      d
      ms
      (+ ms mlen)
      "je jne jl jg jle jge jb ja jbe jae jz jnz js jns jo jno jp jnp jc jnc jnb jna jnl jng jpe jpo jnae jnbe jnge jnle jcxz jecxz jrcxz"
      false)))

;; Zero-write classifier: O(1) hot scalar `cmp*`/`test*`, compact table for cold ops.
(define (zero-write-op?
  [d : (Ptr u8)]
  [ms : i64]
  [me : i64]
  [mlen : i64]
  [b0 : i64]) : bool
  (cond
    [(and (= b0 99) (= mlen 4))
      (and (pfx? d ms me "cmp") (size-suf? (b-at d (+ ms 3))))]
    [(= b0 116)
      (and (= mlen 5) (pfx? d ms me "test") (size-suf? (b-at d (+ ms 4))))]
    [(or (= b0 97) (= b0 100) (= b0 107) (= b0 111) (= b0 120)) false]
    [(or
        (and (= b0 108) (= mlen 4))
        (and (= b0 112) (= mlen 4))
        (and (= b0 115) (or (= mlen 4) (= mlen 5))))
      false]
    [else
      (or
        (mlist?
          d
          ms
          me
          "ret pushq nop retq pushl pushw nopl nopw leave leaveq lfence sfence std cld comiss comisd pause ptest ud2 ucomiss ucomisd bt btw btl btq mfence int3 endbr64 vzeroupper vucomiss vucomisd vcomiss vcomisd vptest"
          false)
        (and (= b0 112) (pfx? d ms me "prefetch")))]))

;; Write-last allowlist: O(1) hot scalar fast paths; compact tables for cold SIMD/AVX/system ops.
;; (`mov*` is handled directly in `fold-decoded-instr!`.)
(define (write-last-op?
  [d : (Ptr u8)]
  [ms : i64]
  [me : i64]
  [mlen : i64]
  [b0 : i64]) : bool
  (cond
    [(= b0 97)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (b-at d (+ ms 1))]
          [b2 : i64 (b-at d (+ ms 2))]
          (or
            (and (= b1 100) (or (= b2 100) (= b2 99)))
            (and (= b1 110) (= b2 100))
            (and (= b1 101) (= b2 115)))))]
    [(= b0 115)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (b-at d (+ ms 1))]
          [b2 : i64 (b-at d (+ ms 2))]
          (or
            (and (= b1 117) (= b2 98))
            (and (= b1 104) (or (= b2 108) (= b2 114)))
            (and (= b1 97) (or (= b2 108) (= b2 114)))
            (and (= b1 101) (= b2 116))
            (mlist? d ms me "sbb sqrt shuf sha" true))))]
    [(= b0 108) (or (pfx? d ms me "lea") (pfx? d ms me "lzcnt"))]
    [(= b0 120) (pfx? d ms me "xor")]
    [(= b0 111) (pfx? d ms me "or")]
    [(= b0 99)
      (or
        (pfx? d ms me "cmov")
        (pfx? d ms me "cvt")
        (mlist? d ms me "cmpss cmpsd cmpps cmppd" false))]
    [(= b0 112)
      (or
        (and
          (= mlen 4)
          (pfx? d ms me "pop")
          (let
            [b3 : i64 (b-at d (+ ms 3))]
            (or (= b3 113) (= b3 108) (= b3 119))))
        (mlist? d ms me "psadbw pclmulqdq" false)
        (mlist?
          d
          ms
          me
          "popcnt pxor pand por padd psub pmul pmin pmax psll psrl psra pshuf punpck pack pinsr pextr pblend pmov pcmpeq pcmpgt pabs psign phadd phsub pmadd pavg pdep pext"
          true))]
    [(= b0 118)
      (and
        (>= mlen 4)
        (not (be_op.compiler-backend-peephole-range-eq? d ms me "vzeroall"))
        (not (mlist? d ms me "vgather vpgather" true)))]
    [else
      (or
        (mlist?
          d
          ms
          me
          "neg not min max inc dec bsf bsr bswap bts btr btc blend bls bextr bzhi rol ror round kmov kand kor kxor knot kshift kadd tzcnt unpck"
          true)
        (mlist?
          d
          ms
          me
          "mulss mulsd mulps mulpd insertps divss divsd divps divpd rcpss rsqrtss extractps"
          false))]))

(define (scan-call-target!
  [acc : (&mut acc MirIpraClobberAcc)]
  [d : (Ptr u8)]
  [ts : i64]
  [te : i64]
  [env : (& env MirIpraCallEnv)]
  [syms : (& backend_string_i64_map.Map)]) : unit
  (let
    [lo : i64 (ws-skip d ts te)]
    [hi : i64 (ws-trim d lo te)]
    (if (>= lo hi)
      (set! acc.fail-closed? true)
      (if (and (= (b-at d lo) 116) (pfx? d lo hi "tl_copy_chunks_"))
        (let
          [m : i64
            (be_state.compiler-backend-state-copy-thunk-xmm-mask
              (be_state.CompilerBackendState env.state-addr)
              (parse-uint d (+ lo 15) hi))]
          (if (< m 0)
            (set! acc.fail-closed? true)
            (set! acc.xmm (bit-or acc.xmm m))))
        (unsafe
          (let
            [sym : String (string-from-bytes (ptr-offset d lo) (- hi lo))]
            (match (backend_string_i64_map.get-borrowed syms (& sym))
              [(LookupFound ci)
                (cond
                  [(and
                      (>= env.current-scc 0)
                      (= (ptr-read (ptr-offset env.scc-id ci)) env.current-scc))
                    unit]
                  [(ptr-read (ptr-offset env.emitted-known ci))
                    (set!
                      acc.gp
                      (bit-or acc.gp (ptr-read (ptr-offset env.emitted-gp ci))))
                    (set!
                      acc.xmm
                      (bit-or
                        acc.xmm
                        (ptr-read (ptr-offset env.emitted-xmm ci))))]
                  [else (set! acc.fail-closed? true)])]
              [(LookupMissing) (set! acc.fail-closed? true)])))))))

(define (fold-decoded-instr!
  [acc : (&mut acc MirIpraClobberAcc)]
  [d : (Ptr u8)]
  [line-s : i64]
  [ms-in : i64]
  [me-in : i64]
  [e : i64]
  [env : (& env MirIpraCallEnv)]
  [syms : (& backend_string_i64_map.Map)]) : unit
  (let
    [ms : i64 ms-in]
    [me : i64 me-in]
    (when
      (and (= (- me ms) 4) (pfx? d ms me "lock"))
      (set! ms (ws-skip d me e))
      (when (>= ms e) (set! acc.fail-closed? true) (return unit))
      (set! me (tok-end d ms e)))
    (let
      [mlen : i64 (- me ms)]
      [b0 : i64 (b-at d ms)]
      [os : i64 (ws-skip d me e)]
      (cond
        [(and (= b0 109) (pfx? d ms me "mov"))
          (if (and
            (= mlen 5)
            (= (b-at d (+ ms 3)) 115)
            (size-suf? (b-at d (+ ms 4))))
            (set! acc.gp (bit-or acc.gp 192))
            (record-write-last! acc d os e))]
        [(= b0 106)
          (let
            [is-jmp? : bool (jmp-op? d ms mlen)]
            (if (or is-jmp? (jcc-op? d ms mlen))
              (cond
                [(local-target? d os e) unit]
                [(or (>= os e) (pfx? d os e ".L_tl_tail_"))
                  (set! acc.fail-closed? true)]
                [(= (b-at d os) 42)
                  (when
                    (or (not is-jmp?) env.has-tail-indirect?)
                    (set! acc.fail-closed? true))]
                [else (scan-call-target! acc d os e env syms)])
              (set! acc.fail-closed? true)))]
        [(and
            (= b0 99)
            (or (= mlen 4) (and (= mlen 5) (= (b-at d (+ ms 4)) 113)))
            (pfx? d ms me "call"))
          (unless
            (be_ph.compiler-backend-peephole-line-noreturn-abort? d line-s e)
            (if (or (>= os e) (= (b-at d os) 42))
              (set! acc.fail-closed? true)
              (scan-call-target! acc d os e env syms)))]
        [(and (= b0 114) (mlist? d ms me "rep repe repz repne repnz" false))
          (cond
            [(mlist? d os e "movs cmps scas" true)
              (set! acc.gp (bit-or acc.gp 194))]
            [(pfx? d os e "stos") (set! acc.gp (bit-or acc.gp 130))]
            [(be_op.compiler-backend-peephole-range-eq? d os e "ret") unit]
            [else (set! acc.fail-closed? true)])]
        [(zero-write-op? d ms me mlen b0) unit]
        [(and
            (= b0 99)
            (cond
              [(mlist? d ms me "cqto cqo cdq cltd cwd" false)
                (set! acc.gp (bit-or acc.gp 4))
                true]
              [(mlist? d ms me "cltq cdqe cwde cbtw cbw" false)
                (set! acc.gp (bit-or acc.gp 1))
                true]
              [(mlist? d ms me "cmpxchgb cmpxchgw cmpxchgl cmpxchgq" false)
                (set! acc.gp (bit-or acc.gp 1))
                (let
                  [lc : i64 (last-comma d os e)]
                  (if (< lc 0)
                    (set! acc.fail-closed? true)
                    (record-dst! acc d (+ lc 1) e)))
                true]
              [(be_op.compiler-backend-peephole-range-eq? d ms me "cmpxchg16b")
                (set! acc.gp (bit-or acc.gp 5))
                true]
              [else false]))
          unit]
        [(and
            (= b0 105)
            (= mlen 5)
            (pfx? d ms me "imul")
            (size-suf? (b-at d (+ ms 4))))
          (let
            [lc : i64 (last-comma d os e)]
            (if (< lc 0)
              (set! acc.gp (bit-or acc.gp 5))
              (record-dst! acc d (+ lc 1) e)))]
        [(and
            (or (= b0 100) (= b0 105) (= b0 109))
            (mlist?
              d
              ms
              me
              "divb divw divl divq idivb idivw idivl idivq mulb mulw mull mulq"
              false))
          (set! acc.gp (bit-or acc.gp 5))]
        [(and
            (= b0 120)
            (= mlen 5)
            (mlist?
              d
              ms
              me
              "xchgb xchgw xchgl xchgq xaddb xaddw xaddl xaddq"
              false))
          (let
            [c : i64 (last-comma d os e)]
            (if (< c 0)
              (set! acc.fail-closed? true)
              (begin
                (record-dst! acc d os c)
                (record-dst! acc d (+ c 1) e))))]
        [(write-last-op? d ms me mlen b0) (record-write-last! acc d os e)]
        [else (set! acc.fail-closed? true)]))))

(define (scan-line-raw!
  [acc : (&mut acc MirIpraClobberAcc)]
  [d : (Ptr u8)]
  [ls : i64]
  [le : i64]
  [env : (& env MirIpraCallEnv)]
  [syms : (& backend_string_i64_map.Map)]) : unit
  (when acc.fail-closed? (return unit))
  (let
    [e : i64 (ws-trim d ls le)]
    (when (<= e ls) (return unit))
    (let
      [b0 : i64 (b-at d ls)]
      (when (= b0 35) (return unit))
      (let
        [ms : i64 (ws-skip d ls e)]
        (when (>= ms e) (return unit))
        (let
          [fb : i64 (b-at d ms)]
          (when (= fb 35) (return unit))
          (when (has-semi? d ls e) (set! acc.fail-closed? true) (return unit))
          (when
            (and (!= b0 32) (!= b0 9))
            (unless
              (or (= b0 46) (= (b-at d (- e 1)) 58))
              (set! acc.fail-closed? true))
            (return unit))
          (when (= fb 46) (return unit)))
        (fold-decoded-instr! acc d ls ms (tok-end d ms e) e env syms)))))

(define (mir-ipra-scan-text!
  [acc : (&mut acc MirIpraClobberAcc)]
  [src : (& str)]
  [has-tail? : bool]
  [state : be_state.CompilerBackendState]
  [syms : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [cur-scc : i64]
  [known : (MutPtr bool)]
  [gp : (MutPtr i64)]
  [xmm : (MutPtr i64)]) : unit
  (let
    [env : MirIpraCallEnv
      (MirIpraCallEnv state.address scc-id known gp xmm cur-scc has-tail?)]
    [n : i64 (string.string-length src)]
    [d : (Ptr u8)
      (unsafe
        (string-data src))]
    [i : i64 0]
    (while (and (< i n) (not acc.fail-closed?))
      (let
        [nl : i64 (scan-byte d i n 10)]
        (scan-line-raw! acc d i nl (& env) syms)
        (set! i (+ nl 1))))))

(define (mir-ipra-scan-text-standalone
  [src : (& str)]
  [has-tail? : bool]
  [state : be_state.CompilerBackendState]) : MirIpraClobberAcc
  (let
    [acc : MirIpraClobberAcc (MirIpraClobberAcc 0 0 false)]
    [syms : backend_string_i64_map.Map (backend_string_i64_map.with-capacity 4)]
    [ei : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [eb : (__tl_dyn-array bool) (__tl_make-array bool 0)]
    (unsafe
      (mir-ipra-scan-text!
        (&mut acc)
        src
        has-tail?
        state
        (& syms)
        (__tl_array-data ei)
        -1
        (__tl_array-data eb)
        (__tl_array-data ei)
        (__tl_array-data ei)))
    acc))

(define (mir-ipra-stream-fold-ctx-new
  [scc-needs : (MutPtr bool)]
  [scc-gp : (MutPtr i64)]
  [scc-xmm : (MutPtr i64)]
  [scc-fail : (MutPtr bool)]
  [fn-seen : (MutPtr bool)]
  [has-tail : (MutPtr bool)]
  [syms : (MutPtr backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [known : (MutPtr bool)]
  [gp : (MutPtr i64)]
  [xmm : (MutPtr i64)]) : i64
  (let
    [cell : (__tl_dyn-array MirIpraStreamFoldCtx)
      (__tl_make-array
        (MirIpraStreamFoldCtx
          0
          0
          scc-needs
          scc-gp
          scc-xmm
          scc-fail
          fn-seen
          has-tail
          syms
          scc-id
          known
          gp
          xmm))]
    (cast
      (unsafe
        (ptr->int
          (ptr-cast (__tl_array-data cell) : (Ptr MirIpraStreamFoldCtx))))
      : i64)))

(define (mir-ipra-stream-fold-ctx-set-batch!
  [ctx-addr : i64]
  [lo : i64]
  [hi : i64]) : unit
  (when
    (!= ctx-addr 0)
    (unsafe
      (let
        [ctx : (MutPtr MirIpraStreamFoldCtx)
          (int->ptr (cast ctx-addr : u64) : (MutPtr MirIpraStreamFoldCtx))]
        (set! (deref ctx).batch-s-lo lo)
        (set! (deref ctx).batch-s-hi hi)))))

(define (fold-one-live-record!
  [acc : (&mut acc MirIpraClobberAcc)]
  [rec : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [env : (& env MirIpraCallEnv)]
  [syms : (& backend_string_i64_map.Map)]) : bool
  (unsafe
    (let
      [tokens : i64 (deref rec).tokens]
      [span : i64 (deref rec).span]
      [sm : i64 be_ph.compiler-backend-peephole-record-span-mask]
      [start : i64 (bit-and span sm)]
      [end : i64
        (bit-and
          (shr span be_ph.compiler-backend-peephole-record-span-shift)
          sm)]
      [d : (Ptr u8) (string-data (deref rec).src)]
      (if (= tokens 0)
        (let
          [pos : i64 start]
          (while (and (< pos end) (not acc.fail-closed?))
            (let
              [nl : i64 (scan-byte d pos end 10)]
              (when (and (< pos nl) (outline-label? d pos nl)) (return false))
              (scan-line-raw! acc d pos nl env syms)
              (set! pos (+ nl 1))))
          true)
        (begin
          (when
            (and (< start end) (has-semi? d start end))
            (set! acc.fail-closed? true)
            (return true))
          (let
            [meta : i64 (deref rec).meta]
            [kind : i64
              (bit-and meta be_ph.compiler-backend-peephole-record-kind-mask)]
            (cond
              [(= kind be_ph.compiler-backend-sweep-line-kind-skip) true]
              [(= kind be_ph.compiler-backend-sweep-line-kind-label)
                (not (outline-label? d start end))]
              [else
                (when
                  (!=
                    (deref rec).cand
                    be_ph.compiler-backend-sweep-no-candidate)
                  (return true))
                (let
                  [flags : i64
                    (bit-and
                      (shr
                        meta
                        be_ph.compiler-backend-peephole-record-flags-shift)
                      be_ph.compiler-backend-peephole-record-flags-mask)]
                  [zflags : i64
                    (bit-or
                      be_ph.compiler-backend-sweep-line-flag-push
                      (bit-or
                        be_ph.compiler-backend-sweep-line-flag-leave
                        be_ph.compiler-backend-sweep-line-flag-ret))]
                  (when (has-bits? flags zflags) (return true))
                  (when
                    (has-bits?
                      flags
                      be_ph.compiler-backend-sweep-line-flag-win64-rbp-set)
                    (set! acc.gp (bit-or acc.gp 32))
                    (return true))
                  (when
                    (has-bits?
                      flags
                      be_ph.compiler-backend-sweep-line-flag-tracked-rsp-write)
                    (set! acc.gp (bit-or acc.gp 16))
                    (return true)))
                (let
                  [e : i64 (ws-trim d start end)]
                  [indent : i64 (bit-and tokens 255)]
                  (when (<= e start) (return true))
                  (when
                    (and
                      (> indent 0)
                      (has-bits?
                        tokens
                        be_ph.compiler-backend-peephole-token-branch))
                    (let
                      [ms : i64 (+ start (- indent 1))]
                      [mlen : i64 (bit-and (shr tokens 8) 255)]
                      (when
                        (or (jmp-op? d ms mlen) (jcc-op? d ms mlen))
                        (when
                          (local-target? d (ws-skip d (+ ms mlen) e) e)
                          (return true)))))
                  (let
                    [ms : i64
                      (if (> indent 0)
                        (+ start (- indent 1))
                        (ws-skip d start e))]
                    [me : i64
                      (if (> indent 0)
                        (+ ms (bit-and (shr tokens 8) 255))
                        (tok-end d ms e))]
                    (when
                      (< ms e)
                      (fold-decoded-instr! acc d start ms me e env syms)))
                  true)])))))))

(define (check-globl-boundary
  [rec : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [syms : (& backend_string_i64_map.Map)]
  [ctx : (Ptr MirIpraStreamFoldCtx)]) : i64
  (unsafe
    (let
      [span : i64 (deref rec).span]
      [sm : i64 be_ph.compiler-backend-peephole-record-span-mask]
      [start : i64 (bit-and span sm)]
      [end : i64
        (bit-and
          (shr span be_ph.compiler-backend-peephole-record-span-shift)
          sm)]
      [d : (Ptr u8) (string-data (deref rec).src)]
      [e : i64 (ws-trim d start end)]
      [ms : i64 (ws-skip d start e)]
      (if (not (pfx? d ms e ".globl "))
        -2
        (if (has-semi? d start e)
          -3
          (let
            [ss : i64 (ws-skip d (+ ms 7) e)]
            (if (>= ss e)
              -1
              (let
                [sym : String (string-from-bytes (ptr-offset d ss) (- e ss))]
                (match (backend_string_i64_map.get-borrowed syms (& sym))
                  [(LookupFound fidx)
                    (let
                      [s : i64 (ptr-read (ptr-offset (deref ctx).scc-id fidx))]
                      (if (and
                        (>= s (deref ctx).batch-s-lo)
                        (< s (deref ctx).batch-s-hi)
                        (ptr-read (ptr-offset (deref ctx).scc-needs-scan s)))
                        fidx
                        -1))]
                  [(LookupMissing) -1])))))))))

(define (flush-scc!
  [ctx : (Ptr MirIpraStreamFoldCtx)]
  [cur-scc : i64]
  [acc : (& acc MirIpraClobberAcc)]
  [force-fail? : bool]) : unit
  (when
    (>= cur-scc 0)
    (unsafe
      (ptr-write! (ptr-offset (deref ctx).scc-gp cur-scc) acc.gp)
      (ptr-write! (ptr-offset (deref ctx).scc-xmm cur-scc) acc.xmm)
      (ptr-write!
        (ptr-offset (deref ctx).scc-fail cur-scc)
        (or acc.fail-closed? force-fail?)))))

(define (mir-ipra-fold-live-records-raw!
  [ctx-addr : i64]
  [lines-ptr : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [live-ptr : (MutPtr i64)]
  [rec-len : i64]
  [bounds-ptr : (MutPtr i64)]
  [bound-len : i64]
  [state : be_state.CompilerBackendState]) : unit
  (when (or (= ctx-addr 0) (<= rec-len 0) (<= bound-len 0)) (return unit))
  (unsafe
    (let
      [ctx : (Ptr MirIpraStreamFoldCtx)
        (int->ptr (cast ctx-addr : u64) : (Ptr MirIpraStreamFoldCtx))]
      [syms : backend_string_i64_map.Map (ptr-read (deref ctx).sym-to-fn)]
      [env : MirIpraCallEnv
        (MirIpraCallEnv
          state.address
          (deref ctx).scc-id
          (deref ctx).emitted-known
          (deref ctx).emitted-gp
          (deref ctx).emitted-xmm
          -1
          false)]
      [acc : MirIpraClobberAcc (MirIpraClobberAcc 0 0 false)]
      (for [bi (iterator.range 0 bound-len)]
        (let
          [bidx : i64 (ptr-read (ptr-offset bounds-ptr bi))]
          [next-bidx : i64
            (if (< (+ bi 1) bound-len)
              (ptr-read (ptr-offset bounds-ptr (+ bi 1)))
              rec-len)]
          (when
            (and
              (>= bidx 0)
              (< bidx rec-len)
              (= (ptr-read (ptr-offset live-ptr bidx)) 1))
            (let
              [fidx : i64
                (check-globl-boundary (ptr-offset lines-ptr bidx) (& syms) ctx)]
              (cond
                [(>= fidx 0)
                  (flush-scc! ctx env.current-scc (& acc) false)
                  (let
                    [s : i64 (ptr-read (ptr-offset (deref ctx).scc-id fidx))]
                    (ptr-write! (ptr-offset (deref ctx).fn-seen fidx) true)
                    (set! env.current-scc s)
                    (set!
                      env.has-tail-indirect?
                      (ptr-read (ptr-offset (deref ctx).has-tail-indirect fidx)))
                    (set! acc.gp (ptr-read (ptr-offset (deref ctx).scc-gp s)))
                    (set! acc.xmm (ptr-read (ptr-offset (deref ctx).scc-xmm s)))
                    (set!
                      acc.fail-closed?
                      (ptr-read (ptr-offset (deref ctx).scc-fail s))))]
                [(or (= fidx -1) (= fidx -3))
                  (flush-scc! ctx env.current-scc (& acc) (= fidx -3))
                  (set! env.current-scc -1)]
                [else unit])))
          (when
            (and (>= env.current-scc 0) (not acc.fail-closed?))
            (let
              [hi : i64
                (if (< next-bidx rec-len)
                  next-bidx
                  rec-len)]
              (for [i (iterator.range (+ bidx 1) hi)]
                (when
                  (= (ptr-read (ptr-offset live-ptr i)) 1)
                  (unless
                    (fold-one-live-record!
                      (&mut acc)
                      (ptr-offset lines-ptr i)
                      (& env)
                      (& syms))
                    (flush-scc! ctx env.current-scc (& acc) false)
                    (set! env.current-scc -1)
                    (break))
                  (when acc.fail-closed? (break))))))))
      (flush-scc! ctx env.current-scc (& acc) false))))

(define (mir-ipra-fold-live-records!
  [ctx-addr : i64]
  [records : (& records be_state.CompilerBackendPeepholeLineVec)]
  [state : be_state.CompilerBackendState]) : unit
  (unsafe
    (mir-ipra-fold-live-records-raw!
      ctx-addr
      (__tl_array-data records.lines)
      (__tl_array-data records.live)
      records.len
      (__tl_array-data records.sweep-boundaries)
      records.sweep-boundary-len
      state)))

;; Record an exact clobber summary for a function emitted directly via typed
;; MIR (bypassing the textual peephole/stream records) into the active IPRA
;; fold context so bottom-up callers receive exact register clobber masks.
(define (mir-ipra-record-function-summary!
  [ctx-addr : i64]
  [fidx : i64]
  [scc : i64]
  [clobber-gp : i64]
  [clobber-xmm : i64]
  [fail-closed? : bool]) : unit
  (when
    (and (!= ctx-addr 0) (>= fidx 0) (>= scc 0))
    (unsafe
      (let
        [ctx : (Ptr MirIpraStreamFoldCtx)
          (int->ptr (cast ctx-addr : u64) : (Ptr MirIpraStreamFoldCtx))]
        (ptr-write! (ptr-offset (deref ctx).fn-seen fidx) true)
        (ptr-write!
          (ptr-offset (deref ctx).scc-gp scc)
          (bit-or (ptr-read (ptr-offset (deref ctx).scc-gp scc)) clobber-gp))
        (ptr-write!
          (ptr-offset (deref ctx).scc-xmm scc)
          (bit-or (ptr-read (ptr-offset (deref ctx).scc-xmm scc)) clobber-xmm))
        (when
          fail-closed?
          (ptr-write! (ptr-offset (deref ctx).scc-fail scc) true))))))

;; Look up a direct callee symbol's IPRA clobber mask in the active stream fold
;; context. Returns -1 to fail closed, 0 for a same-SCC callee, or
;; bit-or(gp & 0xffff, (xmm & 0xffff) << 16).
(define (mir-ipra-lookup-callee-clobber
  [ctx-addr : i64]
  [sym : (& str)]
  [current-scc : i64]) : i64
  (when (= ctx-addr 0) (return -1))
  (unsafe
    (let
      [ctx : (Ptr MirIpraStreamFoldCtx)
        (int->ptr (cast ctx-addr : u64) : (Ptr MirIpraStreamFoldCtx))]
      [syms : backend_string_i64_map.Map (ptr-read (deref ctx).sym-to-fn)]
      (match (backend_string_i64_map.get-borrowed (& syms) sym)
        [(LookupFound ci)
          (cond
            [(and
                (>= current-scc 0)
                (= (ptr-read (ptr-offset (deref ctx).scc-id ci)) current-scc))
              0]
            [(ptr-read (ptr-offset (deref ctx).emitted-known ci))
              (bit-or
                (bit-and
                  (ptr-read (ptr-offset (deref ctx).emitted-gp ci))
                  65535)
                (shl
                  (bit-and
                    (ptr-read (ptr-offset (deref ctx).emitted-xmm ci))
                    65535)
                  16))]
            [else -1])]
        [(LookupMissing) -1]))))