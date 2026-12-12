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

(define (main) : i64
  (let
    [sizes : (Array i64 8) (array 2 3 4 5 6 16 44 45)]
    (for [size (& sizes)]
      (let
        [n (deref size)]
        (unless
          (and (check n 1 2) (check n 2 1) (check n 1 1) (check n 1 (+ n 1)))
          (return n))))
    (if (and (= (wrapped false) 4) (= (wrapped true) 4))
      42
      1)))