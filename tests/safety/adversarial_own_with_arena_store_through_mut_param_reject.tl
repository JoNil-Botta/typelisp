;; A region value must not be stored through a &mut parameter.
(import stdlib.string)

(define (fill [out : (&mut String)]) : unit
  (with-arena r (set! (deref out) (string.int->string 4242))))

(define (main) : i64
  (let
    [s : String "x"]
    (fill (&mut s))
    (string.string-length (& s))))