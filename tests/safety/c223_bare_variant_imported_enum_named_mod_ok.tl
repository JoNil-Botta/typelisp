;; #10950: bare variants at an imported-enum expected type in a named module even when
;; the local same-named enum has incompatible payload types and arity.
(module c223_bare_variant_imported_enum_named_mod_ok)

(import c223_enum_type_dep as dep)

(defenum Val
  (Num String)
  (Bx (Box i64)))

(defenum Flag
  (On i64)
  (Off i64))

(defenum Outer
  (Wrap dep.Val)
  (WrapF dep.Flag))

(defstruct Holder
  (v dep.Val)
  (f dep.Flag))

(define g-val : dep.Val
  (Num 5))
(define g-flag : dep.Flag
  On)

(define (ret-val [b : bool]) : dep.Val
  (if b
    (Num 3)
    (Num 4)))

(define (ret-flag [k : i64]) : dep.Flag
  (match k
    [0 Off]
    [_ On]))

(define (main) : i64
  (let
    [v1 : dep.Val (Num 1)]
    [f1 : dep.Flag Off]
    [o1 : Outer (Wrap (Num 6))]
    [o2 : Outer (WrapF On)]
    [h : Holder (Holder (Num 7) Off)]
    (set! v1 (Num 8))
    (set! f1 On)
    (+
      (dep.show-val (Num 9))
      (+
        (dep.show-flag On)
        (+
          (dep.show-val (ret-val true))
          (+
            (dep.show-flag (ret-flag 0))
            (+
              (dep.show-val v1)
              (+
                (dep.show-flag f1)
                (+
                  (dep.show-val-ref (& g-val))
                  (+
                    (dep.show-flag g-flag)
                    (+
                      (match o1
                        [(Wrap v) (dep.show-val v)]
                        [(WrapF f) (dep.show-flag f)])
                      (+
                        (match o2
                          [(Wrap v) (dep.show-val v)]
                          [(WrapF f) (dep.show-flag f)])
                        (+ (dep.show-val h.v) (dep.show-flag h.f))))))))))))))