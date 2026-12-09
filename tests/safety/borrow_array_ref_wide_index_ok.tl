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

(define (main) : i64
  (let
    [arr : (Array i64 1) (array 42)]
    (if false
      (begin
        (borrow-mut (&mut arr))
        (let
          [_ (addr-of-elem arr)]
          (borrow-shared (& arr))))
      (array-ref arr 0))))