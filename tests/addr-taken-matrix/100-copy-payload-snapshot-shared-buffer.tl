;; A Copy payload matched through a shared reference is a snapshot: rewriting
;; the matched cell through a by-value view of its dyn-array (which shares the
;; buffer, as `compiler-owned-cell-set!` does) after the bind must not change
;; the binding, whether it is read, borrowed, or borrowed into a callee after a
;; call that does the write.
;; Expected exit 42 at --opt-level 0, 1, 2 and s.
(defenum V
  (VA i64)
  (VB i64))

(defenum I
  (Bin i64 V V)
  (Mv i64 V))

(define (v-val [v : (& V)]) : i64
  (match v
    [(VA x) x]
    [(VB x) (* 2 x)]))

(define (rewrite! [cells : (__tl_dyn-array I)] [n : i64]) : unit
  (set! (array-ref cells 0) (Mv n (VB n))))

(define (direct [cell : (& I)] [alias : (__tl_dyn-array I)]) : i64
  (match cell
    [(Bin _ l r)
      (set! (array-ref alias 0) (Mv 7 (VB 100)))
      (+ (v-val (& l)) (v-val r))]
    [(Mv _ _) 1000]))

(define (through-call [cell : (& I)] [alias : (__tl_dyn-array I)]) : i64
  (match cell
    [(Bin _ l r)
      (rewrite! alias 50)
      (+ (v-val (& l)) (v-val (& r)))]
    [(Mv _ _) 1000]))

(define (main) : i64
  (let
    [cells : (__tl_dyn-array I) (__tl_make-array I 1)]
    (set! (array-ref cells 0) (Bin 1 (VA 4) (VB 5)))
    (let
      [a : i64
        (direct
          (& (array-ref cells 0))
          (unsafe
            (ptr-read (ptr-addr-of cells))))]
      (set! (array-ref cells 0) (Bin 1 (VA 6) (VB 9)))
      (let
        [b : i64
          (through-call
            (& (array-ref cells 0))
            (unsafe
              (ptr-read (ptr-addr-of cells))))]
        ;; a = 4 + 10 = 14, b = 6 + 18 = 24, final cell is (Mv 50 ...): 4
        (+
          a
          (+
            b
            (match (& (array-ref cells 0))
              [(Mv n _) (- n 46)]
              [(Bin _ _ _) 100])))))))