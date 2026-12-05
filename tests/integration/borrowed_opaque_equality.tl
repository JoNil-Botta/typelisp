;; The array makes this two-word opaque struct memory-backed. Built-in
;; equality compares storage identity, including through a dereference.
(defstruct MemoryPair
  (:opaque)
  (first (Array i64 1))
  (second i64))

;; A two-word register group compares both words by value.
(defstruct RegisterPair
  (:opaque)
  (first i64)
  (second i64))

(define (memory-borrowed-equal?
  [left : (& left MemoryPair)]
  [right : (& right MemoryPair)]) : bool
  (= (deref left) (deref right)))

(define (memory-borrowed-unequal?
  [left : (& left MemoryPair)]
  [right : (& right MemoryPair)]) : bool
  (!= (deref left) (deref right)))

(define (memory-value-equal? [left : MemoryPair] [right : MemoryPair]) : bool
  (= left right))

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
    [memory-left : MemoryPair (MemoryPair (array 3) 5)]
    [memory-equal : MemoryPair (MemoryPair (array 3) 5)]
    [memory-different : MemoryPair (MemoryPair (array 3) 6)]
    [register-left : RegisterPair (RegisterPair 3 5)]
    [register-equal : RegisterPair (RegisterPair 3 5)]
    [register-first-differs : RegisterPair (RegisterPair 4 5)]
    [register-second-differs : RegisterPair (RegisterPair 3 6)]
    (cond
      [(memory-value-equal? memory-left memory-equal) 1]
      [(memory-value-equal? memory-left memory-different) 2]
      [(not (memory-borrowed-equal? (& memory-left) (& memory-left))) 3]
      [(memory-borrowed-unequal? (& memory-left) (& memory-left)) 4]
      [(memory-borrowed-equal? (& memory-left) (& memory-equal)) 5]
      [(not (memory-borrowed-unequal? (& memory-left) (& memory-different))) 6]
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