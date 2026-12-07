;; #10616 control: a callee that returns its by-value argument wrapped in a
;; plain struct; the result keeps the arena and cannot be stored outward.
(import stdlib.string)

(defstruct Wrapped
  (text String)
  (tag i64))

(define (wrap [text : String]) : Wrapped
  (Wrapped text 1))

(define (main) : i64
  (let
    [out : Wrapped (Wrapped "" 0)]
    (with-arena r (set! out (wrap (string.int->string 1234567))))
    (string.string-length (& out.text))))