;; macro_defdispatch_variant_cross.tl - a generated variant resolves at the
;; macro's definition site, never to a same-spelling use-site function, as a
;; template reference does (SPEC 3.7.2, #10623).
(import mdv_gen)

(define (dv [x : i64]) : i64
  (* x 7))

(mdv_gen.gen-def)

(define (main) : i64
  (twd 1))