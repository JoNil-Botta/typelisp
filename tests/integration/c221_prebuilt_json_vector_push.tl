;; Re-instantiating `(vector.vector json.Json core)`, which `stdlib/json.tl`
;; already instantiates, reuses the prebuilt generated module; its `push!`
;; expands from the owner's recorded source, not a stale-source E0502 (#10494).
(import stdlib.json)
(import stdlib.vector)
(import (vector.vector json.Json core) as values)

(define (main) : i64
  (let
    [v (values.with-capacity 1)]
    (values.push! v (JsonBool true))
    (values.len (& v))))