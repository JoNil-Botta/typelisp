;; defdispatch_owner_clash.tl - a foreign defdispatch variant resolves free
;; names, import aliases, and nominal types in its defining module even when
;; the caller defines same-named local functions and structs (#11380).
(import defdispatch_owner_mod)

(defstruct OwnerVal
  (n i64))

(define (helper) : i64
  7)

(defdispatch_owner_mod.gen-def)

(defdispatch_owner_mod.gen-owner)

(define (main) : i64
  (let
    [caller-helper : i64 (helper)]
    [caller-val : OwnerVal (OwnerVal 9)]
    [dispatched : i64 (twd 1)]
    [dispatched-owner : i64 (twd-owner (defdispatch_owner_mod.OwnerVal 2))]
    (if (and (= caller-helper 7) (= caller-val.n 9) (= dispatched-owner 5))
      dispatched
      99)))