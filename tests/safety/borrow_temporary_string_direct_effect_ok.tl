(import stdlib.string)

(define g : i64
  0)

(define (touch-g) : unit
  (set! g 1))

(define (word) : String
  "#x")

(define (peek) : char
  (char-at (& (word)) 0))

(define (peek-ref) : char
  (string-ref (& (word)) 1))

(define (peek-len) : i64
  (string-length (& (word))))

(define (peek-eq) : bool
  (and (eq (& (word)) "#x") (string=? (& (word)) (& (word)))))

(define (run-with-mut [r : (&mut r i64)]) : i64
  (unless (= (peek) '#') (return 1))
  (unless (= (peek-ref) 'x') (return 2))
  (unless (= (peek-len) 2) (return 3))
  (unless (peek-eq) (return 4))
  (set! (deref r) 42)
  (deref r))

(define (main) : i64
  (let
    [cb : (-> unit) touch-g]
    (when (= g 99) (cb))
    (run-with-mut (&mut g))))