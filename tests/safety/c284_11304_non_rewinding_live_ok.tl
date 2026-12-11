;; #11304 accept: non-rewinding helpers (in-arena / with-scratch) and non-handle indirect calls on atomic-arena data succeed while a worker is live.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (alloc-in [a : (& l (arena.Arena r))]) : (in r String)
  (in-arena a (string.append "hi" "!!")))

(define (scratch-only [_a : (& l (arena.Arena r))]) : i64
  (with-scratch (string.string-length (string.append "tmp" "ok"))))

(define (str-len [s : (& a str)]) : i64
  (string.string-length s))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    [kept-text (in-arena owner (string.append "kept!" "-text"))]
    [f : (-> (& a str) i64) str-len]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [s2 (alloc-in (& owner))]
          [n1 (scratch-only (& owner))]
          [n2 (f (& kept-text))]
          [n3 (string.string-length (& s2))]
          [joined (ti.join-value-or (ti.join w) -1)]
          (if (= (+ (+ n1 n2) (+ n3 joined)) 29)
            42
            2))])))