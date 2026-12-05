(import stdlib.string)

(define (direct) : i64
  (with-arena
    phase
    (let
      [t : (Tuple String i64) (tuple (string.copy "abc") 39)]
      (+ (string.string-length (& (tuple-ref t 0))) (tuple-ref t 1)))))

(define (local) : i64
  (with-arena
    phase
    (let
      [s (string.copy "abcd")]
      [t (tuple s (ann 1 : i64))]
      (+ (string.string-length (& (tuple-ref t 0))) (tuple-ref t 1)))))

(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (discharge) : unit
  (let
    [owned (Token 7)]
    (with-arena
      phase
      (let
        [pair : (Tuple Token String) (tuple owned (string.copy "z"))]
        (cleanup-token (tuple-ref pair 0))))))

(define (main) : i64
  (discharge)
  (+ cleaned (+ (direct) (local))))