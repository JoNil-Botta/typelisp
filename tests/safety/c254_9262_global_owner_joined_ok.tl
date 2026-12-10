;; #9262 positive twin: module-global direct and container atomic arenas allow
;; `with-escape` after spawned thread handles are joined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define g-owner
  (arena.make-atomic))
(define g-h
  (Holder (arena.make-atomic)))

(define (main) : i64
  (let
    [t1 (in-arena g-owner (string.append "owned" "-text"))]
    [r1 : i64
      (match (ti.spawn
        (lambda () : i64
          (string-length t1)))
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    [e1 : i64 (with-escape g-owner (in-arena g-owner (cast 1 : i64)))]
    [t2 (in-arena g-h.a (string.append "owned" "-text"))]
    [r2 : i64
      (match (ti.spawn
        (lambda () : i64
          (string-length t2)))
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    [e2 : i64 (with-escape g-h.a (in-arena g-h.a (cast 1 : i64)))]
    (+ (+ (+ (+ r1 r2) e1) e2) 20)))