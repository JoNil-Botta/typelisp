;; #10788 control: a struct holding a borrow of arena text cannot leave
;; `with-arena`.
(import stdlib.string)

(defstruct TextBox
  (:lifetimes m)
  (text (& m str))
  (a i64)
  (b i64))

(define (keep) : i64
  (let
    [box : (TextBox program)
      (with-arena
        scratch
        (let
          [t : String (string.copy "abc")]
          (TextBox (& t) 1 2)))]
    box.a))

(define (main) : i64
  0)