;; A hook declared in another module never counts as forwarding: its body's
;; names resolve there, where `close-owner` may be a lookalike that must still
;; run. Moving the owner out of its field leaves the struct only partly
;; discharged (#6947).
(import forwarding_hook_xmod_owner_dep.*)
(import forwarding_hook_xmod_hook_dep.fwd)

(defstruct Wrap
  (:cleanup close-wrap)
  (a (Box Owner) (:cleanup fwd)))

(define (main) : i64
  (let
    [w : Wrap (Wrap (box (Owner 1)))]
    (close-owner (deref w.a)))
  0)