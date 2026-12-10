;; #9262 positive: wrapping a handle-returning lambda in a local `(Wrap r)`
;; struct via its constructor, calling `(w.f)`, and joining the spawned handle
;; allows `with-escape g-owner` cleanly.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(defstruct Wrap
  (:lifetimes r)
  (f (-> (in r ti.SpawnResult))))

(define (main) : i64
  (let
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [w (Wrap f)]
    [r : i64
      (match (w.f)
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) -1)])]
    [e : i64 (with-escape g-owner (in-arena g-owner (cast 32 : i64)))]
    (+ r e)))