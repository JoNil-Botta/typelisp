;; #10863: with-scratch closure stored into a struct field via a callee must be rejected (E0205).
(import stdlib.string)

(define (zero) : i64
  0)

(defstruct Holder
  (cb (-> i64)))

(define (keep-in [h : (&mut Holder)] [f : (-> i64)]) : unit
  (set! h.cb f))

(define (main) : i64
  (let
    [h : Holder (Holder zero)]
    (with-scratch
      (let
        [s : String (string.int->string 1234567)]
        [n : i64 (string.string-length (& s))]
        (keep-in
          (&mut h)
          (lambda () : i64
            n))
        0))
    (h.cb)))