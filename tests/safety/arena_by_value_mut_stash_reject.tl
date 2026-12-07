;; #10616 control: an arena String passed by value to a callee that stores it
;; through a mutable reference into a holder declared outside the arena.
(import stdlib.string)

(defstruct Holder
  (text String))

(define (stash [dst : (&mut d Holder)] [text : String]) : unit
  (set! dst.text text))

(define (main) : i64
  (let
    [holder : Holder (Holder "")]
    (with-arena r (stash (&mut holder) (string.int->string 1234567)))
    (string.string-length (& holder.text))))