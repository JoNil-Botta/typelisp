;; #9090: twin of callable_binder_alpha_renamed_annotation. The renamed
;; binding still ties its result to its argument, so a short borrow passed
;; through it cannot be stored in a longer-lived slot.
(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [get : (-> (& y i64) (& y i64))
      (lambda ([q : (& x i64)]) : (& x i64)
        q)]
    (let
      [short : i64 5]
      (set! slot (get (& short))))
    (deref slot)))