;; #10616 control: an inner-arena String passed by value to a callee that
;; writes it through a mutable reference into a holder of the outer arena.
(import stdlib.string)

(defstruct Holder
  (text String))

(define (stash [dst : (&mut d Holder)] [text : String]) : unit
  (set! dst.text text))

(define (main) : i64
  (with-arena
    outer
    (let
      [holder : Holder (Holder (string.int->string 1))]
      (with-arena inner (stash (&mut holder) (string.int->string 1234567)))
      (string.string-length (& holder.text)))))