(module forwarding_hook_xmod_hook_dep)

;; A hook whose body spells the owner's cleanup name, which this module binds
;; to its own lookalike with a side effect (#6947).
(import forwarding_hook_xmod_owner_dep as own)

(define hooked : i64
  0)

(define (close-owner [o : own.Owner]) : unit
  (set! hooked 100)
  (own.close-owner o))

(define (fwd [p : (Box own.Owner)]) : unit
  (close-owner (deref p)))