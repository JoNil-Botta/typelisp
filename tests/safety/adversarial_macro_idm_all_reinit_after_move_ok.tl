;; #7863 metamorphic macro corpus: every value expression is wrapped in an identity macro;
;; the program must be accepted.
(import stdlib.string)

(defmacro (c200-idm [e : Expr]) : Expr
  e)

(define (take [s : String]) : i64
  (c200-idm (string.string-length (c200-idm (& s)))))

(define (main) : i64
  (c200-idm
    (let
      [s (c200-idm (string.copy "abcd"))]
      [n (c200-idm (take (c200-idm s)))]
      (c200-idm (set! s (c200-idm (string.copy "xy"))))
      (c200-idm (+ (c200-idm n) (c200-idm (take (c200-idm s))))))))