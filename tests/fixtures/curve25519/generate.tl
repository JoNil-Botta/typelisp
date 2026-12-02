;; Replay the frozen Python oracle inputs independently of the field module.
(import stdlib.byte_buf)
(import stdlib.io)

(include-bin pairs "pairs.in")

(define (prime-digit [i : i64]) : i64
  (cond [(= i 0) 237] [(= i 31) 127] [else 255]))

(define (canonical? [a : (& a (Array i64 32))]) : bool
  (let
    [i : i64 31]
    (while (>= i 0)
      (unless
        (= (array-ref a i) (prime-digit i))
        (return (< (array-ref a i) (prime-digit i))))
      (set! i (- i 1)))
    false))

;; Schoolbook byte columns are bounded by 32*38*255^2. Fold the top bit
;; into byte zero at weight 19. The first fold adds less than 2^25, the
;; second wraps at most once, and the third leaves every digit in range.
(define (reduce! [a : (&mut a (Array i64 32))]) : unit
  (let
    [carry : i64 0]
    [sweep : i64 0]
    (while (< sweep 3)
      (set! carry 0)
      (let
        [i : i64 0]
        (while (< i 32)
          (let
            [v : i64 (+ (array-ref a i) carry)]
            [radix : i64
              (if (= i 31)
                128
                256)]
            (set! (array-ref a i) (% v radix))
            (set! carry (/ v radix)))
          (set! i (+ i 1))))
      (set! (array-ref a 0) (+ (array-ref a 0) (* 19 carry)))
      (set! sweep (+ sweep 1)))
    (unless
      (canonical? (& (deref a)))
      (let
        [i : i64 0]
        (while (< i 32)
          (set! (array-ref a i) (- (array-ref a i) (prime-digit i)))
          (set! i (+ i 1)))))
    unit))

(define (small [n : i64]) : (Array i64 32)
  (let
    [a : (Array i64 32) (make-array i64 32)]
    (set! (array-ref a 0) n)
    (reduce! (&mut a))
    a))

(define (sum [a : (Array i64 32)] [b : (Array i64 32)] [subtract : bool]) : (Array
    i64
    32)
  (let
    [out : (Array i64 32) (make-array i64 32)]
    [i : i64 0]
    (while (< i 32)
      (set!
        (array-ref out i)
        (+
          (array-ref a i)
          (if subtract
            (- (* 2 (prime-digit i)) (array-ref b i))
            (array-ref b i))))
      (set! i (+ i 1)))
    (reduce! (&mut out))
    out))

(define (product [a : (Array i64 32)] [b : (Array i64 32)]) : (Array i64 32)
  (let
    [out : (Array i64 32) (make-array i64 32)]
    [i : i64 0]
    (while (< i 32)
      (let
        [j : i64 0]
        (while (< j 32)
          (let
            [k : i64 (% (+ i j) 32)]
            (set!
              (array-ref out k)
              (+
                (array-ref out k)
                (*
                  (* (array-ref a i) (array-ref b j))
                  (if (>= (+ i j) 32)
                    38
                    1)))))
          (set! j (+ j 1))))
      (set! i (+ i 1)))
    (reduce! (&mut out))
    out))

;; Binary exponentiation for exponents 2^bits - delta.
(define (power [base : (Array i64 32)] [bits : i64] [delta : i64]) : (Array
    i64
    32)
  (let
    [out : (Array i64 32) (small 1)]
    [i : i64 (- bits 1)]
    (while (>= i 0)
      (set! out (product out out))
      (when
        (or (>= i 8) (= (bit-and (shr (- delta 1) i) 1) 0))
        (set! out (product out base)))
      (set! i (- i 1)))
    out))

(define (same? [a : (Array i64 32)] [b : (Array i64 32)]) : bool
  (let
    [i : i64 0]
    (while (< i 32)
      (unless (= (array-ref a i) (array-ref b i)) (return false))
      (set! i (+ i 1)))
    true))

(define (input [offset : i64]) : (Array i64 32)
  (let
    [a : (Array i64 32) (make-array i64 32)]
    [i : i64 0]
    (while (< i 32)
      (set! (array-ref a i) (cast (array-ref pairs (+ offset i)) : i64))
      (set! i (+ i 1)))
    a))

(define (relax [offset : i64]) : (Array i64 32)
  (let
    [out : (Array i64 32) (input offset)]
    (set! (array-ref out 31) (bit-and (array-ref out 31) 127))
    (reduce! (&mut out))
    out))

(define (emit [buf : byte_buf.ByteBuf] [a : (Array i64 32)]) : byte_buf.ByteBuf
  (let
    [i : i64 0]
    (while (< i 32)
      (set! buf (byte_buf.push buf (cast (array-ref a i) : u8)))
      (set! i (+ i 1)))
    buf))

(define (flag [buf : byte_buf.ByteBuf] [value : bool]) : byte_buf.ByteBuf
  (byte_buf.push
    buf
    (cast
      (if value
        1
        0)
      : u8)))

(define (main) : i64
  (unless (= (io.arg-count) 2) (return 2))
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity 34232)]
    [zero : (Array i64 32) (small 0)]
    [correction : (Array i64 32) (power (small 2) 253 5)]
    [i : i64 0]
    (while (< i 88)
      (let
        [x : (Array i64 32) (input (* i 64))]
        [y : (Array i64 32) (input (+ (* i 64) 32))]
        [a : (Array i64 32) (relax (* i 64))]
        [b : (Array i64 32) (relax (+ (* i 64) 32))]
        [ratio : (Array i64 32) (product a (power b 255 21))]
        [root : (Array i64 32) (power ratio 252 2)]
        (unless
          (same? (product root root) ratio)
          (set! root (product root correction)))
        (let
          [success : bool
            (and (not (same? b zero)) (same? (product root root) ratio))]
          (unless success (set! root zero))
          (when
            (= (bit-and (array-ref root 0) 1) 1)
            (set! root (sum zero root true)))
          (set! out (emit out x))
          (set! out (emit out y))
          (set! out (emit out a))
          (set! out (emit out b))
          (set! out (emit out (sum a b false)))
          (set! out (emit out (sum a b true)))
          (set! out (emit out (sum zero a true)))
          (set! out (emit out (product a b)))
          (set! out (emit out (product a a)))
          (set! out (emit out (product a (small 121665))))
          (set! out (emit out (power a 255 21)))
          (set! out (emit out root))
          (set! out (flag out (canonical? (& x))))
          (set! out (flag out (not (same? a zero))))
          (set! out (flag out success))
          (set! out (flag out (same? a b)))
          (set! out (flag out (= (bit-and (array-ref a 0) 1) 1)))))
      (set! i (+ i 1)))
    (io.write-file-status (io.arg 1) (byte_buf.as-bytes (& out)))))