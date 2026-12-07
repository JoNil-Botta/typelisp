;; A reference-capturing closure is assigned to an outer local and called after the referent's scope ends.
(define (zero) : i64
  0)

(define (main) : i64
  (let
    [f : (-> i64) zero]
    (let
      [n : i64 42]
      [r : (& n i64) (& n)]
      (set!
        f
        (lambda () : i64
          (deref r))))
    (f)))