;; #7063 red-team control: A fill loop of i16 -1 and of 258 over sub-ranges writes exactly those elements.
(define (fill [a : (&mut (Array i16 9))] [v : i16] [lo : i64] [hi : i64]) : unit
  (let
    [i : i64 lo]
    (while (< i hi)
      (set! (array-ref a i) v)
      (set! i (+ i 1)))))

(define (checksum) : i64
  (let
    [a : (Array i16 9) (make-array i16 9)]
    [i : i64 0]
    [s : i64 0]
    (fill (&mut a) -1 2 7)
    (fill (&mut a) 258 6 8)
    (while (< i 9)
      (set! s (+ (* s 5) (cast (array-ref a i) : i64)))
      (set! i (+ i 1)))
    (% s 251)))

;; Exit with the checksum reduced into 0..255 so every host reports the same status.
(define (main) : i64
  (% (+ (% (checksum) 256) 256) 256))