;; #11304: bare-annotated atomic owner moved into unbranded BareHolder cannot be rewound via helper while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct BareHolder
  (a arena.Arena))

(define (rewind-bare-holder [h : (& a BareHolder)]) : i64
  (with-escape h.a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [h (BareHolder owner)]
          [n (rewind-bare-holder (& h))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))