(import helper_decoy)
(import helper_user)

(define (main) : i64
  (if (= helper_decoy.bias 900)
    (- 42 (helper_user.failures))
    0))