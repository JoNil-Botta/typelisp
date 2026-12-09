;; #10863: with-scratch closure wrapped in an enum stored to a global via a callee must be rejected.
(import stdlib.string)

(define (zero) : i64
  0)

(defenum FnSlot
  (Empty)
  (Fn (-> i64)))

(define kept-enum : FnSlot
  (FnSlot.Empty))

(define (keep-enum [v : FnSlot]) : unit
  (set! kept-enum v))

(define (main) : i64
  (with-scratch
    (let
      [s : String (string.int->string 1234567)]
      [n : i64 (string.string-length (& s))]
      (keep-enum
        (FnSlot.Fn
          (lambda () : i64
            n)))
      0))
  (match kept-enum
    [(FnSlot.Empty) 0]
    [(FnSlot.Fn f) (f)]))