;; #10953: bare nullary variant name in struct `(fields ...)` sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(defstruct S
  (c C)
  (n i64))

(define (g [s : S]) : i64
  (match s
    [(fields [A c] n) n]))

(define (main) : i64
  (g (S B 0)))