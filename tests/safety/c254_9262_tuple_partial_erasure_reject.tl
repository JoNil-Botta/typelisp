;; #9262: partially erasing a tuple of lambdas `(tuple f f)` to
;; `(Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult))` via constructor
;; coercion (`PairWrap`) or `run-pair` must detect the erased slot structurally
;; even though slot 0 retains `r`, rejecting `with-escape g-owner` with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(defstruct PairWrap
  (:lifetimes r)
  (p (Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult))))

(define (main) : i64
  (let
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [pw (PairWrap (tuple f f))]
    [g (tuple-ref pw.p 1)]
    [_ (g)]
    (with-escape g-owner (in-arena g-owner 42))))