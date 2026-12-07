;; #7863 metamorphic macro corpus: every value expression is wrapped in an identity macro;
;; the program must be accepted.
(defmacro (c200-idm [e : Expr]) : Expr
  e)

(define log : i64
  0)

(define (record [d : i64]) : unit
  (c200-idm
    (set! log (c200-idm (+ (c200-idm (* 10 (c200-idm log))) (c200-idm d))))))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup record)))

(define (main) : i64
  (c200-idm
    (with
      ([a (c200-idm (Handle 1)) close-handle]
        [b (c200-idm (Handle 2)) close-handle])
      (c200-idm (+ (c200-idm a.fd) (c200-idm b.fd)))))
  (c200-idm log))