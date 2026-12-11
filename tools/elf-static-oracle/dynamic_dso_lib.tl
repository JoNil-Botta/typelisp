;; The TypeLisp half of the shared object of the dynamic image oracle (#7042),
;; compiled with the shared-object code model. Every TypeLisp symbol is
;; hidden, so dynamic-dso-shim.c.in exports `mix` as `tl_mix`, and `bias` is
;; reached only within the DSO. The module keeps an unused `main` so that its
;; object carries the TypeLisp runtime rather than leaving it to a host, as a
;; `--no-entry` object does; the DSO's VERSION map exports none of it.
(define (bias) : i64
  8)

(define (mix [a : i64] [b : i64]) : i64
  (+ (+ (* a 10) b) (bias)))

(define (main) : i64
  (mix 0 0))