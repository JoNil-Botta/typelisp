;; compiler_x64_mir_ipra.tl - Structured live-record & typed-MIR IPRA clobber folder.
;; Replaces the post-render textual assembly scanner with O(1) decoded-record folding
;; and byte-prefix/length dispatch, plus a direct typed-MIR summary entrypoint.
(import compiler_backend_state as be_state)
(import compiler_backend_operands as be_operand)
(import compiler_backend_peephole as be_peephole)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as backend_string_i64_map)

(defstruct MirIpraClobberAcc
  (gp i64)
  (xmm i64)
  (fail-closed? bool))

;; Borrowed-pointer batch view for streaming live-record IPRA folding and direct
;; typed-MIR summary recording. Lives in the caller's `ipra-arena` for the
;; duration of one `emit-function-seq-into` call; zero globals, zero shared-views.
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
  (emitted-xmm (MutPtr i64))
  (fn-count i64)
  (scc-count i64))

(define (mir-ipra-byte [data : (Ptr u8)] [idx : i64]) : i64
  (cast
    (unsafe
      (ptr-read (ptr-offset data idx)))
    : i64))

(define (mir-ipra-u32 [data : (Ptr u8)] [idx : i64]) : i64
  (cast
    (unsafe
      (ptr-read (ptr-cast (ptr-offset data idx) : (Ptr u32))))
    : i64))

;; True iff `[s, e)` starts with the 7-byte global symbol directive (`.globl `).
(define (mir-ipra-is-globl-prefix? [data : (Ptr u8)] [s : i64] [e : i64]) : bool
  (and
    (<= (+ s 7) e)
    (= (mir-ipra-byte data s) 46)
    (= (mir-ipra-u32 data (+ s 1)) 1651469415)
    (= (mir-ipra-byte data (+ s 5)) 108)
    (= (mir-ipra-byte data (+ s 6)) 32)))

;; True iff `[s, e)` starts with `.L_tl_tail_` (11 bytes).
(define (mir-ipra-is-cross-fn-tail-label? [data : (Ptr u8)] [s : i64] [e : i64]) : bool
  (and
    (<= (+ s 11) e)
    (= (mir-ipra-u32 data s) 1952402478)
    (= (mir-ipra-u32 data (+ s 4)) 1635016556)
    (= (mir-ipra-byte data (+ s 8)) 105)
    (= (mir-ipra-byte data (+ s 9)) 108)
    (= (mir-ipra-byte data (+ s 10)) 95)))

;; True iff `[s, e)` starts with `_tl_outline_` (12 bytes) or
;; `_tl_stdlib_outline_` (19 bytes).
(define (mir-ipra-is-outline-label? [data : (Ptr u8)] [s : i64] [e : i64]) : bool
  (and
    (<= (+ s 12) e)
    (= (mir-ipra-u32 data s) 1600943199)
    (or
      (and
        (= (mir-ipra-u32 data (+ s 4)) 1819571567)
        (= (mir-ipra-byte data (+ s 8)) 105)
        (= (mir-ipra-byte data (+ s 9)) 110)
        (= (mir-ipra-byte data (+ s 10)) 101)
        (= (mir-ipra-byte data (+ s 11)) 95))
      (and
        (<= (+ s 19) e)
        (= (mir-ipra-u32 data (+ s 4)) 1818522739)
        (= (mir-ipra-byte data (+ s 8)) 105)
        (= (mir-ipra-byte data (+ s 9)) 98)
        (= (mir-ipra-byte data (+ s 10)) 95)
        (= (mir-ipra-u32 data (+ s 11)) 1819571567)
        (= (mir-ipra-byte data (+ s 15)) 105)
        (= (mir-ipra-byte data (+ s 16)) 110)
        (= (mir-ipra-byte data (+ s 17)) 101)
        (= (mir-ipra-byte data (+ s 18)) 95)))))

;; True iff `[s, e)` starts with `tl_copy_chunks_` (15 bytes).
(define (mir-ipra-is-copy-thunk-prefix? [data : (Ptr u8)] [s : i64] [e : i64]) : bool
  (and
    (<= (+ s 15) e)
    (= (mir-ipra-u32 data s) 1667198068)
    (= (mir-ipra-u32 data (+ s 4)) 1601794159)
    (= (mir-ipra-u32 data (+ s 8)) 1853188195)
    (= (mir-ipra-byte data (+ s 12)) 107)
    (= (mir-ipra-byte data (+ s 13)) 115)
    (= (mir-ipra-byte data (+ s 14)) 95)))

;; True iff `[os, e)` is an intra-function local label target (leading `.`
;; excluding cross-function `.L_tl_tail_` labels, or leading ASCII digit).
(define (mir-ipra-local-target? [data : (Ptr u8)] [os : i64] [e : i64]) : bool
  (and
    (< os e)
    (let
      [ob0 : i64 (mir-ipra-byte data os)]
      (or
        (and (= ob0 46) (not (mir-ipra-is-cross-fn-tail-label? data os e)))
        (and (>= ob0 48) (<= ob0 57))))))

(define (mir-ipra-parse-nonneg-int [data : (Ptr u8)] [s : i64] [e : i64]) : i64
  (if (>= s e)
    -1
    (let
      [val : i64 0]
      (for [i (iterator.range s e)]
        (let
          [b : i64 (mir-ipra-byte data i)]
          (if (or (< b 48) (> b 57))
            (return -1)
            (set! val (+ (* val 10) (- b 48))))))
      val)))

;; O(1) byte-switch AT&T register parser for `[s, e)` without trailing `{...}`.
;; Returns 0..15 for GP regs, 32..47 for xmm/ymm/zmm0..15, 48 for
;; xmm/ymm/zmm16..31 or k0..k7, or -1 (fail-closed) if unrecognized.
(define (mir-ipra-parse-reg-plain [data : (Ptr u8)] [s : i64] [end : i64]) : i64
  (let
    [len : i64 (- end s)]
    (if (or (< len 3) (> len 6) (!= (mir-ipra-byte data s) 37))
      -1
      (let
        [b1 : i64 (mir-ipra-byte data (+ s 1))]
        [b2 : i64 (mir-ipra-byte data (+ s 2))]
        (cond
          [(= len 4)
            (let
              [b3 : i64 (mir-ipra-byte data (+ s 3))]
              (cond
                [(or (= b1 114) (= b1 101))
                  (cond
                    ;; %rax/%eax, %rcx/%ecx, %rdx/%edx, %rbx/%ebx
                    [(= b3 120)
                      (cond
                        [(= b2 97) 0]
                        [(= b2 99) 1]
                        [(= b2 100) 2]
                        [(= b2 98) 3]
                        [else -1])]
                    ;; %rsp/%esp, %rbp/%ebp
                    [(= b3 112) (cond [(= b2 115) 4] [(= b2 98) 5] [else -1])]
                    ;; %rsi/%esi, %rdi/%edi
                    [(= b3 105) (cond [(= b2 115) 6] [(= b2 100) 7] [else -1])]
                    ;; %r10..%r15
                    [(and (= b1 114) (= b2 49) (>= b3 48) (<= b3 53))
                      (+ 10 (- b3 48))]
                    ;; %r8[dwb] / %r9[dwb]
                    [(and
                        (= b1 114)
                        (or (= b2 56) (= b2 57))
                        (or (= b3 100) (= b3 119) (= b3 98)))
                      (- b2 48)]
                    [else -1])]
                ;; %spl, %bpl, %sil, %dil
                [(= b3 108)
                  (cond
                    [(and (= b1 115) (= b2 112)) 4]
                    [(and (= b1 98) (= b2 112)) 5]
                    [(and (= b1 115) (= b2 105)) 6]
                    [(and (= b1 100) (= b2 105)) 7]
                    [else -1])]
                [else -1]))]
          [(= len 3)
            (cond
              ;; %r8, %r9
              [(and (= b1 114) (or (= b2 56) (= b2 57))) (- b2 48)]
              ;; %ax/%al/%ah
              [(and (= b1 97) (or (= b2 120) (= b2 108) (= b2 104))) 0]
              ;; %cx/%cl/%ch
              [(and (= b1 99) (or (= b2 120) (= b2 108) (= b2 104))) 1]
              ;; %dx/%dl/%dh, %di
              [(= b1 100)
                (cond
                  [(or (= b2 120) (= b2 108) (= b2 104)) 2]
                  [(= b2 105) 7]
                  [else -1])]
              ;; %bx/%bl/%bh, %bp
              [(= b1 98)
                (cond
                  [(or (= b2 120) (= b2 108) (= b2 104)) 3]
                  [(= b2 112) 5]
                  [else -1])]
              ;; %sp, %si
              [(= b1 115) (cond [(= b2 112) 4] [(= b2 105) 6] [else -1])]
              ;; %k0..%k7
              [(and (= b1 107) (>= b2 48) (<= b2 55)) 48]
              [else -1])]
          [(= len 5)
            (let
              [b3 : i64 (mir-ipra-byte data (+ s 3))]
              [b4 : i64 (mir-ipra-byte data (+ s 4))]
              (cond
                ;; %xmm0..9 / %ymm0..9 / %zmm0..9
                [(and
                    (or (= b1 120) (= b1 121) (= b1 122))
                    (= b2 109)
                    (= b3 109)
                    (>= b4 48)
                    (<= b4 57))
                  (+ 32 (- b4 48))]
                ;; %r10[dwb]..%r15[dwb]
                [(and
                    (= b1 114)
                    (= b2 49)
                    (>= b3 48)
                    (<= b3 53)
                    (or (= b4 100) (= b4 119) (= b4 98)))
                  (+ 10 (- b3 48))]
                [else -1]))]
          [else
            ;; len == 6: %xmm10..31 / %ymm10..31 / %zmm10..31
            (let
              [b3 : i64 (mir-ipra-byte data (+ s 3))]
              [b4 : i64 (mir-ipra-byte data (+ s 4))]
              [b5 : i64 (mir-ipra-byte data (+ s 5))]
              (if (and
                (or (= b1 120) (= b1 121) (= b1 122))
                (= b2 109)
                (= b3 109)
                (>= b4 48)
                (<= b4 57)
                (>= b5 48)
                (<= b5 57))
                (let
                  [num : i64 (+ (* (- b4 48) 10) (- b5 48))]
                  (cond [(< num 16) (+ 32 num)] [(< num 32) 48] [else -1]))
                -1))])))))

(define (mir-ipra-parse-reg [data : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [plain : i64 (mir-ipra-parse-reg-plain data s e)]
    (if (>= plain 0)
      plain
      ;; Slow fallback: strip trailing AVX-512 opmask `{kN}` / `{z}` decorator.
      (if (< (- e s) 4)
        -1
        (let
          [brace : i64
            (be_operand.compiler-backend-peephole-scan-byte-range data s e 123)]
          (if (< brace e)
            (mir-ipra-parse-reg-plain data s brace)
            -1))))))

(define (mir-ipra-record-reg-id!
  [acc : (&mut acc MirIpraClobberAcc)]
  [rid : i64]) : unit
  (cond
    [(and (>= rid 0) (< rid 16)) (set! acc.gp (bit-or acc.gp (shl 1 rid)))]
    [(and (>= rid 32) (< rid 48))
      (set! acc.xmm (bit-or acc.xmm (shl 1 (- rid 32))))]
    [(= rid 48) unit]
    [else (set! acc.fail-closed? true)]))

(define (mir-ipra-record-dst-operand!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [s : i64]
  [e : i64]) : unit
  (let
    [lo : i64 s]
    [hi : i64 e]
    (while (and (< lo hi) (= (mir-ipra-byte data lo) 32))
      (+= lo 1))
    (while (and (> hi lo) (= (mir-ipra-byte data (- hi 1)) 32))
      (-= hi 1))
    (if (>= lo hi)
      (set! acc.fail-closed? true)
      (let
        [b0 : i64 (mir-ipra-byte data lo)]
        (cond
          [(= b0 37)
            ;; Register operand (or segment-prefixed memory like `%fs:0`).
            (let
              [rid : i64 (mir-ipra-parse-reg data lo hi)]
              (if (>= rid 0)
                (mir-ipra-record-reg-id! acc rid)
                (let
                  [colon : i64
                    (be_operand.compiler-backend-peephole-scan-byte-range
                      data
                      lo
                      hi
                      58)]
                  (unless (< colon hi) (set! acc.fail-closed? true)))))]
          [(= b0 36) (set! acc.fail-closed? true)]
          [else
            ;; Memory operand: must contain `(` and no bare `%` outside parens.
            (let
              [depth : i64 0]
              [saw-paren? : bool false]
              [bad? : bool false]
              (for [i (iterator.range lo hi)]
                (let
                  [b : i64 (mir-ipra-byte data i)]
                  (cond
                    [(= b 40)
                      (+= depth 1)
                      (set! saw-paren? true)]
                    [(= b 41) (-= depth 1)]
                    [(and (= b 37) (= depth 0)) (set! bad? true)]
                    [else unit])))
              (when (or bad? (not saw-paren?)) (set! acc.fail-closed? true)))])))))

;; Reverse scan for the last top-level comma in `[s, e)` (tracks parens in reverse).
;; Much faster than forward scanning on memory-src -> reg-dst instructions.
(define (mir-ipra-last-comma [data : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [depth : i64 0]
    [i : i64 (- e 1)]
    (while (>= i s)
      (let
        [b : i64 (mir-ipra-byte data i)]
        (cond
          [(= b 41) (+= depth 1)]
          [(= b 40) (-= depth 1)]
          [(and (= b 44) (= depth 0)) (return i)]
          [else unit]))
      (-= i 1))
    -1))

(define (mir-ipra-first-comma [data : (Ptr u8)] [s : i64] [e : i64]) : i64
  (let
    [depth : i64 0]
    (for [i (iterator.range s e)]
      (let
        [b : i64 (mir-ipra-byte data i)]
        (cond
          [(= b 40) (+= depth 1)]
          [(= b 41) (-= depth 1)]
          [(and (= b 44) (= depth 0)) (return i)]
          [else unit])))
    -1))

;; Fast last-operand recorder for write-last mnemonics. When the line ends with
;; a plain register token preceded by `, ` or ` `, parses it directly in O(1).
(define (mir-ipra-record-write-last!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [os : i64]
  [e : i64]) : unit
  (when
    (and (< os e) (!= (mir-ipra-byte data (- e 1)) 41))
    (let
      [p : i64 (- e 1)]
      [lim : i64
        (if (> (- e 8) os)
          (- e 8)
          os)]
      (while (and (>= p lim) (!= (mir-ipra-byte data p) 37))
        (-= p 1))
      (when
        (and
          (>= p os)
          (= (mir-ipra-byte data p) 37)
          (or
            (= p os)
            (let
              [prev : i64 (mir-ipra-byte data (- p 1))]
              (or (= prev 32) (= prev 44)))))
        (let
          [rid : i64 (mir-ipra-parse-reg-plain data p e)]
          (when (>= rid 0) (mir-ipra-record-reg-id! acc rid) (return unit))))))
  (let
    [lc : i64 (mir-ipra-last-comma data os e)]
    (mir-ipra-record-dst-operand!
      acc
      data
      (if (< lc 0)
        os
        (+ lc 1))
      e)))

(define (mir-ipra-size-suffix? [b : i64]) : bool
  (or (= b 98) (= b 119) (= b 108) (= b 113)))

(define (mir-ipra-fp-suffix2? [b0 : i64] [b1 : i64]) : bool
  (and (or (= b0 115) (= b0 112)) (or (= b1 115) (= b1 100))))

;; O(1) first-byte/length zero-write mnemonic classifier.
;; Exact match to the 42 zero-write mnemonics + `prefetch*`.
(define (mir-ipra-zero-write-mnemonic?
  [data : (Ptr u8)]
  [ms : i64]
  [mlen : i64]
  [b0 : i64]) : bool
  (cond
    ;; c: cmp[bwlq], cld, comiss, comisd
    [(= b0 99)
      (cond
        [(= mlen 4)
          (let
            [w : i64 (mir-ipra-u32 data ms)]
            (or
              (= w 1903193443)
              (= w 1819307363)
              (= w 2003856739)
              (= w 1651535203)))]
        [(= mlen 3)
          (and
            (= (mir-ipra-byte data (+ ms 1)) 108)
            (= (mir-ipra-byte data (+ ms 2)) 100))]
        [(= mlen 6)
          (and
            (= (mir-ipra-u32 data ms) 1768779619)
            (= (mir-ipra-byte data (+ ms 4)) 115)
            (let
              [b5 : i64 (mir-ipra-byte data (+ ms 5))]
              (or (= b5 115) (= b5 100))))]
        [else false])]
    ;; t: test[bwlq]
    [(= b0 116)
      (and
        (= mlen 5)
        (= (mir-ipra-u32 data ms) 1953719668)
        (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4))))]
    ;; p: push[qlw], pause, ptest, prefetch*
    [(= b0 112)
      (cond
        [(= mlen 5)
          (let
            [w : i64 (mir-ipra-u32 data ms)]
            [b4 : i64 (mir-ipra-byte data (+ ms 4))]
            (or
              (and (= w 1752397168) (or (= b4 113) (= b4 108) (= b4 119)))
              (and (= w 1937072496) (= b4 101))
              (and (= w 1936028784) (= b4 116))))]
        [(>= mlen 8)
          (and
            (= (mir-ipra-u32 data ms) 1717924464)
            (= (mir-ipra-byte data (+ ms 4)) 101)
            (= (mir-ipra-byte data (+ ms 5)) 116)
            (= (mir-ipra-byte data (+ ms 6)) 99)
            (= (mir-ipra-byte data (+ ms 7)) 104))]
        [else false])]
    ;; r: ret, retq
    [(= b0 114)
      (cond
        [(= mlen 3)
          (and
            (= (mir-ipra-byte data (+ ms 1)) 101)
            (= (mir-ipra-byte data (+ ms 2)) 116))]
        [(= mlen 4) (= (mir-ipra-u32 data ms) 1903453554)]
        [else false])]
    ;; n: nop, nopl, nopw
    [(= b0 110)
      (cond
        [(= mlen 3)
          (and
            (= (mir-ipra-byte data (+ ms 1)) 111)
            (= (mir-ipra-byte data (+ ms 2)) 112))]
        [(= mlen 4)
          (let
            [w : i64 (mir-ipra-u32 data ms)]
            (or (= w 1819307886) (= w 2003857262)))]
        [else false])]
    ;; u: ud2, ucomiss, ucomisd
    [(= b0 117)
      (cond
        [(= mlen 3)
          (and
            (= (mir-ipra-byte data (+ ms 1)) 100)
            (= (mir-ipra-byte data (+ ms 2)) 50))]
        [(= mlen 7)
          (and
            (= (mir-ipra-u32 data ms) 1836016501)
            (= (mir-ipra-byte data (+ ms 4)) 105)
            (= (mir-ipra-byte data (+ ms 5)) 115)
            (let
              [b6 : i64 (mir-ipra-byte data (+ ms 6))]
              (or (= b6 115) (= b6 100))))]
        [else false])]
    ;; v: vzeroupper, vucomiss, vucomisd, vcomiss, vcomisd, vptest
    [(= b0 118)
      (cond
        [(= mlen 10)
          (and
            (= (mir-ipra-u32 data ms) 1919253110)
            (= (mir-ipra-byte data (+ ms 4)) 111)
            (= (mir-ipra-byte data (+ ms 5)) 117)
            (= (mir-ipra-byte data (+ ms 6)) 112)
            (= (mir-ipra-byte data (+ ms 7)) 112)
            (= (mir-ipra-byte data (+ ms 8)) 101)
            (= (mir-ipra-byte data (+ ms 9)) 114))]
        [(= mlen 8)
          (and
            (= (mir-ipra-u32 data ms) 1868789110)
            (= (mir-ipra-byte data (+ ms 4)) 109)
            (= (mir-ipra-byte data (+ ms 5)) 105)
            (= (mir-ipra-byte data (+ ms 6)) 115)
            (let
              [b7 : i64 (mir-ipra-byte data (+ ms 7))]
              (or (= b7 115) (= b7 100))))]
        [(= mlen 7)
          (and
            (= (mir-ipra-u32 data ms) 1836016502)
            (= (mir-ipra-byte data (+ ms 4)) 105)
            (= (mir-ipra-byte data (+ ms 5)) 115)
            (let
              [b6 : i64 (mir-ipra-byte data (+ ms 6))]
              (or (= b6 115) (= b6 100))))]
        [(= mlen 6)
          (and
            (= (mir-ipra-u32 data ms) 1702129782)
            (= (mir-ipra-byte data (+ ms 4)) 115)
            (= (mir-ipra-byte data (+ ms 5)) 116))]
        [else false])]
    ;; b: bt, btw, btl, btq
    [(= b0 98)
      (and
        (or (= mlen 2) (= mlen 3))
        (= (mir-ipra-byte data (+ ms 1)) 116)
        (or
          (= mlen 2)
          (let
            [b2 : i64 (mir-ipra-byte data (+ ms 2))]
            (or (= b2 119) (= b2 108) (= b2 113)))))]
    ;; l: leave, leaveq, lfence
    [(= b0 108)
      (cond
        [(= mlen 5)
          (and
            (= (mir-ipra-u32 data ms) 1986094444)
            (= (mir-ipra-byte data (+ ms 4)) 101))]
        [(= mlen 6)
          (let
            [w : i64 (mir-ipra-u32 data ms)]
            (or
              (and
                (= w 1986094444)
                (= (mir-ipra-byte data (+ ms 4)) 101)
                (= (mir-ipra-byte data (+ ms 5)) 113))
              (and
                (= w 1852139116)
                (= (mir-ipra-byte data (+ ms 4)) 99)
                (= (mir-ipra-byte data (+ ms 5)) 101))))]
        [else false])]
    ;; m: mfence
    [(= b0 109)
      (and
        (= mlen 6)
        (= (mir-ipra-u32 data ms) 1852139117)
        (= (mir-ipra-byte data (+ ms 4)) 99)
        (= (mir-ipra-byte data (+ ms 5)) 101))]
    ;; s: sfence, std
    [(= b0 115)
      (cond
        [(= mlen 3)
          (and
            (= (mir-ipra-byte data (+ ms 1)) 116)
            (= (mir-ipra-byte data (+ ms 2)) 100))]
        [(= mlen 6)
          (and
            (= (mir-ipra-u32 data ms) 1852139123)
            (= (mir-ipra-byte data (+ ms 4)) 99)
            (= (mir-ipra-byte data (+ ms 5)) 101))]
        [else false])]
    ;; i: int3
    [(= b0 105) (and (= mlen 4) (= (mir-ipra-u32 data ms) 863268457))]
    ;; e: endbr64
    [(= b0 101)
      (and
        (= mlen 7)
        (= (mir-ipra-u32 data ms) 1650749029)
        (= (mir-ipra-byte data (+ ms 4)) 114)
        (= (mir-ipra-byte data (+ ms 5)) 54)
        (= (mir-ipra-byte data (+ ms 6)) 52))]
    [else false]))

;; O(1) first-byte/length allowlist of AT&T x86-64 mnemonics that write ONLY
;; their last operand (after special-case mnemonics have been checked).
(define (mir-ipra-write-last-mnemonic?
  [data : (Ptr u8)]
  [ms : i64]
  [mlen : i64]
  [b0 : i64]) : bool
  (cond
    ;; m: mov* (non-rep movsb/w/l/q handled earlier!), min*, max*, mul[sp][sd]
    [(= b0 109)
      (if (< mlen 3)
        false
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (cond
            [(and (= b1 111) (= b2 118))
              (not
                (and
                  (= mlen 5)
                  (= (mir-ipra-byte data (+ ms 3)) 115)
                  (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4)))))]
            [(and (= b1 105) (= b2 110)) true]
            [(and (= b1 97) (= b2 120)) true]
            [(and
                (= mlen 5)
                (= b1 117)
                (= b2 108)
                (mir-ipra-fp-suffix2?
                  (mir-ipra-byte data (+ ms 3))
                  (mir-ipra-byte data (+ ms 4))))
              true]
            [else false])))]
    ;; a: add*, adc*, and*, aes*
    [(= b0 97)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (or
            (and (= b1 100) (or (= b2 100) (= b2 99)))
            (and (= b1 110) (= b2 100))
            (and (= b1 101) (= b2 115)))))]
    ;; s: sub*, sbb*, shl*, shr*, sal*, sar*, set*, sqrt*, shuf*, sha*
    [(= b0 115)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (cond
            [(= b1 117) (= b2 98)]
            [(= b1 104)
              (or
                (= b2 108)
                (= b2 114)
                (= b2 97)
                (and (>= mlen 4) (= (mir-ipra-u32 data ms) 1718970483)))]
            [(= b1 97) (or (= b2 108) (= b2 114))]
            [(= b1 101) (= b2 116)]
            [(= b1 98) (= b2 98)]
            [(= b1 113) (and (>= mlen 4) (= (mir-ipra-u32 data ms) 1953657203))]
            [else false])))]
    ;; l: lea*, lzcnt*
    [(= b0 108)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          (cond
            [(= b1 101) (= (mir-ipra-byte data (+ ms 2)) 97)]
            [(= b1 122)
              (and
                (>= mlen 5)
                (= (mir-ipra-u32 data ms) 1852013164)
                (= (mir-ipra-byte data (+ ms 4)) 116))]
            [else false])))]
    ;; x: xor*
    [(= b0 120)
      (and
        (>= mlen 3)
        (= (mir-ipra-byte data (+ ms 1)) 111)
        (= (mir-ipra-byte data (+ ms 2)) 114))]
    ;; c: cmov*, cvt*, cmp[sp][sd]
    [(= b0 99)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          (cond
            [(= b1 109)
              (or
                (and (>= mlen 4) (= (mir-ipra-u32 data ms) 1987013987))
                (and
                  (= mlen 5)
                  (= (mir-ipra-byte data (+ ms 2)) 112)
                  (mir-ipra-fp-suffix2?
                    (mir-ipra-byte data (+ ms 3))
                    (mir-ipra-byte data (+ ms 4)))))]
            [(= b1 118) (= (mir-ipra-byte data (+ ms 2)) 116)]
            [else false])))]
    ;; o: or*
    [(= b0 111) (and (>= mlen 2) (= (mir-ipra-byte data (+ ms 1)) 114))]
    ;; n: neg*, not*
    [(= b0 110)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (or (and (= b1 101) (= b2 103)) (and (= b1 111) (= b2 116)))))]
    ;; p: pop[qlw], psadbw, pclmulqdq, popcnt*, pxor*, pand*, por*, padd*,
    ;; psub*, pmul*, pmin*, pmax*, psll*, psrl*, psra*, pshuf*, punpck*,
    ;; pack*, pinsr*, pextr*, pblend*, pmov*, pcmpeq*, pcmpgt*, pabs*,
    ;; psign*, phadd*, phsub*, pmadd*, pavg*, pdep*, pext*
    [(= b0 112)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (cond
            [(and (= b1 111) (= b2 114)) true]
            [(and
                (= mlen 4)
                (= b1 111)
                (= b2 112)
                (let
                  [b3 : i64 (mir-ipra-byte data (+ ms 3))]
                  (or (= b3 113) (= b3 108) (= b3 119))))
              true]
            [(< mlen 4) false]
            [else
              (let
                [w : i64 (mir-ipra-u32 data ms)]
                (cond
                  [(or
                      (= w 1919907952)
                      (= w 1684955504)
                      (= w 1684300144)
                      (= w 1651864432)
                      (= w 1819635056)
                      (= w 1852403056)
                      (= w 2019650928)
                      (= w 1819046768)
                      (= w 1819439984)
                      (= w 1634890608)
                      (= w 1801675120)
                      (= w 1987014000)
                      (= w 1935827312)
                      (= w 1735811440)
                      (= w 1885693040)
                      (= w 1954047344))
                    true]
                  [(and (>= mlen 5) (= w 1969779568))
                    (= (mir-ipra-byte data (+ ms 4)) 102)]
                  [(and (>= mlen 5) (= w 1936615792))
                    (= (mir-ipra-byte data (+ ms 4)) 114)]
                  [(and (>= mlen 5) (= w 1734964080))
                    (= (mir-ipra-byte data (+ ms 4)) 110)]
                  [(and (>= mlen 5) (= w 1684105328))
                    (= (mir-ipra-byte data (+ ms 4)) 100)]
                  [(and (>= mlen 5) (= w 1970497648))
                    (= (mir-ipra-byte data (+ ms 4)) 98)]
                  [(and (>= mlen 5) (= w 1684106608))
                    (= (mir-ipra-byte data (+ ms 4)) 100)]
                  [(and (>= mlen 6) (= w 1668312944))
                    (and
                      (= (mir-ipra-byte data (+ ms 4)) 110)
                      (= (mir-ipra-byte data (+ ms 5)) 116))]
                  [(and (>= mlen 6) (= w 1886287216))
                    (and
                      (= (mir-ipra-byte data (+ ms 4)) 99)
                      (= (mir-ipra-byte data (+ ms 5)) 107))]
                  [(and (>= mlen 6) (= w 1701601904))
                    (and
                      (= (mir-ipra-byte data (+ ms 4)) 110)
                      (= (mir-ipra-byte data (+ ms 5)) 100))]
                  [(and (>= mlen 6) (= w 1886217072))
                    (let
                      [b4 : i64 (mir-ipra-byte data (+ ms 4))]
                      [b5 : i64 (mir-ipra-byte data (+ ms 5))]
                      (or
                        (and (= b4 101) (= b5 113))
                        (and (= b4 103) (= b5 116))))]
                  [(and (= mlen 6) (= w 1684108144))
                    (and
                      (= (mir-ipra-byte data (+ ms 4)) 98)
                      (= (mir-ipra-byte data (+ ms 5)) 119))]
                  [(and (= mlen 9) (= w 1835819888))
                    (and
                      (= (mir-ipra-byte data (+ ms 4)) 117)
                      (= (mir-ipra-byte data (+ ms 5)) 108)
                      (= (mir-ipra-byte data (+ ms 6)) 113)
                      (= (mir-ipra-byte data (+ ms 7)) 100)
                      (= (mir-ipra-byte data (+ ms 8)) 113))]
                  [else false]))])))]
    ;; v: AVX/AVX2/AVX-512 single-dest (exclude vzeroall, vgather*, vpgather*)
    [(= b0 118)
      (and
        (>= mlen 4)
        (let
          [w : i64 (mir-ipra-u32 data ms)]
          (and
            (not
              (and
                (= mlen 8)
                (= w 1919253110)
                (= (mir-ipra-byte data (+ ms 4)) 111)
                (= (mir-ipra-byte data (+ ms 5)) 97)
                (= (mir-ipra-byte data (+ ms 6)) 108)
                (= (mir-ipra-byte data (+ ms 7)) 108)))
            (not
              (and
                (>= mlen 7)
                (= w 1952540534)
                (= (mir-ipra-byte data (+ ms 4)) 104)
                (= (mir-ipra-byte data (+ ms 5)) 101)
                (= (mir-ipra-byte data (+ ms 6)) 114)))
            (not
              (and
                (>= mlen 8)
                (= w 1634168950)
                (= (mir-ipra-byte data (+ ms 4)) 116)
                (= (mir-ipra-byte data (+ ms 5)) 104)
                (= (mir-ipra-byte data (+ ms 6)) 101)
                (= (mir-ipra-byte data (+ ms 7)) 114))))))]
    ;; i: inc*, insertps
    [(= b0 105)
      (or
        (and
          (>= mlen 3)
          (= (mir-ipra-byte data (+ ms 1)) 110)
          (= (mir-ipra-byte data (+ ms 2)) 99))
        (and
          (= mlen 8)
          (= (mir-ipra-u32 data ms) 1702063721)
          (= (mir-ipra-byte data (+ ms 4)) 114)
          (= (mir-ipra-byte data (+ ms 5)) 116)
          (= (mir-ipra-byte data (+ ms 6)) 112)
          (= (mir-ipra-byte data (+ ms 7)) 115)))]
    ;; d: dec*, div[sp][sd]
    [(= b0 100)
      (or
        (and
          (>= mlen 3)
          (= (mir-ipra-byte data (+ ms 1)) 101)
          (= (mir-ipra-byte data (+ ms 2)) 99))
        (and
          (= mlen 5)
          (= (mir-ipra-byte data (+ ms 1)) 105)
          (= (mir-ipra-byte data (+ ms 2)) 118)
          (mir-ipra-fp-suffix2?
            (mir-ipra-byte data (+ ms 3))
            (mir-ipra-byte data (+ ms 4)))))]
    ;; b: bsf*, bsr*, bswap*, bts*, btr*, btc*, blend*, bls*, bextr*, bzhi*
    [(= b0 98)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (cond
            [(= b1 115)
              (or
                (= b2 102)
                (= b2 114)
                (and
                  (>= mlen 5)
                  (= (mir-ipra-u32 data ms) 1635218274)
                  (= (mir-ipra-byte data (+ ms 4)) 112)))]
            [(= b1 116) (or (= b2 115) (= b2 114) (= b2 99))]
            [(= b1 108)
              (or
                (= b2 115)
                (and
                  (>= mlen 5)
                  (= (mir-ipra-u32 data ms) 1852140642)
                  (= (mir-ipra-byte data (+ ms 4)) 100)))]
            [(= b1 101)
              (and
                (>= mlen 5)
                (= (mir-ipra-u32 data ms) 1954047330)
                (= (mir-ipra-byte data (+ ms 4)) 114))]
            [(= b1 122) (and (>= mlen 4) (= (mir-ipra-u32 data ms) 1768454754))]
            [else false])))]
    ;; r: rol*, ror*, round*, rcpss, rsqrtss
    [(= b0 114)
      (and
        (>= mlen 3)
        (let
          [b1 : i64 (mir-ipra-byte data (+ ms 1))]
          [b2 : i64 (mir-ipra-byte data (+ ms 2))]
          (cond
            [(= b1 111)
              (or
                (= b2 108)
                (= b2 114)
                (and
                  (>= mlen 5)
                  (= (mir-ipra-u32 data ms) 1853190002)
                  (= (mir-ipra-byte data (+ ms 4)) 100)))]
            [(= mlen 5)
              (and
                (= (mir-ipra-u32 data ms) 1936745330)
                (= (mir-ipra-byte data (+ ms 4)) 115))]
            [(= mlen 7)
              (and
                (= (mir-ipra-u32 data ms) 1920037746)
                (= (mir-ipra-byte data (+ ms 4)) 116)
                (= (mir-ipra-byte data (+ ms 5)) 115)
                (= (mir-ipra-byte data (+ ms 6)) 115))]
            [else false])))]
    ;; t: tzcnt*
    [(= b0 116)
      (and
        (>= mlen 5)
        (= (mir-ipra-u32 data ms) 1852013172)
        (= (mir-ipra-byte data (+ ms 4)) 116))]
    ;; u: unpck*
    [(= b0 117)
      (and
        (>= mlen 5)
        (= (mir-ipra-u32 data ms) 1668312693)
        (= (mir-ipra-byte data (+ ms 4)) 107))]
    ;; k: kmov*, kand*, kor*, kxor*, knot*, kshift*, kadd*
    [(= b0 107)
      (and
        (>= mlen 3)
        (or
          (and
            (= (mir-ipra-byte data (+ ms 1)) 111)
            (= (mir-ipra-byte data (+ ms 2)) 114))
          (and
            (>= mlen 4)
            (let
              [w : i64 (mir-ipra-u32 data ms)]
              (or
                (= w 1987013995)
                (= w 1684955499)
                (= w 1919907947)
                (= w 1953459819)
                (= w 1684300139)
                (and
                  (>= mlen 6)
                  (= w 1768452971)
                  (= (mir-ipra-byte data (+ ms 4)) 102)
                  (= (mir-ipra-byte data (+ ms 5)) 116)))))))]
    ;; e: extractps
    [(= b0 101)
      (and
        (= mlen 9)
        (= (mir-ipra-u32 data ms) 1920235621)
        (= (mir-ipra-byte data (+ ms 4)) 97)
        (= (mir-ipra-byte data (+ ms 5)) 99)
        (= (mir-ipra-byte data (+ ms 6)) 116)
        (= (mir-ipra-byte data (+ ms 7)) 112)
        (= (mir-ipra-byte data (+ ms 8)) 115))]
    [else false]))

(define (mir-ipra-scan-call-target-raw!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [ts : i64]
  [te : i64]
  [backend-state : be_state.CompilerBackendState]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [current-scc : i64]
  [emitted-known : (MutPtr bool)]
  [emitted-gp : (MutPtr i64)]
  [emitted-xmm : (MutPtr i64)]) : unit
  (let
    [lo : i64 ts]
    [hi : i64 te]
    (while (and (< lo hi) (= (mir-ipra-byte data lo) 32))
      (+= lo 1))
    (while (and (> hi lo) (= (mir-ipra-byte data (- hi 1)) 32))
      (-= hi 1))
    (if (>= lo hi)
      (set! acc.fail-closed? true)
      (if (mir-ipra-is-copy-thunk-prefix? data lo hi)
        ;; Direct O(1) lookup of the pre-recorded `tl_copy_chunks_<K>` XMM mask.
        (let
          [idx : i64 (mir-ipra-parse-nonneg-int data (+ lo 15) hi)]
          [mask : i64
            (be_state.compiler-backend-state-copy-thunk-xmm-mask
              backend-state
              idx)]
          (if (< mask 0)
            (set! acc.fail-closed? true)
            (set! acc.xmm (bit-or acc.xmm mask))))
        ;; Internal symbol lookup (`@PLT` / extern / unemitted target fails closed).
        (let
          [target-sym : String
            (unsafe
              (string-from-bytes (ptr-offset data lo) (- hi lo)))]
          (match (backend_string_i64_map.get-borrowed sym-to-fn (& target-sym))
            [(LookupFound callee-idx)
              (cond
                [(and
                    (>= current-scc 0)
                    (=
                      (unsafe
                        (ptr-read (ptr-offset scc-id callee-idx)))
                      current-scc))
                  ;; Intra-SCC edge: unioned across all members when the SCC completes.
                  unit]
                [(unsafe
                  (ptr-read (ptr-offset emitted-known callee-idx)))
                  (set!
                    acc.gp
                    (bit-or
                      acc.gp
                      (unsafe
                        (ptr-read (ptr-offset emitted-gp callee-idx)))))
                  (set!
                    acc.xmm
                    (bit-or
                      acc.xmm
                      (unsafe
                        (ptr-read (ptr-offset emitted-xmm callee-idx)))))]
                [else (set! acc.fail-closed? true)])]
            [(LookupMissing) (set! acc.fail-closed? true)]))))))

;; Classify and fold one decoded instruction `(ms, me, os, e)` on line `[line-s, e)`.
(define (mir-ipra-fold-decoded-instr!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [line-s : i64]
  [ms-in : i64]
  [me-in : i64]
  [e : i64]
  [has-tail-indirect? : bool]
  [backend-state : be_state.CompilerBackendState]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [current-scc : i64]
  [emitted-known : (MutPtr bool)]
  [emitted-gp : (MutPtr i64)]
  [emitted-xmm : (MutPtr i64)]) : unit
  (let
    [ms : i64 ms-in]
    [me : i64 me-in]
    ;; Strip `lock` prefix.
    (when
      (and (= (- me ms) 4) (= (mir-ipra-u32 data ms) 1801678700))
      (set! ms me)
      (while (and
        (< ms e)
        (let
          [b : i64 (mir-ipra-byte data ms)]
          (or (= b 32) (= b 9))))
        (+= ms 1))
      (when (>= ms e) (set! acc.fail-closed? true) (return unit))
      (set! me ms)
      (while (and
        (< me e)
        (let
          [b : i64 (mir-ipra-byte data me)]
          (and (!= b 32) (!= b 9))))
        (+= me 1)))
    (let
      [mlen : i64 (- me ms)]
      [b0 : i64 (mir-ipra-byte data ms)]
      [os : i64 me]
      (while (and
        (< os e)
        (let
          [b : i64 (mir-ipra-byte data os)]
          (or (= b 32) (= b 9))))
        (+= os 1))
      (cond
        ;; Hot path: `mov*` (except non-rep string moves `movs[bwlq]`).
        [(and
            (= b0 109)
            (>= mlen 3)
            (= (mir-ipra-byte data (+ ms 1)) 111)
            (= (mir-ipra-byte data (+ ms 2)) 118))
          (if (and
            (= mlen 5)
            (= (mir-ipra-byte data (+ ms 3)) 115)
            (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4))))
            (set! acc.gp (bit-or acc.gp 192))
            (mir-ipra-record-write-last! acc data os e))]
        ;; `j*` (jmp/jmpq and conditional jcc).
        [(= b0 106)
          (cond
            [(and
                (or
                  (= mlen 3)
                  (and (= mlen 4) (= (mir-ipra-byte data (+ ms 3)) 113)))
                (= (mir-ipra-byte data (+ ms 1)) 109)
                (= (mir-ipra-byte data (+ ms 2)) 112))
              (cond
                [(mir-ipra-local-target? data os e) unit]
                [(or (>= os e) (mir-ipra-is-cross-fn-tail-label? data os e))
                  (set! acc.fail-closed? true)]
                [(= (mir-ipra-byte data os) 42)
                  (when has-tail-indirect? (set! acc.fail-closed? true))]
                [else
                  (mir-ipra-scan-call-target-raw!
                    acc
                    data
                    os
                    e
                    backend-state
                    sym-to-fn
                    scc-id
                    current-scc
                    emitted-known
                    emitted-gp
                    emitted-xmm)])]
            [(and (>= mlen 2) (<= mlen 4))
              (cond
                [(mir-ipra-local-target? data os e) unit]
                [(or
                    (>= os e)
                    (= (mir-ipra-byte data os) 42)
                    (mir-ipra-is-cross-fn-tail-label? data os e))
                  (set! acc.fail-closed? true)]
                [else
                  (mir-ipra-scan-call-target-raw!
                    acc
                    data
                    os
                    e
                    backend-state
                    sym-to-fn
                    scc-id
                    current-scc
                    emitted-known
                    emitted-gp
                    emitted-xmm)])]
            [else (set! acc.fail-closed? true)])]
        ;; `call` / `callq`.
        [(and
            (= b0 99)
            (or
              (= mlen 4)
              (and (= mlen 5) (= (mir-ipra-byte data (+ ms 4)) 113)))
            (= (mir-ipra-u32 data ms) 1819042147))
          (unless
            (be_peephole.compiler-backend-peephole-line-noreturn-abort?
              data
              line-s
              e)
            (if (or (>= os e) (= (mir-ipra-byte data os) 42))
              (set! acc.fail-closed? true)
              (mir-ipra-scan-call-target-raw!
                acc
                data
                os
                e
                backend-state
                sym-to-fn
                scc-id
                current-scc
                emitted-known
                emitted-gp
                emitted-xmm)))]
        ;; `rep` / `repe` / `repz` / `repne` / `repnz` string ops.
        [(and
            (= b0 114)
            (>= mlen 3)
            (<= mlen 5)
            (= (mir-ipra-byte data (+ ms 1)) 101)
            (= (mir-ipra-byte data (+ ms 2)) 112)
            (or
              (= mlen 3)
              (and
                (= mlen 4)
                (let
                  [b3 : i64 (mir-ipra-byte data (+ ms 3))]
                  (or (= b3 101) (= b3 122))))
              (and
                (= mlen 5)
                (= (mir-ipra-byte data (+ ms 3)) 110)
                (let
                  [b4 : i64 (mir-ipra-byte data (+ ms 4))]
                  (or (= b4 101) (= b4 122))))))
          (let
            [olen : i64 (- e os)]
            (cond
              [(and (>= olen 4) (= (mir-ipra-u32 data os) 1937141613))
                (set! acc.gp (bit-or acc.gp 194))]
              [(and (>= olen 4) (= (mir-ipra-u32 data os) 1936684147))
                (set! acc.gp (bit-or acc.gp 130))]
              [(and
                  (>= olen 4)
                  (let
                    [ow : i64 (mir-ipra-u32 data os)]
                    (or (= ow 1936747875) (= ow 1935762291))))
                (set! acc.gp (bit-or acc.gp 194))]
              [(and
                  (= olen 3)
                  (= (mir-ipra-byte data os) 114)
                  (= (mir-ipra-byte data (+ os 1)) 101)
                  (= (mir-ipra-byte data (+ os 2)) 116))
                unit]
              [else (set! acc.fail-closed? true)]))]
        ;; Zero-write mnemonics (`cmp*`, `test*`, `push*`, `ret*`, `nop*`, ...).
        [(mir-ipra-zero-write-mnemonic? data ms mlen b0) unit]
        ;; Special `c` implicit-write / fail-closed mnemonics:
        ;; `cqto/cqo/cdq/cltd/cwd`, `cltq/cdqe/cwde/cbtw/cbw`,
        ;; `cmpxchg[bwlq]`, `cmpxchg16b`, `cpuid`.
        [(and (= b0 99) (mir-ipra-fold-special-c! acc data ms mlen os e)) unit]
        ;; `div[bwlq]`, `idiv[bwlq]`, `mul[bwlq]`.
        [(and
            (= mlen 4)
            (or (= b0 100) (= b0 109))
            (let
              [w : i64 (mir-ipra-u32 data ms)]
              (or
                (= w 1903585636)
                (= w 1819699556)
                (= w 2004248932)
                (= w 1651927396)
                (= w 1902933357)
                (= w 1819047277)
                (= w 2003596653)
                (= w 1651275117))))
          (set! acc.gp (bit-or acc.gp 5))]
        [(and
            (= b0 105)
            (= mlen 5)
            (= (mir-ipra-u32 data ms) 1986618473)
            (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4))))
          (set! acc.gp (bit-or acc.gp 5))]
        ;; `imul[bwlq]`: 1-op writes `%rax/%rdx` (5), 2/3-op writes last operand.
        [(and
            (= b0 105)
            (= mlen 5)
            (= (mir-ipra-u32 data ms) 1819635049)
            (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4))))
          (let
            [lc : i64 (mir-ipra-last-comma data os e)]
            (if (< lc 0)
              (set! acc.gp (bit-or acc.gp 5))
              (mir-ipra-record-dst-operand! acc data (+ lc 1) e)))]
        ;; `xchg[bwlq]`, `xadd[bwlq]`, `xgetbv`.
        [(and
            (= b0 120)
            (or
              (and
                (= mlen 5)
                (let
                  [w : i64 (mir-ipra-u32 data ms)]
                  (and
                    (or (= w 1734894456) (= w 1684300152))
                    (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 4))))))
              (and
                (= mlen 6)
                (= (mir-ipra-u32 data ms) 1952802680)
                (= (mir-ipra-byte data (+ ms 4)) 98)
                (= (mir-ipra-byte data (+ ms 5)) 118))))
          (if (= mlen 6)
            (set! acc.fail-closed? true)
            (let
              [fc : i64 (mir-ipra-first-comma data os e)]
              (if (< fc 0)
                (set! acc.fail-closed? true)
                (begin
                  (mir-ipra-record-dst-operand! acc data os fc)
                  (mir-ipra-record-dst-operand! acc data (+ fc 1) e)))))]
        ;; `syscall`.
        [(and
            (= b0 115)
            (= mlen 7)
            (= (mir-ipra-u32 data ms) 1668512115)
            (= (mir-ipra-byte data (+ ms 4)) 97)
            (= (mir-ipra-byte data (+ ms 5)) 108)
            (= (mir-ipra-byte data (+ ms 6)) 108))
          (set! acc.fail-closed? true)]
        ;; General write-last allowlist.
        [(mir-ipra-write-last-mnemonic? data ms mlen b0)
          (mir-ipra-record-write-last! acc data os e)]
        [else (set! acc.fail-closed? true)]))))

;; Handle `c`-initial special mnemonics; returns true iff handled.
(define (mir-ipra-fold-special-c!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [ms : i64]
  [mlen : i64]
  [os : i64]
  [e : i64]) : bool
  (cond
    [(= mlen 3)
      (let
        [b1 : i64 (mir-ipra-byte data (+ ms 1))]
        [b2 : i64 (mir-ipra-byte data (+ ms 2))]
        (cond
          [(or
            (and (= b1 113) (= b2 111))
            (and (= b1 100) (= b2 113))
            (and (= b1 119) (= b2 100)))
            (set! acc.gp (bit-or acc.gp 4))
            true]
          [(and (= b1 98) (= b2 119))
            (set! acc.gp (bit-or acc.gp 1))
            true]
          [else false]))]
    [(= mlen 4)
      (let
        [w : i64 (mir-ipra-u32 data ms)]
        (cond
          [(or (= w 1869902179) (= w 1685351523))
            (set! acc.gp (bit-or acc.gp 4))
            true]
          [(or
            (= w 1903455331)
            (= w 1701930083)
            (= w 1701082979)
            (= w 2004116067))
            (set! acc.gp (bit-or acc.gp 1))
            true]
          [else false]))]
    [(and
      (= mlen 5)
      (= (mir-ipra-u32 data ms) 1769304163)
      (= (mir-ipra-byte data (+ ms 4)) 100))
      (set! acc.fail-closed? true)
      true]
    [(and
      (= mlen 8)
      (= (mir-ipra-u32 data ms) 2020633955)
      (= (mir-ipra-byte data (+ ms 4)) 99)
      (= (mir-ipra-byte data (+ ms 5)) 104)
      (= (mir-ipra-byte data (+ ms 6)) 103)
      (mir-ipra-size-suffix? (mir-ipra-byte data (+ ms 7))))
      (set! acc.gp (bit-or acc.gp 1))
      (let
        [lc : i64 (mir-ipra-last-comma data os e)]
        (if (< lc 0)
          (set! acc.fail-closed? true)
          (mir-ipra-record-dst-operand! acc data (+ lc 1) e)))
      true]
    [(and
      (= mlen 10)
      (= (mir-ipra-u32 data ms) 2020633955)
      (= (mir-ipra-byte data (+ ms 4)) 99)
      (= (mir-ipra-byte data (+ ms 5)) 104)
      (= (mir-ipra-byte data (+ ms 6)) 103)
      (= (mir-ipra-byte data (+ ms 7)) 49)
      (= (mir-ipra-byte data (+ ms 8)) 54)
      (= (mir-ipra-byte data (+ ms 9)) 98))
      (set! acc.gp (bit-or acc.gp 5))
      true]
    [else false]))

;; Scan one raw assembly line `[line-s, line-e)` (used for non-streaming PIC,
;; standalone tests, and synthesized `tokens == 0` peephole records).
(define (mir-ipra-scan-line-raw!
  [acc : (&mut acc MirIpraClobberAcc)]
  [data : (Ptr u8)]
  [line-s : i64]
  [line-e : i64]
  [has-tail-indirect? : bool]
  [backend-state : be_state.CompilerBackendState]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [current-scc : i64]
  [emitted-known : (MutPtr bool)]
  [emitted-gp : (MutPtr i64)]
  [emitted-xmm : (MutPtr i64)]) : unit
  (when acc.fail-closed? (return unit))
  (let
    [e : i64 line-e]
    (while (and
      (> e line-s)
      (let
        [b : i64 (mir-ipra-byte data (- e 1))]
        (or (= b 32) (= b 9) (= b 13))))
      (-= e 1))
    (when (<= e line-s) (return unit))
    (let
      [b0 : i64 (mir-ipra-byte data line-s)]
      (when (= b0 35) (return unit))
      (let
        [ms : i64 line-s]
        (while (and
          (< ms e)
          (let
            [b : i64 (mir-ipra-byte data ms)]
            (or (= b 32) (= b 9))))
          (+= ms 1))
        (when (>= ms e) (return unit))
        (let
          [fb : i64 (mir-ipra-byte data ms)]
          (when (= fb 35) (return unit))
          ;; Fail closed on `;` anywhere on a non-comment line.
          (when
            (<
              (be_operand.compiler-backend-peephole-scan-byte-range
                data
                line-s
                e
                59)
              e)
            (set! acc.fail-closed? true)
            (return unit))
          ;; Unindented lines: labels (`foo:`, `.L1:`, `997:`) or directives (`.`).
          (when
            (and (!= b0 32) (!= b0 9))
            (unless
              (or (= b0 46) (= (mir-ipra-byte data (- e 1)) 58))
              (set! acc.fail-closed? true))
            (return unit))
          ;; Indented directives.
          (when (= fb 46) (return unit)))
        (let
          [me : i64 ms]
          (while (and
            (< me e)
            (let
              [b : i64 (mir-ipra-byte data me)]
              (and (!= b 32) (!= b 9))))
            (+= me 1))
          (mir-ipra-fold-decoded-instr!
            acc
            data
            line-s
            ms
            me
            e
            has-tail-indirect?
            backend-state
            sym-to-fn
            scc-id
            current-scc
            emitted-known
            emitted-gp
            emitted-xmm))))))

;; Scan a multi-line assembly text string (used by non-streaming PIC and tests).
(define (mir-ipra-scan-text!
  [acc : (&mut acc MirIpraClobberAcc)]
  [src : (& str)]
  [has-tail-indirect? : bool]
  [backend-state : be_state.CompilerBackendState]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id-ptr : (MutPtr i64)]
  [current-scc : i64]
  [known-ptr : (MutPtr bool)]
  [gp-ptr : (MutPtr i64)]
  [xmm-ptr : (MutPtr i64)]) : unit
  (let
    [n : i64 (string.string-length src)]
    [data : (Ptr u8)
      (unsafe
        (string-data src))]
    [i : i64 0]
    (while (and (< i n) (not acc.fail-closed?))
      (let
        [nl : i64
          (be_operand.compiler-backend-peephole-scan-byte-range data i n 10)]
        (mir-ipra-scan-line-raw!
          acc
          data
          i
          nl
          has-tail-indirect?
          backend-state
          sym-to-fn
          scc-id-ptr
          current-scc
          known-ptr
          gp-ptr
          xmm-ptr)
        (set! i (+ nl 1))))))

(define (mir-ipra-scan-text-standalone
  [src : (& str)]
  [has-tail-indirect? : bool]
  [backend-state : be_state.CompilerBackendState]) : MirIpraClobberAcc
  (let
    [acc : MirIpraClobberAcc (MirIpraClobberAcc 0 0 false)]
    [empty-syms : backend_string_i64_map.Map
      (backend_string_i64_map.with-capacity 4)]
    [empty-i64 : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [empty-bool : (__tl_dyn-array bool) (__tl_make-array bool 0)]
    (mir-ipra-scan-text!
      (&mut acc)
      src
      has-tail-indirect?
      backend-state
      (& empty-syms)
      (unsafe
        (__tl_array-data empty-i64))
      -1
      (unsafe
        (__tl_array-data empty-bool))
      (unsafe
        (__tl_array-data empty-i64))
      (unsafe
        (__tl_array-data empty-i64)))
    acc))

;; Allocate one per-emission streaming fold context in the current arena
;; (`ipra-arena`) and return its opaque handle (`i64`) for `CompilerBackendStreamState`.
(define (mir-ipra-stream-fold-ctx-new
  [scc-needs-scan : (MutPtr bool)]
  [scc-gp : (MutPtr i64)]
  [scc-xmm : (MutPtr i64)]
  [scc-fail : (MutPtr bool)]
  [fn-seen : (MutPtr bool)]
  [has-tail-indirect : (MutPtr bool)]
  [sym-to-fn-ptr : (MutPtr backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [emitted-known : (MutPtr bool)]
  [emitted-gp : (MutPtr i64)]
  [emitted-xmm : (MutPtr i64)]
  [fn-count : i64]
  [scc-count : i64]) : i64
  (let
    [cell : (__tl_dyn-array MirIpraStreamFoldCtx)
      (__tl_make-array
        (MirIpraStreamFoldCtx
          0
          0
          scc-needs-scan
          scc-gp
          scc-xmm
          scc-fail
          fn-seen
          has-tail-indirect
          sym-to-fn-ptr
          scc-id
          emitted-known
          emitted-gp
          emitted-xmm
          fn-count
          scc-count))]
    (cast
      (unsafe
        (ptr->int
          (ptr-cast (__tl_array-data cell) : (Ptr MirIpraStreamFoldCtx))))
      : i64)))

(define (mir-ipra-stream-fold-ctx-set-batch!
  [ctx-addr : i64]
  [batch-s-lo : i64]
  [batch-s-hi : i64]) : unit
  (when
    (!= ctx-addr 0)
    (let
      [ctx : (MutPtr MirIpraStreamFoldCtx)
        (unsafe
          (int->ptr (cast ctx-addr : u64) : (MutPtr MirIpraStreamFoldCtx)))]
      (unsafe
        (set! (deref ctx).batch-s-lo batch-s-lo)
        (set! (deref ctx).batch-s-hi batch-s-hi)))))

;; Direct typed-MIR summary entrypoint: Slice 3's typed `MirFunction`s feed
;; their exact clobber masks straight into the active IPRA batch state with
;; zero peephole records or assembly text.
(define (mir-ipra-record-function-summary!
  [ctx-addr : i64]
  [fidx : i64]
  [gp-mask : i64]
  [xmm-mask : i64]
  [fail-closed? : bool]) : unit
  (when
    (!= ctx-addr 0)
    (let
      [ctx : (Ptr MirIpraStreamFoldCtx)
        (unsafe
          (int->ptr (cast ctx-addr : u64) : (Ptr MirIpraStreamFoldCtx)))]
      [fn-count : i64
        (unsafe
          (deref ctx).fn-count)]
      (when
        (and (>= fidx 0) (< fidx fn-count))
        (let
          [s : i64
            (unsafe
              (ptr-read (ptr-offset (deref ctx).scc-id fidx)))]
          [lo : i64
            (unsafe
              (deref ctx).batch-s-lo)]
          [hi : i64
            (unsafe
              (deref ctx).batch-s-hi)]
          (when
            (and
              (>= s lo)
              (< s hi)
              (unsafe
                (ptr-read (ptr-offset (deref ctx).scc-needs-scan s))))
            (unsafe
              (ptr-write! (ptr-offset (deref ctx).fn-seen fidx) true)
              (let
                [old-gp : i64 (ptr-read (ptr-offset (deref ctx).scc-gp s))]
                [old-xmm : i64 (ptr-read (ptr-offset (deref ctx).scc-xmm s))]
                (ptr-write!
                  (ptr-offset (deref ctx).scc-gp s)
                  (bit-or old-gp gp-mask))
                (ptr-write!
                  (ptr-offset (deref ctx).scc-xmm s)
                  (bit-or old-xmm xmm-mask)))
              (when
                fail-closed?
                (ptr-write! (ptr-offset (deref ctx).scc-fail s) true)))))))))

;; Fold one live `CompilerBackendPeepholeLineRecord` belonging to an active SCC.
;; Returns true to continue scanning this function, or false if an outline
;; section label terminated the function body.
(define (mir-ipra-fold-one-live-record!
  [acc : (&mut acc MirIpraClobberAcc)]
  [rec : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [has-tail-indirect? : bool]
  [backend-state : be_state.CompilerBackendState]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [current-scc : i64]
  [emitted-known : (MutPtr bool)]
  [emitted-gp : (MutPtr i64)]
  [emitted-xmm : (MutPtr i64)]) : bool
  (let
    [tokens : i64
      (unsafe
        (deref rec).tokens)]
    [span : i64
      (unsafe
        (deref rec).span)]
    [start : i64
      (bit-and span be_peephole.compiler-backend-peephole-record-span-mask)]
    [end : i64
      (bit-and
        (shr span be_peephole.compiler-backend-peephole-record-span-shift)
        be_peephole.compiler-backend-peephole-record-span-mask)]
    (if (= tokens 0)
      ;; Synthesized/rewritten record (e.g. stack probe, zero-coalesce, RMW fold,
      ;; tail-merge, or abort-thunk call): may contain multiple `\n`-delimited lines.
      (let
        [data : (Ptr u8)
          (unsafe
            (string-data (deref rec).src))]
        [pos : i64 start]
        (while (and (< pos end) (not acc.fail-closed?))
          (let
            [nl : i64
              (be_operand.compiler-backend-peephole-scan-byte-range
                data
                pos
                end
                10)]
            (when
              (and (< pos nl) (mir-ipra-is-outline-label? data pos nl))
              (return false))
            (mir-ipra-scan-line-raw!
              acc
              data
              pos
              nl
              has-tail-indirect?
              backend-state
              sym-to-fn
              scc-id
              current-scc
              emitted-known
              emitted-gp
              emitted-xmm)
            (set! pos (+ nl 1))))
        true)
      ;; Pre-decoded peephole record (`tokens` carries valid `meta`, `cand`, `indent`, `mlen`).
      (let
        [meta : i64
          (unsafe
            (deref rec).meta)]
        [kind : i64
          (bit-and meta be_peephole.compiler-backend-peephole-record-kind-mask)]
        (cond
          ;; Skip (blank / `#` comment / `.` directive): zero register writes.
          [(= kind be_peephole.compiler-backend-sweep-line-kind-skip) true]
          ;; Label: only unindented `_tl_outline_` / `_tl_stdlib_outline_` ends the function.
          [(= kind be_peephole.compiler-backend-sweep-line-kind-label)
            (let
              [data : (Ptr u8)
                (unsafe
                  (string-data (deref rec).src))]
              (not
                (and
                  (< start end)
                  (= (mir-ipra-byte data start) 95)
                  (mir-ipra-is-outline-label? data start end))))]
          [else
            ;; Instruction record: O(1) fast paths on pre-decoded `cand`, `flags`, `tokens`.
            ;; 1. Verified `movq SRC, N(%rsp)` stack store -> 0 register writes.
            (when
              (!=
                (unsafe
                  (deref rec).cand)
                be_peephole.compiler-backend-sweep-no-candidate)
              (return true))
            (let
              [flags : i64
                (bit-and
                  (shr
                    meta
                    be_peephole.compiler-backend-peephole-record-flags-shift)
                  be_peephole.compiler-backend-peephole-record-flags-mask)]
              ;; 2. `pushq`/`leave`/`ret` -> 0 register writes.
              (when
                (!=
                  (bit-and
                    flags
                    (bit-or
                      be_peephole.compiler-backend-sweep-line-flag-push
                      (bit-or
                        be_peephole.compiler-backend-sweep-line-flag-leave
                        be_peephole.compiler-backend-sweep-line-flag-ret)))
                  0)
                (return true))
              ;; 3. `movq %rsp, %rbp` -> writes `%rbp` (bit 5 = 32).
              (when
                (!=
                  (bit-and
                    flags
                    be_peephole.compiler-backend-sweep-line-flag-win64-rbp-set)
                  0)
                (set! acc.gp (bit-or acc.gp 32))
                (return true))
              ;; 4. `subq/addq $N, %rsp` -> writes `%rsp` (bit 4 = 16).
              (when
                (!=
                  (bit-and
                    flags
                    be_peephole.compiler-backend-sweep-line-flag-tracked-rsp-write)
                  0)
                (set! acc.gp (bit-or acc.gp 16))
                (return true)))
            (let
              [data : (Ptr u8)
                (unsafe
                  (string-data (deref rec).src))]
              [e : i64 end]
              (while (and
                (> e start)
                (let
                  [b : i64 (mir-ipra-byte data (- e 1))]
                  (or (= b 32) (= b 9) (= b 13))))
                (-= e 1))
              (when (<= e start) (return true))
              ;; 5. Fast branch check (`    j*`): local `.L` (non-tail) or digit -> 0 writes.
              (when
                (!=
                  (bit-and
                    tokens
                    be_peephole.compiler-backend-peephole-token-branch)
                  0)
                (let
                  [indent : i64 (bit-and tokens 255)]
                  [mlen : i64 (bit-and (shr tokens 8) 255)]
                  (when
                    (> indent 0)
                    (let
                      [os : i64 (+ (+ start (- indent 1)) (+ mlen 1))]
                      (while (and
                        (< os e)
                        (let
                          [b : i64 (mir-ipra-byte data os)]
                          (or (= b 32) (= b 9))))
                        (+= os 1))
                      (when (mir-ipra-local-target? data os e) (return true))))))
              ;; 6. Fast call check (`    call `): dispatch directly to call handler.
              (when
                (!=
                  (bit-and
                    tokens
                    be_peephole.compiler-backend-peephole-token-call)
                  0)
                (unless
                  (be_peephole.compiler-backend-peephole-line-noreturn-abort?
                    data
                    start
                    e)
                  (let
                    [os : i64 (+ start 9)]
                    (while (and
                      (< os e)
                      (let
                        [b : i64 (mir-ipra-byte data os)]
                        (or (= b 32) (= b 9))))
                      (+= os 1))
                    (if (or (>= os e) (= (mir-ipra-byte data os) 42))
                      (set! acc.fail-closed? true)
                      (mir-ipra-scan-call-target-raw!
                        acc
                        data
                        os
                        e
                        backend-state
                        sym-to-fn
                        scc-id
                        current-scc
                        emitted-known
                        emitted-gp
                        emitted-xmm))))
                (return true))
              ;; 7. General pre-decoded instruction: use cached `(indent, mlen)` directly.
              (let
                [indent : i64 (bit-and tokens 255)]
                [ms : i64
                  (if (> indent 0)
                    (+ start (- indent 1))
                    (let
                      [p : i64 start]
                      (while (and
                        (< p e)
                        (let
                          [b : i64 (mir-ipra-byte data p)]
                          (or (= b 32) (= b 9))))
                        (+= p 1))
                      p))]
                [me : i64
                  (if (> indent 0)
                    (+ ms (bit-and (shr tokens 8) 255))
                    (let
                      [p : i64 ms]
                      (while (and
                        (< p e)
                        (let
                          [b : i64 (mir-ipra-byte data p)]
                          (and (!= b 32) (!= b 9))))
                        (+= p 1))
                      p))]
                (when
                  (< ms e)
                  (mir-ipra-fold-decoded-instr!
                    acc
                    data
                    start
                    ms
                    me
                    e
                    has-tail-indirect?
                    backend-state
                    sym-to-fn
                    scc-id
                    current-scc
                    emitted-known
                    emitted-gp
                    emitted-xmm)))
              true)])))))

;; Try to open a `.globl <sym>` boundary record at `rec`.
;; Returns `>= 0` (the function index `fidx` if this function belongs to an active
;; SCC in `[batch-s-lo, batch-s-hi)` that needs scanning), `-1` if this is a
;; non-target `.globl` (resets active SCC), `-2` if this is NOT a `.globl ` line
;; (e.g. `.ifdef .L_tl_abort_table`, does not reset active SCC), or `-3` if `;`
;; appeared on a `.globl ` line (marks previous SCC failed and resets).
(define (mir-ipra-check-globl-boundary
  [rec : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [sym-to-fn : (& backend_string_i64_map.Map)]
  [scc-id : (MutPtr i64)]
  [batch-s-lo : i64]
  [batch-s-hi : i64]
  [scc-needs-scan : (MutPtr bool)]) : i64
  (let
    [span : i64
      (unsafe
        (deref rec).span)]
    [start : i64
      (bit-and span be_peephole.compiler-backend-peephole-record-span-mask)]
    [end : i64
      (bit-and
        (shr span be_peephole.compiler-backend-peephole-record-span-shift)
        be_peephole.compiler-backend-peephole-record-span-mask)]
    [data : (Ptr u8)
      (unsafe
        (string-data (deref rec).src))]
    [e : i64 end]
    (while (and
      (> e start)
      (let
        [b : i64 (mir-ipra-byte data (- e 1))]
        (or (= b 32) (= b 9) (= b 13))))
      (-= e 1))
    (let
      [ms : i64 start]
      (while (and
        (< ms e)
        (let
          [b : i64 (mir-ipra-byte data ms)]
          (or (= b 32) (= b 9))))
        (+= ms 1))
      (if (not (mir-ipra-is-globl-prefix? data ms e))
        -2
        (if (<
          (be_operand.compiler-backend-peephole-scan-byte-range data start e 59)
          e)
          -3
          (let
            [sym-s : i64 (+ ms 7)]
            (while (and
              (< sym-s e)
              (let
                [b : i64 (mir-ipra-byte data sym-s)]
                (or (= b 32) (= b 9))))
              (+= sym-s 1))
            (if (>= sym-s e)
              -1
              (let
                [sym : String
                  (unsafe
                    (string-from-bytes (ptr-offset data sym-s) (- e sym-s)))]
                (match (backend_string_i64_map.get-borrowed sym-to-fn (& sym))
                  [(LookupFound fidx)
                    (let
                      [s : i64
                        (unsafe
                          (ptr-read (ptr-offset scc-id fidx)))]
                      (if (and
                        (>= s batch-s-lo)
                        (< s batch-s-hi)
                        (unsafe
                          (ptr-read (ptr-offset scc-needs-scan s))))
                        fidx
                        -1))]
                  [(LookupMissing) -1])))))))))

;; Fold all live peephole records for the active IPRA wave-batch directly from
;; raw `(lines, live, len, bounds, bound-len)` pointers inside the stream flush
;; hook (zero post-render text rescanning, zero allocations, zero shared-views).
(define (mir-ipra-fold-live-records-raw!
  [ctx-addr : i64]
  [lines-ptr : (MutPtr be_state.CompilerBackendPeepholeLineRecord)]
  [live-ptr : (MutPtr i64)]
  [rec-len : i64]
  [bounds-ptr : (MutPtr i64)]
  [bound-len : i64]
  [backend-state : be_state.CompilerBackendState]) : unit
  (when (or (= ctx-addr 0) (<= rec-len 0)) (return unit))
  (let
    [ctx : (Ptr MirIpraStreamFoldCtx)
      (unsafe
        (int->ptr (cast ctx-addr : u64) : (Ptr MirIpraStreamFoldCtx)))]
    [batch-s-lo : i64
      (unsafe
        (deref ctx).batch-s-lo)]
    [batch-s-hi : i64
      (unsafe
        (deref ctx).batch-s-hi)]
    [scc-needs-scan : (MutPtr bool)
      (unsafe
        (deref ctx).scc-needs-scan)]
    [scc-gp : (MutPtr i64)
      (unsafe
        (deref ctx).scc-gp)]
    [scc-xmm : (MutPtr i64)
      (unsafe
        (deref ctx).scc-xmm)]
    [scc-fail : (MutPtr bool)
      (unsafe
        (deref ctx).scc-fail)]
    [fn-seen : (MutPtr bool)
      (unsafe
        (deref ctx).fn-seen)]
    [has-tail-indirect : (MutPtr bool)
      (unsafe
        (deref ctx).has-tail-indirect)]
    [sym-to-fn-ptr : (MutPtr backend_string_i64_map.Map)
      (unsafe
        (deref ctx).sym-to-fn)]
    [scc-id : (MutPtr i64)
      (unsafe
        (deref ctx).scc-id)]
    [emitted-known : (MutPtr bool)
      (unsafe
        (deref ctx).emitted-known)]
    [emitted-gp : (MutPtr i64)
      (unsafe
        (deref ctx).emitted-gp)]
    [emitted-xmm : (MutPtr i64)
      (unsafe
        (deref ctx).emitted-xmm)]
    [sym-to-fn : backend_string_i64_map.Map
      (unsafe
        (ptr-read sym-to-fn-ptr))]
    [cur-scc : i64 -1]
    [cur-has-tail? : bool false]
    [acc : MirIpraClobberAcc (MirIpraClobberAcc 0 0 false)]
    (if (> bound-len 0)
      ;; Fast indexed boundary walk: jump directly from `.globl` to `.globl`,
      ;; skipping non-target functions in O(1) without touching their records.
      (for [bi (iterator.range 0 bound-len)]
        (let
          [bidx : i64
            (unsafe
              (ptr-read (ptr-offset bounds-ptr bi)))]
          [next-bidx : i64
            (if (< (+ bi 1) bound-len)
              (unsafe
                (ptr-read (ptr-offset bounds-ptr (+ bi 1))))
              rec-len)]
          (when
            (and
              (>= bidx 0)
              (< bidx rec-len)
              (=
                (unsafe
                  (ptr-read (ptr-offset live-ptr bidx)))
                1))
            (let
              [fidx : i64
                (mir-ipra-check-globl-boundary
                  (unsafe
                    (ptr-offset lines-ptr bidx))
                  (& sym-to-fn)
                  scc-id
                  batch-s-lo
                  batch-s-hi
                  scc-needs-scan)]
              (cond
                [(>= fidx 0)
                  (when
                    (>= cur-scc 0)
                    (unsafe
                      (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                      (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                      (ptr-write!
                        (ptr-offset scc-fail cur-scc)
                        acc.fail-closed?)))
                  (let
                    [s : i64
                      (unsafe
                        (ptr-read (ptr-offset scc-id fidx)))]
                    (unsafe
                      (ptr-write! (ptr-offset fn-seen fidx) true))
                    (set! cur-scc s)
                    (set!
                      cur-has-tail?
                      (unsafe
                        (ptr-read (ptr-offset has-tail-indirect fidx))))
                    (set!
                      acc.gp
                      (unsafe
                        (ptr-read (ptr-offset scc-gp s))))
                    (set!
                      acc.xmm
                      (unsafe
                        (ptr-read (ptr-offset scc-xmm s))))
                    (set!
                      acc.fail-closed?
                      (unsafe
                        (ptr-read (ptr-offset scc-fail s)))))]
                [(= fidx -1)
                  (when
                    (>= cur-scc 0)
                    (unsafe
                      (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                      (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                      (ptr-write!
                        (ptr-offset scc-fail cur-scc)
                        acc.fail-closed?))
                    (set! cur-scc -1))]
                [(= fidx -3)
                  (when
                    (>= cur-scc 0)
                    (unsafe
                      (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                      (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                      (ptr-write! (ptr-offset scc-fail cur-scc) true))
                    (set! cur-scc -1))]
                [else unit])))
          (when
            (and (>= cur-scc 0) (not acc.fail-closed?))
            (let
              [hi : i64
                (if (< next-bidx rec-len)
                  next-bidx
                  rec-len)]
              (for [i (iterator.range (+ bidx 1) hi)]
                (when
                  (=
                    (unsafe
                      (ptr-read (ptr-offset live-ptr i)))
                    1)
                  (unless
                    (mir-ipra-fold-one-live-record!
                      (&mut acc)
                      (unsafe
                        (ptr-offset lines-ptr i))
                      cur-has-tail?
                      backend-state
                      (& sym-to-fn)
                      scc-id
                      cur-scc
                      emitted-known
                      emitted-gp
                      emitted-xmm)
                    (unsafe
                      (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                      (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                      (ptr-write!
                        (ptr-offset scc-fail cur-scc)
                        acc.fail-closed?))
                    (set! cur-scc -1)
                    (break))
                  (when acc.fail-closed? (break))))))))
      ;; Fallback linear record walk when `sweep-boundaries` was not indexed
      ;; (e.g., synthetic unit tests building a raw line vector).
      (for [i (iterator.range 0 rec-len)]
        (when
          (=
            (unsafe
              (ptr-read (ptr-offset live-ptr i)))
            1)
          (let
            [rec : (MutPtr be_state.CompilerBackendPeepholeLineRecord)
              (unsafe
                (ptr-offset lines-ptr i))]
            [fidx : i64
              (mir-ipra-check-globl-boundary
                rec
                (& sym-to-fn)
                scc-id
                batch-s-lo
                batch-s-hi
                scc-needs-scan)]
            (cond
              [(>= fidx 0)
                (when
                  (>= cur-scc 0)
                  (unsafe
                    (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                    (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                    (ptr-write! (ptr-offset scc-fail cur-scc) acc.fail-closed?)))
                (let
                  [s : i64
                    (unsafe
                      (ptr-read (ptr-offset scc-id fidx)))]
                  (unsafe
                    (ptr-write! (ptr-offset fn-seen fidx) true))
                  (set! cur-scc s)
                  (set!
                    cur-has-tail?
                    (unsafe
                      (ptr-read (ptr-offset has-tail-indirect fidx))))
                  (set!
                    acc.gp
                    (unsafe
                      (ptr-read (ptr-offset scc-gp s))))
                  (set!
                    acc.xmm
                    (unsafe
                      (ptr-read (ptr-offset scc-xmm s))))
                  (set!
                    acc.fail-closed?
                    (unsafe
                      (ptr-read (ptr-offset scc-fail s)))))]
              [(= fidx -1)
                (when
                  (>= cur-scc 0)
                  (unsafe
                    (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                    (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                    (ptr-write! (ptr-offset scc-fail cur-scc) acc.fail-closed?))
                  (set! cur-scc -1))]
              [(= fidx -3)
                (when
                  (>= cur-scc 0)
                  (unsafe
                    (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                    (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                    (ptr-write! (ptr-offset scc-fail cur-scc) true))
                  (set! cur-scc -1))]
              [(and (>= cur-scc 0) (not acc.fail-closed?))
                (unless
                  (mir-ipra-fold-one-live-record!
                    (&mut acc)
                    rec
                    cur-has-tail?
                    backend-state
                    (& sym-to-fn)
                    scc-id
                    cur-scc
                    emitted-known
                    emitted-gp
                    emitted-xmm)
                  (unsafe
                    (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
                    (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
                    (ptr-write! (ptr-offset scc-fail cur-scc) acc.fail-closed?))
                  (set! cur-scc -1))]
              [else unit])))))
    (when
      (>= cur-scc 0)
      (unsafe
        (ptr-write! (ptr-offset scc-gp cur-scc) acc.gp)
        (ptr-write! (ptr-offset scc-xmm cur-scc) acc.xmm)
        (ptr-write! (ptr-offset scc-fail cur-scc) acc.fail-closed?)))))

;; Safe borrowed wrapper around `mir-ipra-fold-live-records-raw!` for direct
;; `(& CompilerBackendPeepholeLineVec)` callers and unit tests.
(define (mir-ipra-fold-live-records!
  [ctx-addr : i64]
  [records : (& records be_state.CompilerBackendPeepholeLineVec)]
  [backend-state : be_state.CompilerBackendState]) : unit
  (mir-ipra-fold-live-records-raw!
    ctx-addr
    (unsafe
      (__tl_array-data records.lines))
    (unsafe
      (__tl_array-data records.live))
    records.len
    (unsafe
      (__tl_array-data records.sweep-boundaries))
    records.sweep-boundary-len
    backend-state))