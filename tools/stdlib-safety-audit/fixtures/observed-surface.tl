(import stdlib.string as words)

(defmacro (make-helpers) : Module
  `(begin
    (module generated.audit_helpers)
    (define (char-at [n : i64]) : i64
      (- n 1))))

(import (make-helpers) as custom)

(define (local-read [n : i64]) : i64
  (custom.char-at n))

(define (local-callback [eq : (-> (& s str) (& s str) bool)] [s : (& s str)]) : bool
  (eq s s))

(define (measure [s : (& s str)]) : i64
  (words.string-length s))

(define (first [s : (& s str)]) : char
  (words.char-at s 0))

(define (read-byte [s : (& s str)]) : char
  (words.string-ref s 0))

(define (same [s : (& s str)]) : bool
  (words.eq s s))

(define (swap [n : i64]) : i64
  (let
    [x n]
    (replace! x 0)))

(define (main) : i64
  (let
    [s "ab"]
    (if (and (same (& s)) (words.string=? (& s) (& s)))
      (+
        (measure (& s))
        (cast (first (& s)) : i64)
        (cast (read-byte (& s)) : i64))
      (local-read (neg (swap 1))))))