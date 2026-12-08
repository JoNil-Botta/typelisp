;; A generated map whose value type has no Debug gets no Debug hook, so
;; formatting it reports the ordinary missing-Debug diagnostic.
(import stdlib.format)
(import stdlib.hashmap)

(defstruct Opaque
  (code i64))

(import (hashmap.hashmap i64 Opaque) as opaque-map)

(define (main) : i64
  (let
    [m : opaque-map.Map (opaque-map.new)]
    (opaque-map.insert! m 1 (Opaque 7))
    (string-length (format.format "{:?}" m))))