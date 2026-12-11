;; An entry import never answers for another module's implicit string helper.
(import implicit_decoy.*)
(import implicit_user)

(define (main) : i64
  (if (= string-eq 5)
    (implicit_user.compare)
    1))