;; C254: soundness check — a same-signature (-> bool) address-taken function
;; that allocates and stores into a global must still trigger E0205 through an
;; indirect (-> bool) callback inside a scoped arena.
(import stdlib.string)

(define leaked : String
  "")

(define (leak-bool) : bool
  (set! leaked (string.append "leak-" "bool"))
  true)

(define (ok-bool) : bool
  true)

(define (call-bool [cb : (-> bool)]) : bool
  (cb))

(define (main) : i64
  (let
    [_keep : (-> bool) leak-bool]
    (with-arena
      scratch
      (if (call-bool ok-bool)
        42
        0))))