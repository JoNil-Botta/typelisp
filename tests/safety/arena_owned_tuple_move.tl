(import stdlib.string)

(define (main) : i64
  (with-arena
    phase
    (let
      [s (string.copy "abc")]
      [t (tuple s (ann 39 : i64))]
      (+ (string.string-length (& s)) (tuple-ref t 1)))))