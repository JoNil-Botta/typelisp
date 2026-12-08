;; Helper module for c223 enum/type/pattern resolution safety tests (#10950, #10951).
(module c223_enum_type_dep)

(defenum Val
  (Bx (Box i64))
  (Num i64))

(defenum Flag
  (Off)
  (On))

(defstruct Thing
  (a i64))

(defstruct Aligned
  (:repr c)
  (a u8)
  (b u8))

(define (show-val [v : Val]) : i64
  (match v
    [(Bx (box x)) x]
    [(Num n) n]))

(define (show-val-ref [v : (& v Val)]) : i64
  (match v
    [(Bx x) (deref x)]
    [(Num n) n]))

(define (show-flag [f : Flag]) : i64
  (match f
    [Off 1]
    [On 2]))

(define (ident-dep [comptime T : type] [x : T]) : T
  x)