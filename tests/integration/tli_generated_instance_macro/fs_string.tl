;; stdlib.fs instantiates `(vector.vector String)` in the prebuilt stdlib
;; interface; the user's import of that instance must expand its macros.
;; lint-allow: unused-import (it puts the instance in the prebuilt interface)
(import stdlib.fs)
(import stdlib.vector)
(import (vector.vector String) as sv)

(define (main) : i64
  (let
    [words : sv.Vec (sv.new)]
    (sv.push! words "forty")
    (sv.push! words "two")
    (+ 40 (sv.len (& words)))))