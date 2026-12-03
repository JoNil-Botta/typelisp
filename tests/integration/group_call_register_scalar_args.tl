(import stdlib.io)

;; Internal calls that pass a register group (a Slice view) next to scalar
;; arguments the allocator homes in registers. `mix` takes seven argument words
;; (six in registers on both targets' Internal ABI, the last on the stack) and
;; `mix2` takes eight (two on the stack). The callers rotate their loop-carried
;; scalars through the argument positions, so a value's register home is often
;; another argument's destination register. Both callees recurse once on a
;; cold path so neither is inlined into its caller.
(define (mix
  [a : i64]
  [s : (& (Slice i64))]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]) : i64
  (if (< e -1000000000)
    (mix b s a d c (+ e 1))
    (+
      a
      (* 3 b)
      (* 5 c)
      (* 7 d)
      (* 11 e)
      (* 13 (array-ref s 0))
      (* 17 (array-ref s 1)))))

(define (mix2
  [s : (& (Slice i64))]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]) : i64
  (if (< f -1000000000)
    (mix2 s b a c d e (+ f 1))
    (+
      (* 2 a)
      (* 3 b)
      (* 5 c)
      (* 7 d)
      (* 11 e)
      (bit-and f 1023)
      (* 19 (array-ref s 2)))))

(define (drive [s : (& (Slice i64))] [n : i64]) : i64
  (let
    [a : i64 1]
    [b : i64 2]
    [c : i64 3]
    [d : i64 4]
    [e : i64 5]
    [acc : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! acc (+ acc (mix e s d c b a)))
      (set! acc (bit-and (+ acc (mix2 s b a e d c acc)) 1048575))
      (let
        [t : i64 a]
        (set! a b)
        (set! b c)
        (set! c d)
        (set! d e)
        (set! e (+ t i)))
      (set! i (+ i 1)))
    (+ acc a b c d e)))

;; Forwarders whose parameters die at the call, so they can stay in their
;; incoming argument registers: the permuted arguments form register cycles
;; (rdi/r9 and rcx/r8 on SysV), and `perm2` sends a register-homed scalar to
;; an outgoing stack slot while its register is another argument's
;; destination.
(define (perm
  [a : i64]
  [s : (& (Slice i64))]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]) : i64
  (if (< e -1000000000)
    (perm b s a c d (+ e 1))
    (+ 1 (mix d s c b a e))))

(define (perm2
  [s : (& (Slice i64))]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]) : i64
  (if (< f -1000000000)
    (perm2 s b a c d e (+ f 1))
    (+ 2 (mix2 s e d c b a f))))

;; The same computation with the callees written out.
(define (expect [s0 : i64] [s1 : i64] [s2 : i64] [n : i64]) : i64
  (let
    [a : i64 1]
    [b : i64 2]
    [c : i64 3]
    [d : i64 4]
    [e : i64 5]
    [acc : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! acc (+ acc e (* 3 d) (* 5 c) (* 7 b) (* 11 a) (* 13 s0) (* 17 s1)))
      (set!
        acc
        (bit-and
          (+
            acc
            (* 2 b)
            (* 3 a)
            (* 5 e)
            (* 7 d)
            (* 11 c)
            (bit-and acc 1023)
            (* 19 s2))
          1048575))
      (let
        [t : i64 a]
        (set! a b)
        (set! b c)
        (set! c d)
        (set! d e)
        (set! e (+ t i)))
      (set! i (+ i 1)))
    (+ acc a b c d e)))

(define (main) : i64
  (let
    [arr : (Array i64 4) (array 7 9 4 0)]
    [n : i64 (+ 40 (io.arg-count))]
    [got : i64 (drive (slice-view (& arr) 0 3) n)]
    [k : i64 (io.arg-count)]
    [view (slice-view (& arr) 0 3)]
    (if (and
      (= got (expect 7 9 4 n))
      (=
        (perm (+ k 1) view (+ k 2) (+ k 3) (+ k 4) (+ k 5))
        (+
          1
          (+ k 4)
          (* 3 (+ k 3))
          (* 5 (+ k 2))
          (* 7 (+ k 1))
          (* 11 (+ k 5))
          (* 13 7)
          (* 17 9)))
      (=
        (perm2 view (+ k 1) (+ k 2) (+ k 3) (+ k 4) (+ k 5) (+ k 6))
        (+
          2
          (* 2 (+ k 5))
          (* 3 (+ k 4))
          (* 5 (+ k 3))
          (* 7 (+ k 2))
          (* 11 (+ k 1))
          (bit-and (+ k 6) 1023)
          (* 19 4))))
      42
      1)))