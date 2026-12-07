;; A string view index beyond the view traps.
(import stdlib.string)

(define g : i64
  0)

(define (main) : i64
  (set! g 3)
  (let
    [s "abcdef"]
    [v (string.substring-view (& s) 1 2)]
    (cast (string.char-at v g) : i64)))