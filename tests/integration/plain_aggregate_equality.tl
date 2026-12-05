(import stdlib.math)
(import plain_equality_model as model)

;; Payload type names belong to the imported enum's module.
(defstruct Payload
  (ignored bool))

(defstruct Triple
  (first i64)
  (second i64)
  (third i64))

(defstruct Padded
  (small u8)
  (large i64))

(defstruct Packed
  (first f32)
  (second f32)
  (third i64))

(defstruct Floats
  (low f32)
  (high f32))

(defenum MaybeWord
  (Word i64)
  (Missing))

(defenum Choice
  (Empty)
  (Small u8)
  (Large Triple))

(define calls : i64
  0)

(define (operand [n : i64]) : Triple
  (set! calls (+ (* calls 10) n))
  (Triple 1 2 3))

(define (eq-triple [a : (& Triple)] [b : (& Triple)]) : bool
  (= a.first b.first))

(define (same? [a : Triple] [b : Triple]) : bool
  (= a b))

(define (same-choice? [a : (& Choice)] [b : (& Choice)]) : bool
  (= (deref a) (deref b)))

(define (packed-different? [a : Packed] [b : Packed]) : bool
  (!= a b))

(define (main) : i64
  (let
    [left (Triple 1 2 3)]
    [right (Triple 1 2 3)]
    [a (Padded 2 3)]
    [b (Padded 2 3)]
    [small : Choice (Small 9)]
    [other : Choice (Small 9)]
    [nan (math.f32-from-bits 0x7fc00001)]
    [negative-zero (math.f32-from-bits 0x80000000)]
    [zero (math.f32-from-bits 0)]
    [wide-nan (math.f64-from-bits 0x7ff8000000000001)]
    (unless (eq-triple (& left) (& (Triple 1 2 4))) (return 26))
    (unless (same? left right) (return 1))
    (when (same? left (Triple 1 2 4)) (return 2))
    (unless
      (=
        left
        (begin
          (set! left.third 3)
          left))
      (return 3))
    (unless
      (!=
        left
        (begin
          (set! left.third 4)
          left))
      (return 4))
    (unless (= (operand 1) (operand 2)) (return 5))
    (unless (= calls 12) (return 6))
    (unsafe
      (ptr-write! (ptr-offset (ptr-cast (ptr-addr-of a) : (MutPtr u8)) 1) 23)
      (ptr-write! (ptr-offset (ptr-cast (ptr-addr-of b) : (MutPtr u8)) 1) 45)
      (ptr-write!
        (ptr-offset (ptr-cast (ptr-addr-of small) : (MutPtr u8)) 16)
        23)
      (ptr-write!
        (ptr-offset (ptr-cast (ptr-addr-of other) : (MutPtr u8)) 16)
        45))
    (unless (= a b) (return 7))
    (unless (same-choice? (& small) (& other)) (return 8))
    (when (= small (Empty)) (return 9))
    (when (= (Large left) (Large right)) (return 10))
    (when (= small (Small 8)) (return 11))
    (unless
      (= (array (tuple 7 a) (tuple 8 b)) (array (tuple 7 b) (tuple 8 a)))
      (return 12))
    (when
      (= (array (tuple 7 a) (tuple 8 b)) (array (tuple 7 a) (tuple 9 b)))
      (return 13))
    (when
      (packed-different?
        (Packed zero negative-zero 1)
        (Packed negative-zero zero 1))
      (return 14))
    (unless
      (packed-different? (Packed nan zero 1) (Packed nan zero 1))
      (return 15))
    (unless
      (packed-different? (Packed zero nan 1) (Packed zero nan 1))
      (return 16))
    (when (= (array wide-nan) (array wide-nan)) (return 17))
    (unless (= (model.wrap 3) (model.wrap 3)) (return 18))
    (when (= (model.wrap 3) (model.wrap 4)) (return 19))
    (let
      [x : MaybeWord (Missing)]
      [y : MaybeWord (Missing)]
      [z (math.f64-from-bits 0x8000000000000000)]
      (unsafe
        (ptr-write! (ptr-offset (ptr-cast (ptr-addr-of x) : (MutPtr i64)) 1) 7)
        (ptr-write! (ptr-offset (ptr-cast (ptr-addr-of y) : (MutPtr i64)) 1) 8))
      (unless (= x y) (return 20))
      (when (= (Word 1) (Word 2)) (return 21))
      (unless
        (= (Floats zero negative-zero) (Floats negative-zero zero))
        (return 22))
      (when (= (Floats zero nan) (Floats zero nan)) (return 23))
      (unless (= (tuple true 'x' unit z) (tuple true 'x' unit 0.0)) (return 24))
      (when (= (tuple true 'x' unit z) (tuple true 'y' unit z)) (return 25)))
    42))