;; A reference to a caller local spelled like the callee's lifetime formal
;; still cannot escape through the call's result (#9600).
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
    [text : String "local"]
    (wrap (Maybe.Some (& text)))))

(define (main) : i64
  0)