;; #11304: nested enum/struct/ref carrying an atomic arena handle cannot be rewound while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Inner
  (:lifetimes r)
  (a (arena.Arena r)))

(defenum Wrap
  (:lifetimes a r)
  (Empty)
  (Has (& a (Inner r))))

(define (rewind-wrap [w : (Wrap a r)]) : i64
  (match w
    [(Empty) 0]
    [(Has inner)
      (with-escape inner.a (string.string-length (string.append "xx" "yy")))]))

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
          [inner (Inner owner)]
          [n (rewind-wrap (Has (& inner)))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))