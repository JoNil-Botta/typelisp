;; A payload hook declared in another module never counts as forwarding: an
;; arm that moves the owner out of the payload does not take the shell over
;; (#6947).
(import forwarding_hook_xmod_owner_dep.*)
(import forwarding_hook_xmod_hook_dep.fwd)

(defenum Slot
  (:cleanup close-slot)
  (Held (Box Owner) (:cleanup fwd))
  (Empty))

(define (main) : i64
  (let
    [slot : Slot (Slot.Held (box (Owner 1)))]
    (match slot
      [(Held o) (close-owner (deref o))]
      [(Empty) unit]))
  0)