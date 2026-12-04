(module forwarding_hook_xmod_owner_dep)

;; The owner type a hook in another module forwards to (#6947).
(define (release [_n : i64]) : unit
  unit)

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))