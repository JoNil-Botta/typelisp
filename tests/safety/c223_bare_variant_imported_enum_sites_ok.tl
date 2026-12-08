;; #10950: bare variants at an imported-enum expected type get the imported enum's tags
;; across all expected-type sites in the root module, while local enums keep local tags.
(import c223_enum_type_dep as dep)

(defenum Val
  (Num i64)
  (Bx (Box i64)))

(defenum Flag
  (On)
  (Off))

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

(define (local-val [v : Val]) : i64
  (match v
    [(Num n) n]
    [(Bx (box x)) x]))

(define (local-flag [f : Flag]) : i64
  (match f
    [On 10]
    [Off 20]))

(define (main) : i64
  (let
    [v1 : dep.Val (Num 1)]
    [f1 : dep.Flag On]
    [v2 (ann (Num 2) : dep.Val)]
    [f2 (ann Off : dep.Flag)]
    [o1 : Outer (Wrap (Num 6))]
    [o2 : Outer (WrapF On)]
    [h : Holder (Holder (Num 7) Off)]
    [a : (Array dep.Val 1) (array (Num 8))]
    [t : (Tuple dep.Val dep.Flag) (tuple (Num 9) On)]
    [lv : Val (Num 11)]
    [lf : Flag On]
    (set! v1 (Num 12))
    (set! f1 On)
    (let
      [s-call : i64 (+ (dep.show-val (Num 13)) (dep.show-flag On))]
      [s-ret : i64
        (+ (dep.show-val (ret-val true)) (dep.show-flag (ret-flag 1)))]
      [s-let : i64 (+ (dep.show-val v1) (dep.show-flag f1))]
      [s-ann : i64 (+ (dep.show-val v2) (dep.show-flag f2))]
      [s-glob : i64 (+ (dep.show-val-ref (& g-val)) (dep.show-flag g-flag))]
      [s-pay : i64
        (+
          (match o1
            [(Wrap v) (dep.show-val v)]
            [(WrapF f) (dep.show-flag f)])
          (match o2
            [(Wrap v) (dep.show-val v)]
            [(WrapF f) (dep.show-flag f)]))]
      [s-fld : i64 (+ (dep.show-val h.v) (dep.show-flag h.f))]
      [s-arr : i64
        (match a
          [(array v) (dep.show-val v)])]
      [s-tup : i64
        (match t
          [(tuple v f) (+ (dep.show-val v) (dep.show-flag f))])]
      [s-loc : i64 (+ (local-val lv) (local-flag lf))]
      (+
        s-call
        (+
          s-ret
          (+
            s-let
            (+ s-ann (+ s-glob (+ s-pay (+ s-fld (+ s-arr (+ s-tup s-loc))))))))))))