(import stdlib.string)

(defstruct Point
  (x i64))

(define (word) : String
  "#x")

(define (length [p : (& p Point)]) : i64
  p.x)

(define (lexical-size [_text : (& str)]) : i64
  17)

(defmacro (first-char [text : Expr]) : Expr
  `(string.char-at (& ,text) 0))

(define (main) : i64
  (let
    [string-length lexical-size]
    [f lexical-size]
    [stdlib : i64 42]
    [p (Point stdlib)]
    [xs (array 7 11 13)]
    (unless (= (char-at (& (word)) 0) '#') (return 1))
    (unless (= (string-length (& (word))) 17) (return 2))
    (unless (= (f (& (word))) 17) (return 3))
    (unless (= (length (& p)) 42) (return 4))
    (unless (= (length (& xs)) 3) (return 5))
    (unless (= (first-char (word)) '#') (return 6))
    (length (& (Point stdlib)))))