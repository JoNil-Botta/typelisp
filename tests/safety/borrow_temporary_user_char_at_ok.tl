(import stdlib.string)

(defstruct Point
  (x i64))

(define (word) : String
  "#x")

(define (char-at [p : (& p Point)] [_i : i64]) : char
  (if (= p.x 1)
    'Z'
    'A'))

(define (string-ref [p : (& p Point)] [_i : i64]) : char
  (if (= p.x 2)
    'Y'
    'B'))

(define (main) : i64
  (unless (= (char-at (& (Point 1)) 0) 'Z') (return 1))
  (unless (= (string-ref (& (Point 2)) 0) 'Y') (return 2))
  (unless (= (string-length (& (word))) 2) (return 3))
  (unless (= (string.char-at (& (word)) 0) '#') (return 4))
  42)