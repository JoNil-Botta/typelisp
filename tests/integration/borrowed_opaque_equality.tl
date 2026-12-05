(define closed-total : i64
  0)

(define (record-close [value : i64]) : unit
  (+= closed-total value))

(defstruct MemoryOwner
  (:opaque)
  (:cleanup close-owner)
  (first (Array i64 1))
  (second i64 (:cleanup record-close)))

(defstruct PlainPair
  (first (Array i64 1))
  (second i64))

;; A two-word register group compares both words by value.
(defstruct RegisterPair
  (:opaque)
  (first i64)
  (second i64))

(define (owner-equal?
  [left : (& left MemoryOwner)]
  [right : (& right MemoryOwner)]) : bool
  (= (deref left) (deref right)))

(define (owner-unequal?
  [left : (& left MemoryOwner)]
  [right : (& right MemoryOwner)]) : bool
  (!= (deref left) (deref right)))

(define (plain-equal? [left : PlainPair] [right : PlainPair]) : bool
  (= left right))

(define (plain-field-write?) : bool
  (let
    [value : PlainPair (PlainPair (array 8) 12)]
    (and
      (not
        (=
          value
          (begin
            (set! value.second 13)
            value)))
      (!=
        value
        (begin
          (set! value.second 14)
          value)))))

(define (check-owner-equality) : i64
  (let
    [left : MemoryOwner (MemoryOwner (array 3) 5)]
    [same-fields : MemoryOwner (MemoryOwner (array 3) 5)]
    [different-fields : MemoryOwner (MemoryOwner (array 3) 6)]
    [result : i64
      (cond
        [(not (owner-equal? (& left) (& left))) 3]
        [(owner-unequal? (& left) (& left)) 4]
        [(owner-equal? (& left) (& same-fields)) 5]
        [(not (owner-unequal? (& left) (& same-fields))) 6]
        [(owner-equal? (& left) (& different-fields)) 15]
        [(not (owner-unequal? (& left) (& different-fields))) 16]
        [else 0])]
    (close-owner left)
    (close-owner same-fields)
    (close-owner different-fields)
    result))

(define (register-borrowed-equal?
  [left : (& left RegisterPair)]
  [right : (& right RegisterPair)]) : bool
  (= (deref left) (deref right)))

(define (register-borrowed-unequal?
  [left : (& left RegisterPair)]
  [right : (& right RegisterPair)]) : bool
  (!= (deref left) (deref right)))

(define (register-value-equal? [left : RegisterPair] [right : RegisterPair]) : bool
  (= left right))

(define (main) : i64
  (let
    [plain-left : PlainPair (PlainPair (array 3) 5)]
    [plain-different-fields : PlainPair (PlainPair (array 3) 6)]
    [owner-result : i64 (check-owner-equality)]
    [register-left : RegisterPair (RegisterPair 3 5)]
    [register-equal : RegisterPair (RegisterPair 3 5)]
    [register-first-differs : RegisterPair (RegisterPair 4 5)]
    [register-second-differs : RegisterPair (RegisterPair 3 6)]
    (cond
      [(plain-equal? plain-left plain-different-fields) 2]
      [(not (plain-field-write?)) 14]
      [(!= owner-result 0) owner-result]
      [(!= closed-total 16) 17]
      [(not (register-value-equal? register-left register-equal)) 7]
      [(register-value-equal? register-left register-first-differs) 8]
      [(register-value-equal? register-left register-second-differs) 9]
      [(not (register-borrowed-equal? (& register-left) (& register-left))) 10]
      [(not (register-borrowed-equal? (& register-left) (& register-equal))) 11]
      [(register-borrowed-equal? (& register-left) (& register-first-differs))
        12]
      [(not
          (register-borrowed-unequal?
            (& register-left)
            (& register-second-differs)))
        13]
      [else 42])))