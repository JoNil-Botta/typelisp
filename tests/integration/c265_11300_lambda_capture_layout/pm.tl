;; pm.tl - Cross-module aggregate definitions for #11300 lambda capture layout regression.
(import leaf)

(defstruct Span
  (size i64)
  (rva i64))

(defstruct Plan
  (sections (Array Span 4)))

(defstruct Nested
  (head Span)
  (plan Plan)
  (entries (Array leaf.Entry 3))
  (tail i64))

(defstruct Outer
  (nested Nested)
  (pair (Tuple Span leaf.Entry)))

(defenum Choice
  (Empty)
  (One Span)
  (Many (Array Span 4))
  (Deep (Array leaf.Entry 2)))

(defstruct EnumBox
  (items (Array Choice 2))
  (tag i64))

(define (make-outer) : Outer
  (let
    [p (Plan (make-array Span 4))]
    [entries (make-array leaf.Entry 3)]
    (set! (array-ref p.sections 0) (Span 1 11))
    (set! (array-ref p.sections 1) (Span 2 22))
    (set! (array-ref p.sections 2) (Span 3 33))
    (set! (array-ref p.sections 3) (Span 4 44))
    (set! (array-ref entries 0) (leaf.make-entry 101 102 103))
    (set! (array-ref entries 1) (leaf.make-entry 201 202 203))
    (set! (array-ref entries 2) (leaf.make-entry 301 302 303))
    (Outer
      (Nested (Span 5 55) p entries 77)
      (tuple (Span 6 66) (leaf.make-entry 401 402 403)))))

(define (make-choice-many) : Choice
  (let
    [arr (make-array Span 4)]
    (set! (array-ref arr 1) (Span 10 110))
    (set! (array-ref arr 2) (Span 20 220))
    (set! (array-ref arr 3) (Span 30 330))
    (Choice.Many arr)))

(define (make-choice-deep) : Choice
  (let
    [arr (make-array leaf.Entry 2)]
    (set! (array-ref arr 0) (leaf.make-entry 11 12 13))
    (set! (array-ref arr 1) (leaf.make-entry 21 22 23))
    (Choice.Deep arr)))

(define (make-enum-box) : EnumBox
  (let
    [items (make-array Choice 2)]
    (set! (array-ref items 0) (make-choice-many))
    (set! (array-ref items 1) (make-choice-deep))
    (EnumBox items 99)))

(define (choice-read [c : Choice] [i : i64]) : i64
  (match c
    [(Choice.Empty) 0]
    [(Choice.One s) (+ s.size s.rva)]
    [(Choice.Many arr) (+ (array-ref arr i).size (array-ref arr i).rva)]
    [(Choice.Deep arr) (+ (array-ref arr i).a (array-ref arr i).c)]))