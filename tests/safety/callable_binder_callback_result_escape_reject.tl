;; #9098: a callback parameter may have been given a function fixed to the
;; lifetime its type owns, so a call through it still relates every lifetime of
;; its type: the result may carry the argument.
(define (id-prog [q : (& program i64)]) : (& program i64)
  q)

(define (use-cb [cb : (-> (& outer i64) (& program i64))]) : (& program i64)
  (let
    [x : i64 7]
    (cb (& x))))

(define (main) : i64
  (deref (use-cb id-prog)))