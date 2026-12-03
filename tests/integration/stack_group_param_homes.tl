(import stdlib.iterator)

;; Two-word parameters past the internal argument registers arrive in the
;; caller's stack-argument area on SysV and Win64. A read-only one is read in
;; place; one that is reassigned, mutably borrowed, field-written or forwarded
;; through a tail call keeps a private home, so the caller's area is never
;; written. Recursion keeps each function an emitted boundary.
(defstruct Span
  (lo i64)
  (hi i64))

(define (sum-view
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [view : (& (Slice i64))]
  [scale : i64]) : i64
  (if (< scale 0)
    (+ 1 (sum-view a b c d e f view (+ scale 1)))
    (let
      [total : i64 (+ a (+ b (+ c (+ d (+ e f)))))]
      (for [i (iterator.range 0 (length view))]
        (set! total (+ total (* scale (array-ref view i)))))
      total)))

;; The same reader in a cold function, whose frame may be anchored at %rbp.
(define (sum-view-cold
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [view : (& (Slice i64))]
  [scale : i64])
  (:cold) : i64
  (if (< scale 0)
    (+ 1 (sum-view-cold a b c d e f view (+ scale 1)))
    (let
      [total : i64 (+ a (+ b (+ c (+ d (+ e f)))))]
      (for [i (iterator.range 0 (length view))]
        (set! total (+ total (* scale (array-ref view i)))))
      (+ total (sum-view a b c d e f view 1)))))

;; A cold reader that keeps more values live across its calls than there are
;; callee-saved registers, so its spill slots anchor the frame at %rbp.
(define (wide-view-cold
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [view : (& (Slice i64))]
  [scale : i64])
  (:cold) : i64
  (if (< scale 0)
    (+ 1 (wide-view-cold a b c d e f view (+ scale 1)))
    (let
      [lo : i64 (array-ref view 0)]
      [hi : i64 (array-ref view (- (length view) 1))]
      [first : i64 (sum-view a b c d e f view scale)]
      [second : i64 (sum-view f e d c b a view lo)]
      [third : i64 (sum-view b c d e f a view hi)]
      (+
        (* a first)
        (+
          (* b second)
          (+
            (* c third)
            (+ (* d lo) (+ (* e hi) (+ f (* scale (length view)))))))))))

(define (reassigned
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [view : (& r (Slice i64))]
  [other : (& r (Slice i64))]
  [flag : i64]) : i64
  (if (< flag 0)
    (+ 1 (reassigned a b c d e view other (+ flag 1)))
    (let
      [first : i64 (array-ref view 0)]
      (when (> flag 0) (set! view other))
      (+ (* 100 first) (+ (* 10 (array-ref view 0)) (length view))))))

(define (bump-span [slot : (&mut Span)] [by : i64]) : unit
  (set! slot.lo (+ slot.lo by)))

(define (borrowed
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [span : Span]
  [flag : i64]) : i64
  (if (< flag 0)
    (+ 1 (borrowed a b c d e span (+ flag 1)))
    (let
      [first : i64 span.lo]
      (bump-span (&mut span) flag)
      (+ (* 100 first) (+ (* 10 span.lo) span.hi)))))

(define (field-written
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [span : Span]
  [flag : i64]) : i64
  (if (< flag 0)
    (+ 1 (field-written a b c d e span (+ flag 1)))
    (let
      [lo : i64 span.lo]
      (set! span.hi (+ span.hi flag))
      (+ (* 100 lo) (+ span.lo span.hi)))))

(define (tail-sum
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [view : (& r (Slice i64))]
  [other : (& r (Slice i64))]
  [depth : i64]
  [acc : i64]) : i64
  (if (<= depth 0)
    (+ acc (+ (array-ref view 0) (length view)))
    (tail-sum
      b
      a
      c
      d
      e
      other
      view
      (- depth 1)
      (+ (* acc 10) (array-ref view 0)))))

(define (main) : i32
  (let
    [xs : (Array i64 3) (array 1 2 3)]
    [ys : (Array i64 2) (array 7 9)]
    [span : Span (Span 4 6)]
    [ok : bool true]
    (unless (= (sum-view 1 2 3 4 5 6 (& xs) 2) 33) (set! ok false))
    (unless (= (sum-view 1 2 3 4 5 6 (& xs) -1) 22) (set! ok false))
    (unless (= (sum-view-cold 1 2 3 4 5 6 (& xs) -1) 49) (set! ok false))
    (unless (= (wide-view-cold 1 2 3 4 5 6 (& xs) -1) 218) (set! ok false))
    (unless (= (reassigned 0 0 0 0 0 (& xs) (& ys) 1) 172) (set! ok false))
    (unless (= (reassigned 0 0 0 0 0 (& xs) (& ys) 0) 113) (set! ok false))
    (unless (= (borrowed 0 0 0 0 0 span 5) 496) (set! ok false))
    (unless (= (borrowed 0 0 0 0 0 span -1) 447) (set! ok false))
    (unless (= (field-written 0 0 0 0 0 span 3) 413) (set! ok false))
    (unless (= span.hi 6) (set! ok false))
    (unless (= (tail-sum 0 0 0 0 0 (& xs) (& ys) 3 0) 180) (set! ok false))
    (if ok
      42
      1)))