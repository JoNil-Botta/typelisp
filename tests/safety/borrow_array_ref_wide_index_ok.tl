;; Borrowed ArrayRef indices expect i64, so wide integer literals fit.
(define (borrow-shared [arr : (& a (Array i64 1))]) : i64
  (deref (& (array-ref arr 3000000000))))

(define (borrow-mut [arr : (&mut a (Array i64 1))]) : unit
  (let
    [slot (&mut (array-ref arr 3000000000))]
    (set! (deref slot) 3000000000)))

(define (addr-of-elem [arr : (Array i64 1)]) : (MutPtr i64)
  (unsafe
    (ptr-addr-of (array-ref arr 3000000000))))

(define (slice-and-ref-i32-binop [arr : (& a (Array i64 2))] [divisor : i32]) : i64
  (+
    (array-ref (slice-view arr (+ (- 10000 9999) (/ 83 divisor)) 1) 0)
    (array-ref arr (+ (- 10000 9999) (/ 83 divisor)))))

(define (main) : i64
  (let
    [arr : (Array i64 1) (array 42)]
    [pair : (Array i64 2) (array 7 11)]
    (if false
      (begin
        (borrow-mut (&mut arr))
        (let
          [_ (addr-of-elem arr)]
          (+ (slice-and-ref-i32-binop (& pair) 84) (borrow-shared (& arr)))))
      (array-ref arr 0))))