;; defdispatch_owner_mod.tl - defines defdispatch variants that call a
;; defining-module helper, an aliased import, and a defining-module nominal
;; struct, spliced into callers via declaration macros (#11380).
(import defdispatch_owner_sub as sub)

(defstruct OwnerVal
  (n i64))

(define (helper) : i64
  3)

(define (dv [x : i64]) : i64
  (+ (+ (helper) (sub.sub-val)) (* x 0)))

(define (dv-simd [x : i64]) : i64
  (+ (+ (helper) (sub.sub-val)) (* x 0)))

(define (dv-owner [v : OwnerVal]) : i64
  (+ v.n (helper)))

(defmacro (gen-def) : Decls
  `(defdispatch twd (scalar dv) (avx2 dv-simd) (avx512 dv-simd)))

(defmacro (gen-owner) : Decls
  `(defdispatch twd-owner (scalar dv-owner) (avx2 dv-owner)))