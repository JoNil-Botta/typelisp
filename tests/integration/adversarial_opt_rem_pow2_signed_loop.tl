;; #7063 red-team control: Signed % 8, / 4 and i8 % 16 over negative induction values truncate toward zero.
(define (f [lo : i64] [hi : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 lo]
    (while (< i hi)
      (set!
        s
        (+
          (* s 3)
          (% i 8)
          (/ i 4)
          (cast (% (cast i : i8) (cast 16 : i8)) : i64)))
      (set! i (+ i 1)))
    s))

(define (checksum) : i64
  (% (f -20 7) 251))

;; Exit with the checksum reduced into 0..255 so every host reports the same status.
(define (main) : i64
  (% (+ (% (checksum) 256) 256) 256))