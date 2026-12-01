;; Twin of copy_aggregate_arena_element_ok: an element holding a reference keeps
;; the arena region through a whole element read (#8585).
(defstruct View
  (:lifetimes a)
  (n i64)
  (r (& a i64)))

(define (main) : i64
  (let
    [base : i64 2]
    [slot : (View base) (View 0 (& base))]
    (with-arena
      r
      (let
        [v : (__tl_dyn-array (View base)) (__tl_make-array (View 40 (& base)))]
        ; Must fail: the element holds a reference and keeps the arena region.
        (set! slot (array-ref v 0))))
    (+ slot.n (deref slot.r))))