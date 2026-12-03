;; A local hook whose payload type and cleanup live in another module never
;; counts as forwarding: its bare `close-owner` here names an imported
;; lookalike that must still run. Moving the owner out of its field leaves the
;; struct only partly discharged (#6947).
(import forwarding_hook_xmod_owner_dep.Owner)
(import forwarding_hook_xmod_owner_dep as own)
(import forwarding_hook_xmod_hook_dep.close-owner)

(define (fwd [p : (Box Owner)]) : unit
  (close-owner (deref p)))

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup fwd)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (own.close-owner (deref w.a)))
  0)