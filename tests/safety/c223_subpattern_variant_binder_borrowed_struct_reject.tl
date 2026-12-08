;; #10953: bare nullary variant name in borrowed struct sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(defstruct S
  (c C)
  (n i64))

(define (g [s : (& s S)]) : i64
  (match s
    [(S A n) n]))

(define (main) : i64
  (let
    [s : S (S B 0)]
    (g (& s))))