;; Expected exit 42 at --opt-level 0, 1, 2 and s.
;; A raw aggregate read is a value, including when a following store overlaps
;; the source. Check every word against its original index, including guards.
(import stdlib.iterator)

(defstruct Triple
  (a i32)
  (b i32)
  (c i32))

(defstruct Record
  (head i32)
  (tail Triple))

(defmacro (copy-value [dst : Expr] [src : Expr] [item : Expr]) : Expr
  `(ptr-write!
    (ptr-cast ,dst : (MutPtr ,item))
    (ptr-read (ptr-cast ,src : (Ptr ,item)))))

(define (check [n : i64] [from : i64] [to : i64]) : bool
  (let
    [words : (Array i32 92) (make-array i32 92)]
    (for [i (iterator.range 0 (length words))]
      (set! (array-ref words i) (cast i : i32)))
    (unsafe
      (let
        [p (ptr-cast (ptr-addr-of words) : (MutPtr i32))]
        [src (ptr-offset p from)]
        [dst (ptr-offset p to)]
        (cond
          [(= n 2) (copy-value dst src (Array i32 2))]
          [(= n 3) (copy-value dst src Triple)]
          [(= n 4) (copy-value dst src (Array i32 4))]
          [(= n 5) (copy-value dst src (Array i32 5))]
          [(= n 6) (copy-value dst src (Array i32 6))]
          [(= n 16) (copy-value dst src (Array i32 16))]
          [(= n 44) (copy-value dst src (Array i32 44))]
          [(= n 45) (copy-value dst src (Array i32 45))]
          [else (return false)])))
    (for [i (iterator.range 0 (length words))]
      (let
        [expected
          (if (and (>= i to) (< i (+ to n)))
            (+ from (- i to))
            i)]
        (unless (= (cast (array-ref words i) : i64) expected) (return false))))
    true))

(define (wrapped [delay : bool]) : i64
  (let
    [words : (Array i32 5) (array 1 2 3 4 5)]
    (unsafe
      (let
        [p (ptr-cast (ptr-addr-of words) : (MutPtr i32))]
        [dst (ptr-cast (ptr-offset p 2) : (MutPtr Triple))]
        [src (ptr-cast (ptr-offset p 1) : (Ptr Triple))]
        (ptr-write!
          dst
          (if delay
            (let
              [saved (ptr-read src)]
              (ptr-write! (ptr-offset p 3) 99)
              saved)
            (ptr-read (ptr-cast p : (Ptr Record))).tail))
        (cast (ptr-read (ptr-offset p 4)) : i64)))))

(define (array-data-overlap) : bool
  (let
    [buf : (Array (Array i32 5) 2) (array (array 1 2 3 4 5) (array 6 7 8 9 10))]
    (unsafe
      (let
        [p (ptr-cast (__tl_array-data buf) : (MutPtr i32))]
        (ptr-write!
          (ptr-cast (ptr-offset p 1) : (MutPtr (Array i32 5)))
          (array-ref buf 0))))
    (let
      [first (array-ref buf 0)]
      [second (array-ref buf 1)]
      (and
        (= (array-ref first 0) 1)
        (= (array-ref first 1) 1)
        (= (array-ref first 2) 2)
        (= (array-ref first 3) 3)
        (= (array-ref first 4) 4)
        (= (array-ref second 0) 5)
        (= (array-ref second 1) 7)))))

(define (array-data-deref-overlap) : bool
  (let
    [buf : (Array (Array i32 5) 2) (array (array 1 2 3 4 5) (array 6 7 8 9 10))]
    [r (& buf)]
    (unsafe
      (let
        [p (ptr-cast (__tl_array-data (deref r)) : (MutPtr i32))]
        (ptr-write!
          (ptr-cast (ptr-offset p 1) : (MutPtr (Array i32 5)))
          (array-ref buf 0))))
    (let
      [first (array-ref buf 0)]
      [second (array-ref buf 1)]
      (and
        (= (array-ref first 0) 1)
        (= (array-ref first 1) 1)
        (= (array-ref first 2) 2)
        (= (array-ref first 3) 3)
        (= (array-ref first 4) 4)
        (= (array-ref second 0) 5)
        (= (array-ref second 1) 7)))))

(define (array-data-let-alias) : bool
  (let
    [words : (Array i32 5) (array 10 20 30 40 50)]
    [saved : (Array i32 5) words]
    (unsafe
      (ptr-write! (__tl_array-data words) (cast 99 : i32)))
    (and
      (= (array-ref saved 0) 10)
      (= (array-ref saved 4) 50)
      (= (array-ref words 0) 99))))

(define (take-array-first [a : (Array i32 5)] [b : i32]) : i64
  (+ (cast (array-ref a 0) : i64) (cast b : i64)))

(define (array-data-call-arg-snapshot) : bool
  (let
    [words : (Array i32 5) (array 10 20 30 40 50)]
    (=
      (take-array-first
        words
        (unsafe
          (let
            [p (__tl_array-data words)]
            (ptr-write! p (cast 99 : i32))
            (cast 5 : i32))))
      15)))

(define (clobber-ptr [p : (MutPtr i32)]) : unit
  (unsafe
    (ptr-write! p (cast 77 : i32))
    (ptr-write! (ptr-offset p 1) (cast 88 : i32))
    (ptr-write! (ptr-offset p 2) (cast 99 : i32))))

(define (with-cleanup-let) : bool
  (let
    [words : (Array i32 5) (array 1 2 3 4 5)]
    [p : (MutPtr i32)
      (unsafe
        (ptr-cast (ptr-addr-of words) : (MutPtr i32)))]
    [got : (Array i32 5)
      (with
        ([_guard p clobber-ptr])
        (unsafe
          (ptr-read (ptr-cast p : (Ptr (Array i32 5))))))]
    (and
      (= (array-ref got 0) 1)
      (= (array-ref got 1) 2)
      (= (array-ref got 2) 3)
      (= (array-ref got 3) 4)
      (= (array-ref got 4) 5)
      (= (array-ref words 0) 77))))

(define (with-cleanup-ptr-write) : bool
  (let
    [words : (Array i32 5) (array 1 2 3 4 5)]
    [out : (Array i32 5) (array 0 0 0 0 0)]
    (unsafe
      (let
        [src (ptr-cast (ptr-addr-of words) : (MutPtr i32))]
        [dst (ptr-cast (ptr-addr-of out) : (MutPtr (Array i32 5)))]
        (ptr-write!
          dst
          (with
            ([_guard src clobber-ptr])
            (ptr-read (ptr-cast src : (Ptr (Array i32 5))))))))
    (and
      (= (array-ref out 0) 1)
      (= (array-ref out 1) 2)
      (= (array-ref out 2) 3)
      (= (array-ref out 3) 4)
      (= (array-ref out 4) 5)
      (= (array-ref words 0) 77))))

(define (arena-clobber-region) : i64
  (with-arena
    r2
    (let
      [junk : (__tl_dyn-array i32) (__tl_make-array i32 32)]
      (for [i (iterator.range 0 32)]
        (set! (array-ref junk i) (cast 999 : i32)))
      (cast (array-ref junk 0) : i64))))

(define (with-arena-ptr-read) : bool
  (let
    [got : (Array i32 5)
      (with-arena
        r
        (let
          [buf : (__tl_dyn-array i32) (__tl_make-array i32 8)]
          (for [i (iterator.range 0 8)]
            (set! (array-ref buf i) (cast (+ i 11) : i32)))
          (unsafe
            (ptr-read (ptr-cast (__tl_array-data buf) : (Ptr (Array i32 5)))))))]
    [clobbered : i64 (arena-clobber-region)]
    (and
      (= clobbered 999)
      (= (array-ref got 0) 11)
      (= (array-ref got 1) 12)
      (= (array-ref got 2) 13)
      (= (array-ref got 3) 14)
      (= (array-ref got 4) 15))))

(define (with-cleanup-mixed-if [choose-read : bool]) : bool
  (let
    [words : (Array i32 5) (array 1 2 3 4 5)]
    [src : (MutPtr i32)
      (unsafe
        (ptr-cast (ptr-addr-of words) : (MutPtr i32)))]
    [got : (Array i32 5)
      (with
        ([_guard src clobber-ptr])
        (if choose-read
          (unsafe
            (ptr-read (ptr-cast src : (Ptr (Array i32 5)))))
          (array 10 20 30 40 50)))]
    (and
      (= (array-ref words 0) 77)
      (if choose-read
        (and
          (= (array-ref got 0) 1)
          (= (array-ref got 1) 2)
          (= (array-ref got 2) 3)
          (= (array-ref got 3) 4)
          (= (array-ref got 4) 5))
        (and
          (= (array-ref got 0) 10)
          (= (array-ref got 1) 20)
          (= (array-ref got 2) 30)
          (= (array-ref got 3) 40)
          (= (array-ref got 4) 50))))))

(define (with-arena-ptr-read-call) : bool
  (=
    (take-array-first
      (with-arena
        r
        (let
          [buf : (__tl_dyn-array i32) (__tl_make-array i32 8)]
          (for [i (iterator.range 0 8)]
            (set! (array-ref buf i) (cast (+ i 11) : i32)))
          (unsafe
            (ptr-read (ptr-cast (__tl_array-data buf) : (Ptr (Array i32 5)))))))
      (cast (arena-clobber-region) : i32))
    1010))

(define (main) : i64
  (let
    [sizes : (Array i64 8) (array 2 3 4 5 6 16 44 45)]
    (for [size (& sizes)]
      (let
        [n (deref size)]
        (unless
          (and (check n 1 2) (check n 2 1) (check n 1 1) (check n 1 (+ n 1)))
          (return n))))
    (unless (and (= (wrapped false) 4) (= (wrapped true) 4)) (return 1))
    (unless (array-data-overlap) (return 2))
    (unless (array-data-deref-overlap) (return 3))
    (unless (array-data-let-alias) (return 4))
    (unless (array-data-call-arg-snapshot) (return 5))
    (unless (with-cleanup-let) (return 6))
    (unless (with-cleanup-ptr-write) (return 7))
    (unless (with-arena-ptr-read) (return 8))
    (unless (with-arena-ptr-read-call) (return 9))
    (unless
      (and (with-cleanup-mixed-if true) (with-cleanup-mixed-if false))
      (return 10))
    42))