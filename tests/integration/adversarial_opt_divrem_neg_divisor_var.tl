;; #7063 red-team control: i16 division and remainder by a negative variable divisor at i16 min and max.
(define (f [x : i16] [d : i16]) : i64
  (+ (cast (/ x d) : i64) (* 1000 (cast (% x d) : i64))))

(define (checksum) : i64
  (let
    [v : (Array i16 3) (array -32768 32767 -7)]
    (+
      (f (array-ref v 0) (cast -2 : i16))
      (f (array-ref v 1) (cast -8 : i16))
      (f (array-ref v 2) (cast 4 : i16)))))

;; Exit with the checksum reduced into 0..255 so every host reports the same status.
(define (main) : i64
  (% (+ (% (checksum) 256) 256) 256))