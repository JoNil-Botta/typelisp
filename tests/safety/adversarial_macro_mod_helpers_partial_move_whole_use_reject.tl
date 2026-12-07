;; #7863 metamorphic macro corpus: the helper declarations live in a generated `: Module` imported by the caller;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-mod) : Module
  `(begin
    (module generated.c200m)
    (import stdlib.string)
    (defstruct Pair
      (a String)
      (b String))
    (define (take [s : String]) : i64
      (string.string-length (& s)))
    (define (takep [p : Pair]) : i64
      (+ (take p.a) (take p.b)))))

(import (c200-mod))

(define (main) : i64
  (let
    [p (Pair (string.copy "abc") (string.copy "defgh"))]
    [n (take p.a)]
    (+ n (takep p))))