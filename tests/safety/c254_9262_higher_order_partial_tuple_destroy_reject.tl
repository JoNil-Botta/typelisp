;; #9262: an arena cannot be destroyed after a partially erased tuple of a higher-order lambda
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct MkWrap
  (:lifetimes r)
  (mk (-> (Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult)))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (let
      [mk
        (lambda () : (Tuple (-> ti.SpawnResult) (-> ti.SpawnResult))
          (let
            [f
              (lambda () : ti.SpawnResult
                (let
                  [text (in-arena owner (string.append "owned" "-text"))]
                  (ti.spawn
                    (lambda () : i64
                      (string-length text)))))]
            (tuple f f)))]
      [mw (MkWrap mk)]
      [t (mw.mk)]
      [g (tuple-ref t 1)]
      [_ (g)]
      (arena.destroy-safe! owner)
      42)))