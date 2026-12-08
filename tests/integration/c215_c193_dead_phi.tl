;; Regression test for #11052 (C215/C193): deep cond chain with an inlined
;; sret enum-match helper whose split aggregate fields previously generated
;; 17-deep dead phi chains that exhausted forward-order DCE fuel.
(defstruct Span
  (a i64)
  (b i64)
  (c i64)
  (d i64))

(defenum Expr
  (E0 i64 Span)
  (E1 i64 i64 Span)
  (E2 i64 Span)
  (E3 i64 i64 Span)
  (E4 i64 Span)
  (E5 i64 i64 Span)
  (E6 i64 Span))

(defstruct BigRes
  (tag i64)
  (v0 i64)
  (v1 i64)
  (v2 i64)
  (v3 i64)
  (v4 i64)
  (v5 i64)
  (v6 i64))

(define (make-res [x : i64]) : BigRes
  (let
    [s : i64 x]
    [i : i64 0]
    (while (< i 3)
      (+= s (+ i x))
      (+= i 1))
    (BigRes 1 s (+ s 1) (+ s 2) (+ s 3) (+ s 4) (+ s 5) (+ s 6))))

(define (expr-span [e : Expr]) : Span
  (match e
    [(E0 _ sp) sp]
    [(E1 _ _ sp) sp]
    [(E2 _ sp) sp]
    [(E3 _ _ sp) sp]
    [(E4 _ sp) sp]
    [(E5 _ _ sp) sp]
    [(E6 _ sp) sp]))

(define (check [x : i64] [k : i64]) : bool
  (= (bit-xor x k) 0))

(define (deep-cond [tag : i64] [e : Expr]) : BigRes
  (let
    [r : BigRes
      (cond
        [(check tag 1) (deep-cond 0 e)]
        [(check tag 2) (make-res 2)]
        [(check tag 3) (make-res 3)]
        [(check tag 4) (make-res 4)]
        [(check tag 5) (make-res 5)]
        [(check tag 6) (make-res 6)]
        [(check tag 7) (make-res 7)]
        [(check tag 8) (make-res 8)]
        [(check tag 9) (make-res 9)]
        [(check tag 10) (make-res 10)]
        [(check tag 11) (make-res 11)]
        [(check tag 12) (make-res 12)]
        [(check tag 13) (make-res 13)]
        [(check tag 14) (make-res 14)]
        [(check tag 15) (make-res 15)]
        [(check tag 16) (make-res 16)]
        [(check tag 17)
          (let
            [sp : Span (expr-span e)]
            [u0 : i64 (+ (bit-and sp.a 65535) (bit-xor sp.a 7))]
            [u1 : i64 (+ (bit-and sp.b 65535) (bit-xor sp.b 11))]
            [u2 : i64 (+ (bit-and sp.c 65535) (bit-xor sp.c 13))]
            [u3 : i64 (+ (bit-and sp.d 65535) (bit-xor sp.d 17))]
            (make-res (+ (+ u0 u1) (+ u2 u3))))]
        [(check tag 18) (BigRes 1 18 19 20 21 22 23 24)]
        [else (make-res 99)])]
    (let
      [sp2 : Span (expr-span e)]
      (BigRes (+ r.tag sp2.a) (+ r.v0 sp2.b) r.v1 r.v2 r.v3 r.v4 r.v5 r.v6))))

(define (main) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    [sp : Span (Span 11 22 33 44)]
    [e : Expr (Expr.E1 1 2 sp)]
    (while (< i 25)
      (let
        [res : BigRes (deep-cond i e)]
        (+= acc res.v0))
      (+= i 1))
    (if (= (bit-and acc 127) 18)
      42
      1)))