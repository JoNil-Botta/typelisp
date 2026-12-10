;; #9262: coercing a higher-order lambda `mk` returning `(tuple f f)` to
;; `(-> (Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult)))` must detect
;; the erased tuple slot structurally even though slot 0 retains `r`, rejecting
;; `with-escape g-owner` with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(defstruct MkWrap
  (:lifetimes r)
  (mk (-> (Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult)))))

(define (main) : i64
  (let
    [mk
      (lambda () : (Tuple (-> ti.SpawnResult) (-> ti.SpawnResult))
        (let
          [f
            (lambda () : ti.SpawnResult
              (let
                [text (in-arena g-owner (string.append "owned" "-text"))]
                (ti.spawn
                  (lambda () : i64
                    (string-length text)))))]
          (tuple f f)))]
    [mw (MkWrap mk)]
    [t (mw.mk)]
    [g (tuple-ref t 1)]
    [_ (g)]
    (with-escape g-owner (in-arena g-owner 42))))