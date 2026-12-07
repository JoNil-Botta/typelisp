;; Helper for adversarial_types_* (#7063): an enum `Color` whose variant order
;; differs from the importers' own same-named `Color`.
(module adversarial_types_dep_colors)

(defenum Color
  (Red)
  (Green)
  (Blue i64))

(defenum Pair
  (Pair i64 i64))

(define (mk-blue [x : i64]) : Color
  (Blue x))

(define (score [c : Color]) : i64
  (match c
    [Red 1]
    [Green 2]
    [(Blue n) n]))

(defenum Wrapper
  (W Color)
  (Empty))

(define (unwrap [w : Wrapper]) : i64
  (match w
    [(W c) (score c)]
    [Empty 0]))

(defstruct Holder
  (c Color)
  (k i64))

(define (hold [h : Holder]) : i64
  (+ h.k (score h.c)))

(defenum Res
  (Ok i64)
  (Err i64))

(define (fail [x : i64]) : Res
  (Err x))