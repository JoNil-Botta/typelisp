;; defdispatch_owner_noclash.tl - a foreign defdispatch variant calling a
;; defining-module helper and aliased import compiles, links, and executes when
;; the caller defines neither (#11380).
(import defdispatch_owner_mod)

(defdispatch_owner_mod.gen-def)

(define (main) : i64
  (twd 1))