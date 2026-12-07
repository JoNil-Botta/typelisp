;; A struct pattern moving a box field moves the struct.
(import stdlib.string)

(defstruct S
  (b (Box String))
  (n i64))

(define (eat [s : String]) : i64
  (string.string-length (& s)))

(define (useS [s : S]) : i64
  s.n)

(define (main) : i64
  (let
    [s : S (S (box (string.int->string 123)) 4)]
    (match s
      [(S b _) (eat (deref b))])
    (useS s)))