;; #11186 / #8205: stdlib macros (eq.eq, eq.gen, clone.gen, set.set), stdlib
;; math in SPMD foreach, and user top-level/lexical shadowing all keep working.
(import stdlib.clone)
(import stdlib.eq)
(import stdlib.math)
(import stdlib.set)
(import (eq.eq String) as string-eq)
(import (set.set String) as strset)

(defstruct Tagged
  (label String)
  (code i64))

(eq.gen Tagged)

(clone.gen-clone Tagged)

;; User top-level shadows with private intrinsic spellings stay ordinary values.
;; lint-allow: function-name-case -- shadowing regression fixture
(define (__tl_string_ref [a : i64] [b : i64]) : i64
  (- a b))

;; lint-allow: function-name-case -- shadowing regression fixture
(define (__tl_float_sqrt [x : i64]) : i64
  (* x 2))

;; lint-allow: function-name-case -- shadowing regression fixture
(define (__tl_string_to_int [x : i64]) : i64
  (+ x 10))

(define (spmd-math-sum) : f64
  (let
    [xs : (__tl_dyn-array f64) (__tl_make-array f64 4)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 4)]
    [bits : (__tl_dyn-array u64) (__tl_make-array u64 4)]
    (set! (array-ref xs 0) 4.0)
    (set! (array-ref xs 1) 9.0)
    (set! (array-ref xs 2) 16.0)
    (set! (array-ref xs 3) 25.0)
    (foreach
      ([i : i64 0 4])
      (begin
        (set! (array-ref out i) (math.f64-sqrt (array-ref xs i)))
        (set! (array-ref bits i) (math.f64-to-bits (array-ref out i)))))
    (+
      (math.f64-from-bits (array-ref bits 0))
      (+
        (math.f64-from-bits (array-ref bits 1))
        (+
          (math.f64-from-bits (array-ref bits 2))
          (math.f64-from-bits (array-ref bits 3)))))))

(define (main) : i64
  (let
    [left : Tagged (Tagged "alpha" 7)]
    [right : Tagged (clone-tagged (& left))]
    [seen : strset.Set (strset.new)]
    [_ : unit (strset.insert! seen "alpha")]
    [lex-eq : i64
      (let
        [__tl_string_eq : (-> i64 i64 i64)
          (lambda ([a : i64] [b : i64]) : i64
            (+ a b))]
        (__tl_string_eq 3 4))]
    [lex-len : i64
      (let
        [__tl_string_length : (-> i64 i64)
          (lambda ([n : i64]) : i64
            (+ n 5))]
        (__tl_string_length 1))]
    (cond
      [(not (string-eq.eq "same" "same")) 1]
      [(string-eq.eq "same" "diff") 2]
      [(not (eq-tagged (& left) (& right))) 3]
      [(not (strset.contains? seen "alpha")) 4]
      [(strset.contains? seen "beta") 5]
      [(not (= (spmd-math-sum) 14.0)) 6]
      [(not (= lex-eq 7)) 7]
      [(not (= (__tl_string_to_int 3) 13)) 8]
      [(not (= (__tl_string_ref 9 4) 5)) 9]
      [(not (= (__tl_float_sqrt 6) 12)) 10]
      [(not (= lex-len 6)) 11]
      [else 42])))