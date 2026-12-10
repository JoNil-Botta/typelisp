;; #11304: helper taking (& a (Holder r)) without (:invalidate r) cannot with-escape an atomic arena while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define (rewind-holder [h : (& a (Holder r))]) : i64
  (with-escape h.a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [h (Holder owner)]
          [n (rewind-holder (& h))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))