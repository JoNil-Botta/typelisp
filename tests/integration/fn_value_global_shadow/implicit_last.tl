;; An entry import never answers for another module's implicit string helper.
(import implicit_user)
(import implicit_decoy.*)

(define (main) : i64
  (if (= string-eq 5)
    (implicit_user.compare)
    1))