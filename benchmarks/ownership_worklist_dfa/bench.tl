;# benchmarks/ownership_worklist_dfa/bench.tl - CFG ownership-loan worklist DFA.
;#
;# Equivalent to benchmarks/ownership_worklist_dfa/baseline.c. Builds a
;# deterministic structured CFG with 18 ownership/borrow IR opcodes and runs an
;# iterative monotone worklist dataflow solver across coupled rounds.
;# Naturally exercises:
;#   1. Outside-edge header-phi loops (branch-initialized cursor/accumulator
;#      feeding predecessor meet, forward/reverse instruction transfer, and
;#      worklist/verification loops).
;#   2. High-rate <64 B zeroed scratch arena allocations via `in-arena` +
;#      `arena.phase` / `arena.rewind-safe!` for per-block loan bucket and
;#      def-use trace tables.
;#   3. 5-arm opcode tag classification chains `(or (= op c0) ... (= op c4))`.
;#   4. 18 disjoint match-arm stack scratch temporaries (64-256 B) passed by
;#      mutable reference to 9-parameter transfer helpers.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as i64vec)
(import (vector.vector u32 core) as u32vec)
(import (vector.vector u64 core) as u64vec)
(import (vector.vector u8 core) as u8vec)

(define dfa-hash-basis : u64
  0xcbf29ce484222325)
(define dfa-hash-prime : u64
  1099511628211)
(define dfa-insts-per-block : i64
  12)
(define dfa-max-preds : i64
  4)
(define dfa-phase-batch : i64
  32)

(defstruct DfaBlockState
  (live u64)
  (moved u64)
  (loans u64)
  (mut-loans u64)
  (conflicts i64)
  (events i64))

(defstruct Scratch64
  (words (Array u64 8)))

(defstruct Scratch128
  (words (Array u64 16)))

(defstruct Scratch192
  (words (Array u64 24)))

(defstruct Scratch256
  (words (Array u64 32)))

(define (dfa-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) dfa-hash-prime))

(define (dfa-min-i64 [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (dfa-bit [idx : i64]) : u64
  (shl (cast 1 : u64) (cast (bit-and idx 63) : u64)))

(define (dfa-zero-i64-vec [n : i64]) : i64vec.Vec
  (let
    [v : i64vec.Vec (i64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (dfa-zero-u64-vec [n : i64]) : u64vec.Vec
  (let
    [v : u64vec.Vec (u64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (dfa-zero-u32-vec [n : i64]) : u32vec.Vec
  (let
    [v : u32vec.Vec (u32vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u32vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (dfa-zero-u8-vec [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

;; Four 5-arm opcode tag classification chains (5 < opt-bit-test-min-links = 6).
(define (dfa-op-writes-place? [op : i64]) : bool
  (or (= op 0) (= op 6) (= op 7) (= op 9) (= op 14)))

(define (dfa-op-creates-loan? [op : i64]) : bool
  (or (= op 2) (= op 3) (= op 4) (= op 12) (= op 13)))

(define (dfa-op-kills-loan? [op : i64]) : bool
  (or (= op 0) (= op 5) (= op 8) (= op 11) (= op 16)))

(define (dfa-op-cfg-barrier? [op : i64]) : bool
  (or (= op 1) (= op 4) (= op 10) (= op 14) (= op 17)))

;; 9-parameter transfer helpers taking disjoint arm-local 64-256 B scratch
;; frames by mutable reference alongside 7 scalar operands.
(define (dfa-apply-transfer-64!
  [blk : i64]
  [inst-idx : i64]
  [op : i64]
  [dst : i64]
  [src-a : i64]
  [src-b : i64]
  [loan : i64]
  [sc : (&mut sc Scratch64)]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [dbit : u64 (dfa-bit dst)]
    [abit : u64 (dfa-bit src-a)]
    [bbit : u64 (dfa-bit src-b)]
    [lbit : u64 (dfa-bit loan)]
    [i : i64 0]
    [fold : u64 (bit-xor (cast blk : u64) (cast inst-idx : u64))]
    (while (< i 8)
      (let
        [w : u64 (array-ref sc.words i)]
        [mix : u64 (bit-xor w (shl (cast (+ op i) : u64) 3))]
        (set! (array-ref sc.words i) (+ mix dbit))
        (set! fold (bit-xor fold (array-ref sc.words i))))
      (set! i (+ i 1)))
    (set! st.live (bit-or st.live (bit-or dbit (bit-or abit bbit))))
    (when (= (bit-and op 3) 0) (set! st.moved (bit-or st.moved abit)))
    (when
      (!= (bit-and st.mut-loans (bit-or abit lbit)) 0)
      (set! st.conflicts (+ st.conflicts 1)))
    (set! st.events (+ st.events 1))
    fold))

(define (dfa-apply-transfer-128!
  [blk : i64]
  [inst-idx : i64]
  [op : i64]
  [dst : i64]
  [src-a : i64]
  [src-b : i64]
  [loan : i64]
  [sc : (&mut sc Scratch128)]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [dbit : u64 (dfa-bit dst)]
    [abit : u64 (dfa-bit src-a)]
    [bbit : u64 (dfa-bit src-b)]
    [lbit : u64 (dfa-bit loan)]
    [i : i64 0]
    [fold : u64 (cast (+ blk inst-idx) : u64)]
    (while (< i 16)
      (let
        [w : u64 (array-ref sc.words i)]
        [tag : u64 (bit-xor (cast (+ op (* i 5)) : u64) lbit)]
        (set! (array-ref sc.words i) (bit-or w tag))
        (set! fold (+ fold (bit-and (array-ref sc.words i) 0xffffffff))))
      (set! i (+ i 1)))
    (set! st.live (bit-or st.live (bit-or dbit abit)))
    (set! st.loans (bit-or st.loans lbit))
    (when (= (bit-and op 1) 1) (set! st.mut-loans (bit-or st.mut-loans lbit)))
    (when
      (!= (bit-and st.moved (bit-or abit bbit)) 0)
      (set! st.conflicts (+ st.conflicts 1)))
    (set! st.events (+ st.events 2))
    fold))

(define (dfa-apply-transfer-192!
  [blk : i64]
  [inst-idx : i64]
  [op : i64]
  [dst : i64]
  [src-a : i64]
  [src-b : i64]
  [loan : i64]
  [sc : (&mut sc Scratch192)]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [dbit : u64 (dfa-bit dst)]
    [abit : u64 (dfa-bit src-a)]
    [bbit : u64 (dfa-bit src-b)]
    [lbit : u64 (dfa-bit loan)]
    [i : i64 0]
    [fold : u64 (bit-xor (cast (+ blk inst-idx) : u64) lbit)]
    (while (< i 24)
      (let
        [prev : u64 (array-ref sc.words i)]
        [next : u64 (bit-xor prev (bit-or abit (cast (+ op i) : u64)))]
        (set! (array-ref sc.words i) next)
        (set! fold (bit-xor fold (shr next 1))))
      (set! i (+ i 1)))
    (set! st.live (bit-or st.live (bit-or dbit (bit-or abit bbit))))
    (set! st.loans (bit-or st.loans lbit))
    (when
      (or (= op 13) (= op 3))
      (set! st.mut-loans (bit-or st.mut-loans lbit)))
    (when (!= (bit-and st.loans dbit) 0) (set! st.conflicts (+ st.conflicts 1)))
    (set! st.events (+ st.events 3))
    fold))

(define (dfa-apply-transfer-256!
  [blk : i64]
  [inst-idx : i64]
  [op : i64]
  [dst : i64]
  [src-a : i64]
  [src-b : i64]
  [loan : i64]
  [sc : (&mut sc Scratch256)]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [dbit : u64 (dfa-bit dst)]
    [abit : u64 (dfa-bit src-a)]
    [bbit : u64 (dfa-bit src-b)]
    [lbit : u64 (dfa-bit loan)]
    [i : i64 0]
    [fold : u64 (cast (+ (* blk 7) inst-idx) : u64)]
    (while (< i 32)
      (let
        [slot : u64 (array-ref sc.words i)]
        [val : u64 (bit-xor slot (cast (+ (* i 3) op) : u64))]
        (set! (array-ref sc.words i) val)
        (set! fold (+ fold (bit-and val 0xffff))))
      (set! i (+ i 1)))
    (set! st.live (bit-or st.live (bit-or dbit (bit-or abit bbit))))
    (when (or (= op 14) (= op 4)) (set! st.loans (bit-or st.loans lbit)))
    (when
      (!= (bit-and st.mut-loans (bit-or dbit abit)) 0)
      (set! st.conflicts (+ st.conflicts 1)))
    (set! st.events (+ st.events 4))
    fold))

;; 18-arm opcode dispatcher with disjoint 64-256 B arm-local scratch structs
;; passed by mutable reference to the 9-param transfer helpers.
(define (dfa-dispatch-inst
  [blk : i64]
  [inst-idx : i64]
  [op : i64]
  [dst : i64]
  [src-a : i64]
  [src-b : i64]
  [loan : i64]
  [flags : u32]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [f64 : u64 (cast flags : u64)]
    [extra : u64 0]
    (when
      (dfa-op-writes-place? op)
      (set! extra (bit-xor extra (dfa-bit dst)))
      (set! st.events (+ st.events 1)))
    (when
      (dfa-op-creates-loan? op)
      (set! extra (bit-xor extra (dfa-bit loan)))
      (set! st.loans (bit-or st.loans (dfa-bit loan))))
    (when
      (dfa-op-kills-loan? op)
      (when
        (!= (bit-and st.mut-loans (dfa-bit dst)) 0)
        (set! st.conflicts (+ st.conflicts 1)))
      (set! extra (bit-xor extra (shl f64 1))))
    (when
      (dfa-op-cfg-barrier? op)
      (set! extra (+ extra (cast (+ blk op) : u64))))
    (let
      [res : u64
        (match op
          [0
            (let
              [sc : Scratch64 (Scratch64 (make-array u64 8))]
              (set! (array-ref sc.words 0) (bit-or st.live f64))
              (set! (array-ref sc.words 3) (dfa-bit src-a))
              (dfa-apply-transfer-64!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [1
            (let
              [sc : Scratch64 (Scratch64 (make-array u64 8))]
              (set! (array-ref sc.words 1) (bit-xor st.moved f64))
              (set! (array-ref sc.words 5) (dfa-bit dst))
              (dfa-apply-transfer-64!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [2
            (let
              [sc : Scratch128 (Scratch128 (make-array u64 16))]
              (set! (array-ref sc.words 0) st.loans)
              (set! (array-ref sc.words 7) (dfa-bit loan))
              (dfa-apply-transfer-128!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [3
            (let
              [sc : Scratch128 (Scratch128 (make-array u64 16))]
              (set! (array-ref sc.words 2) st.mut-loans)
              (set! (array-ref sc.words 9) (bit-or (dfa-bit loan) f64))
              (dfa-apply-transfer-128!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [4
            (let
              [sc : Scratch256 (Scratch256 (make-array u64 32))]
              (set! (array-ref sc.words 0) st.loans)
              (set! (array-ref sc.words 15) (dfa-bit src-a))
              (set! (array-ref sc.words 31) (dfa-bit loan))
              (dfa-apply-transfer-256!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [5
            (let
              [sc : Scratch64 (Scratch64 (make-array u64 8))]
              (set! (array-ref sc.words 2) (bit-or st.live (dfa-bit src-a)))
              (set! (array-ref sc.words 6) f64)
              (dfa-apply-transfer-64!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [6
            (let
              [sc : Scratch128 (Scratch128 (make-array u64 16))]
              (set! (array-ref sc.words 3) (dfa-bit dst))
              (set! (array-ref sc.words 11) (bit-xor st.loans f64))
              (dfa-apply-transfer-128!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [7
            (let
              [sc : Scratch192 (Scratch192 (make-array u64 24))]
              (set! (array-ref sc.words 1) (dfa-bit dst))
              (set! (array-ref sc.words 12) st.mut-loans)
              (set! (array-ref sc.words 23) f64)
              (dfa-apply-transfer-192!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [8
            (let
              [sc : Scratch64 (Scratch64 (make-array u64 8))]
              (set! (array-ref sc.words 4) (dfa-bit src-a))
              (set! (array-ref sc.words 7) st.moved)
              (dfa-apply-transfer-64!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [9
            (let
              [sc : Scratch128 (Scratch128 (make-array u64 16))]
              (set! (array-ref sc.words 4) (dfa-bit dst))
              (set! (array-ref sc.words 14) f64)
              (dfa-apply-transfer-128!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [10
            (let
              [sc : Scratch192 (Scratch192 (make-array u64 24))]
              (set! (array-ref sc.words 0) st.live)
              (set! (array-ref sc.words 10) st.loans)
              (set! (array-ref sc.words 20) f64)
              (dfa-apply-transfer-192!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [11
            (let
              [sc : Scratch256 (Scratch256 (make-array u64 32))]
              (set! (array-ref sc.words 2) st.loans)
              (set! (array-ref sc.words 18) st.mut-loans)
              (set! (array-ref sc.words 30) f64)
              (dfa-apply-transfer-256!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [12
            (let
              [sc : Scratch192 (Scratch192 (make-array u64 24))]
              (set! (array-ref sc.words 3) (dfa-bit src-a))
              (set! (array-ref sc.words 13) (dfa-bit src-b))
              (set! (array-ref sc.words 21) st.loans)
              (dfa-apply-transfer-192!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [13
            (let
              [sc : Scratch256 (Scratch256 (make-array u64 32))]
              (set! (array-ref sc.words 1) (dfa-bit src-a))
              (set! (array-ref sc.words 16) st.mut-loans)
              (set! (array-ref sc.words 29) (dfa-bit loan))
              (dfa-apply-transfer-256!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [14
            (let
              [sc : Scratch256 (Scratch256 (make-array u64 32))]
              (set! (array-ref sc.words 5) st.live)
              (set! (array-ref sc.words 17) st.moved)
              (set! (array-ref sc.words 28) (dfa-bit dst))
              (dfa-apply-transfer-256!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [15
            (let
              [sc : Scratch128 (Scratch128 (make-array u64 16))]
              (set! (array-ref sc.words 6) (dfa-bit src-a))
              (set! (array-ref sc.words 15) f64)
              (dfa-apply-transfer-128!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [16
            (let
              [sc : Scratch192 (Scratch192 (make-array u64 24))]
              (set! (array-ref sc.words 7) st.live)
              (set! (array-ref sc.words 19) (dfa-bit src-a))
              (dfa-apply-transfer-192!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))]
          [_
            (let
              [sc : Scratch64 (Scratch64 (make-array u64 8))]
              (set! (array-ref sc.words 0) (dfa-bit dst))
              (set! (array-ref sc.words 7) (bit-xor (dfa-bit src-a) f64))
              (dfa-apply-transfer-64!
                blk
                inst-idx
                op
                dst
                src-a
                src-b
                loan
                (&mut sc)
                st))])]
      (bit-xor res extra))))

;; Outside-edge header-phi loop #1: predecessor meet over `[p, end)` where
;; entry block vs interior block initialize the loop variables on two distinct
;; outside edges into the loop header.
(define (dfa-meet-preds
  [blk : i64]
  [pred-off : (& pred-off (Slice i64))]
  [pred-len : (& pred-len (Slice i64))]
  [pred-list : (& pred-list (Slice i64))]
  [out-live : (& out-live (Slice u64))]
  [out-moved : (& out-moved (Slice u64))]
  [out-loans : (& out-loans (Slice u64))]
  [out-mut : (& out-mut (Slice u64))]
  [entry-live : u64]
  [entry-moved : u64]
  [entry-loans : u64]
  [entry-mut : u64]) : DfaBlockState
  (let
    [p : i64 0]
    [end : i64 0]
    [live : u64 0]
    [moved : u64 0]
    [loans : u64 0]
    [mut-loans : u64 0]
    (if (= blk 0)
      (begin
        (set! p 0)
        (set! end 0)
        (set! live entry-live)
        (set! moved entry-moved)
        (set! loans entry-loans)
        (set! mut-loans entry-mut))
      (begin
        (set! p (array-ref pred-off blk))
        (set! end (+ p (array-ref pred-len blk)))
        (set! live 0)
        (set! moved 0)
        (set! loans 0)
        (set! mut-loans 0)))
    (while (< p end)
      (let
        [pb : i64 (array-ref pred-list p)]
        (set! live (bit-or live (array-ref out-live pb)))
        (set! moved (bit-or moved (array-ref out-moved pb)))
        (set! loans (bit-or loans (array-ref out-loans pb)))
        (set! mut-loans (bit-or mut-loans (array-ref out-mut pb))))
      (set! p (+ p 1)))
    (DfaBlockState live moved loans mut-loans 0 0)))

;; Per-block transfer executing inside the scratch arena.
;; Allocates two <64 B zeroed scratch arrays per block visit (`tl_alloc_zeroed`
;; <64 B) and uses outside-edge header-phi loop #2 (forward/reverse scan mode).
(define (dfa-transfer-block
  [blk : i64]
  [pass-mode : i64]
  [inst-op : (& inst-op (Slice u8))]
  [inst-dst : (& inst-dst (Slice u8))]
  [inst-src-a : (& inst-src-a (Slice u8))]
  [inst-src-b : (& inst-src-b (Slice u8))]
  [inst-loan : (& inst-loan (Slice u8))]
  [inst-flags : (& inst-flags (Slice u32))]
  [st : (&mut st DfaBlockState)]) : u64
  (let
    [nbuckets : i64 (+ 4 (bit-and blk 3))]
    [ntrace : i64 (+ 3 (bit-and (+ blk pass-mode) 3))]
    [loan-buckets : (__tl_dyn-array u32) (__tl_make-array u32 nbuckets)]
    [def-trace : (__tl_dyn-array u64) (__tl_make-array u64 ntrace)]
    [base : i64 (* blk dfa-insts-per-block)]
    [idx : i64 0]
    [step : i64 1]
    [rem : i64 dfa-insts-per-block]
    [digest : u64 (cast (+ (* blk 31) pass-mode) : u64)]
    (if (= (bit-and pass-mode 1) 0)
      (begin
        (set! idx base)
        (set! step 1))
      (begin
        (set! idx (- (+ base dfa-insts-per-block) 1))
        (set! step -1)))
    (while (> rem 0)
      (let
        [op : i64 (cast (array-ref inst-op idx) : i64)]
        [dst : i64 (cast (array-ref inst-dst idx) : i64)]
        [src-a : i64 (cast (array-ref inst-src-a idx) : i64)]
        [src-b : i64 (cast (array-ref inst-src-b idx) : i64)]
        [loan : i64 (cast (array-ref inst-loan idx) : i64)]
        [flags : u32 (array-ref inst-flags idx)]
        [b-slot : i64 (% loan nbuckets)]
        [t-slot : i64 (% dst ntrace)]
        [prev-cnt : u32 (array-ref loan-buckets b-slot)]
        [step-h : u64
          (dfa-dispatch-inst blk idx op dst src-a src-b loan flags st)]
        (set! (array-ref loan-buckets b-slot) (+ prev-cnt (cast 1 : u32)))
        (set!
          (array-ref def-trace t-slot)
          (bit-xor (array-ref def-trace t-slot) (bit-or step-h (dfa-bit dst))))
        (when
          (>= prev-cnt (cast 2 : u32))
          (set! st.conflicts (+ st.conflicts 1)))
        (set! digest (dfa-mix digest step-h)))
      (set! idx (+ idx step))
      (set! rem (- rem 1)))
    (let
      [bi : i64 0]
      (while (< bi nbuckets)
        (set! digest (dfa-mix digest (cast (array-ref loan-buckets bi) : u64)))
        (set! bi (+ bi 1))))
    (let
      [ti : i64 0]
      (while (< ti ntrace)
        (set! digest (dfa-mix digest (array-ref def-trace ti)))
        (set! ti (+ ti 1))))
    digest))

;; Build a deterministic structured CFG (diamonds, joins, inner backedges).
(define (dfa-build-cfg
  [nblocks : i64]
  [succ0 : (&mut succ0 (Slice i64))]
  [succ1 : (&mut succ1 (Slice i64))]
  [pred-off : (&mut pred-off (Slice i64))]
  [pred-len : (&mut pred-len (Slice i64))]
  [pred-list : (&mut pred-list (Slice i64))]
  [inst-op : (&mut inst-op (Slice u8))]
  [inst-dst : (&mut inst-dst (Slice u8))]
  [inst-src-a : (&mut inst-src-a (Slice u8))]
  [inst-src-b : (&mut inst-src-b (Slice u8))]
  [inst-loan : (&mut inst-loan (Slice u8))]
  [inst-flags : (&mut inst-flags (Slice u32))]) : unit
  (let
    [b : i64 0]
    (while (< b nblocks)
      (let
        [local : i64 (bit-and b 7)]
        [s0 : i64 -1]
        [s1 : i64 -1]
        (cond
          [(= b (- nblocks 1))
            (set! s0 -1)
            (set! s1 -1)]
          [(= local 0)
            (set! s0 (+ b 1))
            (set!
              s1
              (if (< (+ b 2) nblocks)
                (+ b 2)
                -1))]
          [(= local 1)
            (set!
              s0
              (if (< (+ b 2) nblocks)
                (+ b 2)
                (- nblocks 1)))
            (set! s1 -1)]
          [(= local 2)
            (set! s0 (+ b 1))
            (set! s1 -1)]
          [(= local 3)
            (set! s0 (+ b 1))
            (set!
              s1
              (if (< (+ b 3) nblocks)
                (+ b 3)
                -1))]
          [(= local 4)
            (set! s0 (+ b 1))
            (set! s1 (- b 1))]
          [(= local 5)
            (set! s0 (+ b 1))
            (set! s1 (- b 2))]
          [(= local 6)
            (set! s0 (+ b 1))
            (set!
              s1
              (if (< (+ b 2) nblocks)
                (+ b 2)
                -1))]
          [else
            (set! s0 (+ b 1))
            (set!
              s1
              (if (>= b 6)
                (- b 4)
                -1))])
        (set! (array-ref succ0 b) s0)
        (set! (array-ref succ1 b) s1)
        (set! (array-ref pred-len b) 0))
      (set! b (+ b 1)))
    ;; Count predecessors per block.
    (set! b 0)
    (while (< b nblocks)
      (let
        [s0 : i64 (array-ref succ0 b)]
        [s1 : i64 (array-ref succ1 b)]
        (when
          (>= s0 0)
          (set! (array-ref pred-len s0) (+ (array-ref pred-len s0) 1)))
        (when
          (and (>= s1 0) (!= s1 s0))
          (set! (array-ref pred-len s1) (+ (array-ref pred-len s1) 1))))
      (set! b (+ b 1)))
    ;; Prefix sums into pred-off and reset pred-len as fill cursors.
    (let
      [off : i64 0]
      (set! b 0)
      (while (< b nblocks)
        (set! (array-ref pred-off b) off)
        (set! off (+ off (array-ref pred-len b)))
        (set! (array-ref pred-len b) 0)
        (set! b (+ b 1))))
    ;; Fill predecessor adjacency list.
    (set! b 0)
    (while (< b nblocks)
      (let
        [s0 : i64 (array-ref succ0 b)]
        [s1 : i64 (array-ref succ1 b)]
        (when
          (>= s0 0)
          (let
            [pos : i64 (+ (array-ref pred-off s0) (array-ref pred-len s0))]
            (set! (array-ref pred-list pos) b)
            (set! (array-ref pred-len s0) (+ (array-ref pred-len s0) 1))))
        (when
          (and (>= s1 0) (!= s1 s0))
          (let
            [pos : i64 (+ (array-ref pred-off s1) (array-ref pred-len s1))]
            (set! (array-ref pred-list pos) b)
            (set! (array-ref pred-len s1) (+ (array-ref pred-len s1) 1)))))
      (set! b (+ b 1)))
    ;; Deterministic instruction stream.
    (let
      [state : u64 0x9e3779b97f4a7c15]
      [total : i64 (* nblocks dfa-insts-per-block)]
      [i : i64 0]
      (while (< i total)
        (set! state (+ (* state 6364136223846793005) 1442695040888963407))
        (let
          [r0 : u64 (shr state 16)]
          (set! state (+ (* state 6364136223846793005) 1442695040888963407))
          (let
            [r1 : u64 (shr state 16)]
            (set! (array-ref inst-op i) (cast (% r0 18) : u8))
            (set! (array-ref inst-dst i) (cast (bit-and (shr r0 8) 63) : u8))
            (set! (array-ref inst-src-a i) (cast (bit-and (shr r0 16) 63) : u8))
            (set! (array-ref inst-src-b i) (cast (bit-and r1 63) : u8))
            (set! (array-ref inst-loan i) (cast (bit-and (shr r1 8) 31) : u8))
            (set!
              (array-ref inst-flags i)
              (cast (bit-and (shr r1 16) 0xffff) : u32))))
        (set! i (+ i 1))))))

(define (dfa-feedback
  [nblocks : i64]
  [inst-op : (&mut inst-op (Slice u8))]
  [inst-dst : (&mut inst-dst (Slice u8))]
  [inst-src-a : (&mut inst-src-a (Slice u8))]
  [inst-loan : (&mut inst-loan (Slice u8))]
  [acc : u64]) : unit
  (let
    [total : i64 (* nblocks dfa-insts-per-block)]
    [i : i64 (cast (bit-and acc 7) : i64)]
    (while (< i total)
      (let
        [h : u64 (dfa-mix acc (cast i : u64))]
        (set! (array-ref inst-op i) (cast (% (shr h 16) 18) : u8))
        (set! (array-ref inst-dst i) (cast (bit-and (shr h 24) 63) : u8))
        (set! (array-ref inst-src-a i) (cast (bit-and (shr h 32) 63) : u8))
        (set! (array-ref inst-loan i) (cast (bit-and (shr h 40) 31) : u8)))
      (set! i (+ i 8)))))

;; Outside-edge header-phi loop #3: verify fixed-point monotonicity & subset
;; invariants and fold block summaries into the FNV-1a checksum.
(define (dfa-verify-and-hash
  [nblocks : i64]
  [round : i64]
  [pred-off : (& pred-off (Slice i64))]
  [pred-len : (& pred-len (Slice i64))]
  [pred-list : (& pred-list (Slice i64))]
  [in-live : (& in-live (Slice u64))]
  [in-loans : (& in-loans (Slice u64))]
  [out-live : (& out-live (Slice u64))]
  [out-moved : (& out-moved (Slice u64))]
  [out-loans : (& out-loans (Slice u64))]
  [out-mut : (& out-mut (Slice u64))]
  [blk-digest : (& blk-digest (Slice u64))]
  [total-pops : i64]
  [total-conflicts : i64]
  [acc : u64]) : u64
  (let
    [h : u64 acc]
    [b : i64 0]
    [limit : i64 nblocks]
    (if (= (bit-and round 1) 0)
      (begin
        (set! b 0)
        (set! h (dfa-mix h (cast total-pops : u64))))
      (begin
        (set! b 0)
        (set! h (dfa-mix h (cast (+ total-pops 1) : u64)))))
    (while (< b limit)
      (let
        [ol : u64 (array-ref out-live b)]
        [om : u64 (array-ref out-moved b)]
        [olo : u64 (array-ref out-loans b)]
        [omu : u64 (array-ref out-mut b)]
        [il : u64 (array-ref in-live b)]
        [ilo : u64 (array-ref in-loans b)]
        (when
          (!= (bit-and omu (bit-not olo)) 0)
          (io.panic "ownership_worklist_dfa: mut-loan not subset of loans"))
        (when
          (!= (bit-and il (bit-not ol)) 0)
          (io.panic "ownership_worklist_dfa: live transfer not monotone"))
        (when
          (!= (bit-and ilo (bit-not olo)) 0)
          (io.panic "ownership_worklist_dfa: loan transfer not monotone"))
        (let
          [p : i64 (array-ref pred-off b)]
          [pe : i64 (+ p (array-ref pred-len b))]
          (while (< p pe)
            (let
              [pb : i64 (array-ref pred-list p)]
              (when
                (!= (bit-and (array-ref out-live pb) (bit-not il)) 0)
                (io.panic
                  "ownership_worklist_dfa: live meet fixed-point violated"))
              (when
                (!= (bit-and (array-ref out-loans pb) (bit-not ilo)) 0)
                (io.panic
                  "ownership_worklist_dfa: loan meet fixed-point violated")))
            (set! p (+ p 1))))
        (set! h (dfa-mix h ol))
        (set! h (dfa-mix h om))
        (set! h (dfa-mix h olo))
        (set! h (dfa-mix h omu))
        (set! h (dfa-mix h (array-ref blk-digest b))))
      (set! b (+ b 1)))
    (when
      (or (< total-pops nblocks) (< total-conflicts 0))
      (io.panic
        "ownership_worklist_dfa: worklist pop/conflict invariant failed"))
    (dfa-mix h (cast total-conflicts : u64))))

(define (dfa-bench [nblocks : i64] [rounds : i64]) : u64
  (let
    [total-insts : i64 (* nblocks dfa-insts-per-block)]
    [wl-cap : i64 (* nblocks 8)]
    [succ0 : i64vec.Vec (dfa-zero-i64-vec nblocks)]
    [succ1 : i64vec.Vec (dfa-zero-i64-vec nblocks)]
    [pred-off : i64vec.Vec (dfa-zero-i64-vec nblocks)]
    [pred-len : i64vec.Vec (dfa-zero-i64-vec nblocks)]
    [pred-list : i64vec.Vec (dfa-zero-i64-vec (* nblocks dfa-max-preds))]
    [inst-op : u8vec.Vec (dfa-zero-u8-vec total-insts)]
    [inst-dst : u8vec.Vec (dfa-zero-u8-vec total-insts)]
    [inst-src-a : u8vec.Vec (dfa-zero-u8-vec total-insts)]
    [inst-src-b : u8vec.Vec (dfa-zero-u8-vec total-insts)]
    [inst-loan : u8vec.Vec (dfa-zero-u8-vec total-insts)]
    [inst-flags : u32vec.Vec (dfa-zero-u32-vec total-insts)]
    [in-live : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [in-moved : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [in-loans : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [in-mut : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [out-live : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [out-moved : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [out-loans : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [out-mut : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [blk-digest : u64vec.Vec (dfa-zero-u64-vec nblocks)]
    [wl-buf : i64vec.Vec (dfa-zero-i64-vec wl-cap)]
    [in-wl : u8vec.Vec (dfa-zero-u8-vec nblocks)]
    [scratch : arena.Arena (arena.make)]
    [acc : u64 dfa-hash-basis]
    [round : i64 0]
    (dfa-build-cfg
      nblocks
      (i64vec.view-mut (&mut succ0))
      (i64vec.view-mut (&mut succ1))
      (i64vec.view-mut (&mut pred-off))
      (i64vec.view-mut (&mut pred-len))
      (i64vec.view-mut (&mut pred-list))
      (u8vec.view-mut (&mut inst-op))
      (u8vec.view-mut (&mut inst-dst))
      (u8vec.view-mut (&mut inst-src-a))
      (u8vec.view-mut (&mut inst-src-b))
      (u8vec.view-mut (&mut inst-loan))
      (u32vec.view-mut (&mut inst-flags)))
    (while (< round rounds)
      (let
        [entry-live : u64 (bit-or (cast 1 : u64) (bit-and acc 0xff))]
        [entry-moved : u64 (bit-and (shr acc 8) 0xf)]
        [entry-loans : u64 (bit-or (cast 1 : u64) (bit-and (shr acc 16) 0x3f))]
        [entry-mut : u64 (bit-and entry-loans (shr acc 24))]
        [wl-head : i64 0]
        [wl-tail : i64 0]
        [total-pops : i64 0]
        [total-conflicts : i64 0]
        [i : i64 0]
        ;; Reset lattice states and enqueue all blocks in RPO order.
        (while (< i nblocks)
          (set! (array-ref (u64vec.view-mut (&mut in-live)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut in-moved)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut in-loans)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut in-mut)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut out-live)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut out-moved)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut out-loans)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut out-mut)) i) 0)
          (set! (array-ref (u64vec.view-mut (&mut blk-digest)) i) 0)
          (set! (array-ref (i64vec.view-mut (&mut wl-buf)) wl-tail) i)
          (set! wl-tail (+ wl-tail 1))
          (set! (array-ref (u8vec.view-mut (&mut in-wl)) i) 1)
          (set! i (+ i 1)))
        (while (< wl-head wl-tail)
          (let
            [phase : arena.ArenaPhase (arena.phase scratch)]
            [batch-limit : i64
              (dfa-min-i64 (+ wl-head dfa-phase-batch) wl-tail)]
            (in-arena
              scratch
              (while (< wl-head batch-limit)
                (let
                  [blk : i64
                    (array-ref (i64vec.view (& wl-buf)) (% wl-head wl-cap))]
                  (set! wl-head (+ wl-head 1))
                  (set! (array-ref (u8vec.view-mut (&mut in-wl)) blk) 0)
                  (set! total-pops (+ total-pops 1))
                  (let
                    [st : DfaBlockState
                      (dfa-meet-preds
                        blk
                        (i64vec.view (& pred-off))
                        (i64vec.view (& pred-len))
                        (i64vec.view (& pred-list))
                        (u64vec.view (& out-live))
                        (u64vec.view (& out-moved))
                        (u64vec.view (& out-loans))
                        (u64vec.view (& out-mut))
                        entry-live
                        entry-moved
                        entry-loans
                        entry-mut)]
                    [pass-mode : i64 (+ round total-pops)]
                    (set!
                      (array-ref (u64vec.view-mut (&mut in-live)) blk)
                      st.live)
                    (set!
                      (array-ref (u64vec.view-mut (&mut in-moved)) blk)
                      st.moved)
                    (set!
                      (array-ref (u64vec.view-mut (&mut in-loans)) blk)
                      st.loans)
                    (set!
                      (array-ref (u64vec.view-mut (&mut in-mut)) blk)
                      st.mut-loans)
                    (let
                      [digest : u64
                        (dfa-transfer-block
                          blk
                          pass-mode
                          (u8vec.view (& inst-op))
                          (u8vec.view (& inst-dst))
                          (u8vec.view (& inst-src-a))
                          (u8vec.view (& inst-src-b))
                          (u8vec.view (& inst-loan))
                          (u32vec.view (& inst-flags))
                          (&mut st))]
                      [prev-live : u64
                        (array-ref (u64vec.view (& out-live)) blk)]
                      [prev-moved : u64
                        (array-ref (u64vec.view (& out-moved)) blk)]
                      [prev-loans : u64
                        (array-ref (u64vec.view (& out-loans)) blk)]
                      [prev-mut : u64 (array-ref (u64vec.view (& out-mut)) blk)]
                      [changed : bool
                        (or
                          (!= st.live prev-live)
                          (!= st.moved prev-moved)
                          (!= st.loans prev-loans)
                          (!= st.mut-loans prev-mut))]
                      (set! total-conflicts (+ total-conflicts st.conflicts))
                      (set!
                        (array-ref (u64vec.view-mut (&mut blk-digest)) blk)
                        digest)
                      (when
                        changed
                        (set!
                          (array-ref (u64vec.view-mut (&mut out-live)) blk)
                          st.live)
                        (set!
                          (array-ref (u64vec.view-mut (&mut out-moved)) blk)
                          st.moved)
                        (set!
                          (array-ref (u64vec.view-mut (&mut out-loans)) blk)
                          st.loans)
                        (set!
                          (array-ref (u64vec.view-mut (&mut out-mut)) blk)
                          st.mut-loans)
                        (let
                          [s0 : i64 (array-ref (i64vec.view (& succ0)) blk)]
                          [s1 : i64 (array-ref (i64vec.view (& succ1)) blk)]
                          (when
                            (and
                              (>= s0 0)
                              (= (array-ref (u8vec.view (& in-wl)) s0) 0))
                            (set!
                              (array-ref (u8vec.view-mut (&mut in-wl)) s0)
                              1)
                            (set!
                              (array-ref
                                (i64vec.view-mut (&mut wl-buf))
                                (% wl-tail wl-cap))
                              s0)
                            (set! wl-tail (+ wl-tail 1)))
                          (when
                            (and
                              (>= s1 0)
                              (= (array-ref (u8vec.view (& in-wl)) s1) 0))
                            (set!
                              (array-ref (u8vec.view-mut (&mut in-wl)) s1)
                              1)
                            (set!
                              (array-ref
                                (i64vec.view-mut (&mut wl-buf))
                                (% wl-tail wl-cap))
                              s1)
                            (set! wl-tail (+ wl-tail 1))))))))))
            (arena.rewind-safe! phase)))
        (set!
          acc
          (dfa-verify-and-hash
            nblocks
            round
            (i64vec.view (& pred-off))
            (i64vec.view (& pred-len))
            (i64vec.view (& pred-list))
            (u64vec.view (& in-live))
            (u64vec.view (& in-loans))
            (u64vec.view (& out-live))
            (u64vec.view (& out-moved))
            (u64vec.view (& out-loans))
            (u64vec.view (& out-mut))
            (u64vec.view (& blk-digest))
            total-pops
            total-conflicts
            acc))
        (dfa-feedback
          nblocks
          (u8vec.view-mut (&mut inst-op))
          (u8vec.view-mut (&mut inst-dst))
          (u8vec.view-mut (&mut inst-src-a))
          (u8vec.view-mut (&mut inst-loan))
          acc))
      (set! round (+ round 1)))
    (arena.destroy-safe! scratch)
    acc))

(define (main) : i64
  (let
    [nblocks : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (dfa-bench nblocks rounds))
    0))