;; Twin of copy_aggregate_arena_deref_ok: a struct holding a reference keeps
;; the arena region through a whole deref (#8585).
(defstruct View
  (:lifetimes a)
  (n i64)
  (r (& a i64)))

(define (mk [p : (& a i64)]) : (View a)
  (View 40 p))

(define (main) : i64
  (let
    [base : i64 2]
    [slot : (View base) (View 0 (& base))]
    (with-arena
      r
      (let
        [v : (View base) (mk (& base))]
        ; Must fail: the copy holds a reference and keeps the arena region.
        (set! slot (deref (& v)))))
    (+ slot.n (deref slot.r))))