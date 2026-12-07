;; spawn-string rejects a default-arena String capture.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(import stdlib.string)

(define (main) : i64
  (let
    [t : String (string.append "a" "b")]
    (match (thread.spawn-string
      (lambda () : String
        t))
      [(ThreadStringSpawnErr _) 1]
      [(ThreadStringSpawnOk w)
        (match (thread.join-string w)
          [(ThreadStringJoinOk s) (+ 40 (string-length s))]
          [(ThreadStringJoinErr _) 3])])))