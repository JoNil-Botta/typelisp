;; #9097: a returned closure that owns a move-only capture named only by a field write; the place is a dotted field place.
(defstruct Owned
  (name String))

(define (make [o : Owned]) : (-> unit)
  (lambda () : unit
    (set! o.name "b")))

(define (main) : i64
  0)