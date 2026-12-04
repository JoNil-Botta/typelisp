;; A callee's lifetime formal infers independently of a caller local spelled
;; like it (#9600); the control with the local renamed.
(module m2)

(defenum Maybe
  (:lifetimes text)
  (None)
  (Some (& text str)))

(defstruct Holder
  (:lifetimes cwd)
  (cwd (Maybe cwd)))

(define (wrap [v : (Maybe text)]) : (Holder text)
  (Holder v))

(define (rebuild [value : (Maybe next-cwd)]) : (Holder next-cwd)
  (let
    [other : i64 0]
    (wrap value)))

(define (main) : i64
  0)