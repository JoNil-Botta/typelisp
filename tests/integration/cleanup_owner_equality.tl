(import cleanup_equality_model as model)

(define closes : i64
  0)

(define (record-close [n : i64]) : unit
  (+= closes n))

(defstruct Word
  (:cleanup close-word)
  (n i64 (:cleanup record-close) (:opaque)))

(defstruct Wide
  (:cleanup close-wide)
  (first i64 (:cleanup record-close))
  (second i64))

(defenum MaybeWordOwner
  (:cleanup close-maybe-word)
  (SomeWord Word (:owned))
  (NoWord))

(define (same? [x : (& Word)] [y : (& Word)]) : bool
  (= (deref x) (deref y)))

(define (different? [x : (& Word)] [y : (& Word)]) : bool
  (!= (deref x) (deref y)))

(define (wide-same? [x : (& Wide)] [y : (& Wide)]) : bool
  (= (deref x) (deref y)))

(define (wide-second [x : (& Wide)]) : i64
  x.second)

(define (check [x : Word] [y : Word]) : bool
  (let
    [ok
      (let
        [borrow (& x)]
        (and
          (= x x)
          (!= x y)
          (not (!= x x))
          (not (= x y))
          (= x (deref borrow))
          (not (!= (deref borrow) x))
          (same? (& x) (& x))
          (not (different? (& x) (& x)))
          (not (same? (& x) (& y)))
          (different? (& x) (& y))))]
    (close-word x)
    (close-word y)
    ok))

(define (foreign-same? [x : (& model.Owner)] [y : (& model.Owner)]) : bool
  (= (deref x) (deref y)))

(define (foreign-different? [x : (& model.Owner)] [y : (& model.Owner)]) : bool
  (!= (deref x) (deref y)))

(define (check-foreign) : bool
  (let
    [x (model.owner 1)]
    [y (model.owner 1)]
    [ok
      (and
        (model.eq-owner (& x) (& y))
        (foreign-same? (& x) (& x))
        (foreign-different? (& x) (& y))
        (= x x)
        (!= x y)
        (not (foreign-same? (& (model.owner 1)) (& (model.owner 1)))))]
    (model.close-owner x)
    (model.close-owner y)
    ok))

(define (check-loop-local) : bool
  (let
    [x (Word 11)]
    [y (Word 11)]
    [w (Wide 13 17)]
    [z (Wide 13 17)]
    [ok true]
    [i 0]
    (while (< i 3)
      (let
        [bx (& x)]
        [bw (& w)]
        (unless
          (and
            (= x (deref bx))
            (same? bx (& x))
            (same? (& x) (& x))
            (not (same? (& x) (& y)))
            (different? bx (& y))
            (= (wide-second bw) 17)
            (= w (deref bw))
            (wide-same? bw (& w))
            (not (wide-same? (& w) (& z))))
          (set! ok false)))
      (+= i 1))
    (close-word x)
    (close-word y)
    (close-wide w)
    (close-wide z)
    ok))

(define (check-loop-pattern [opt : MaybeWordOwner] [other : Word]) : bool
  (match opt
    [(SomeWord x)
      (let
        [ok true]
        [i 0]
        (while (< i 3)
          (let
            [bx (& x)]
            (unless
              (and
                (= x (deref bx))
                (same? bx (& x))
                (not (same? (& x) (& other)))
                (different? (& x) (& other)))
              (set! ok false)))
          (+= i 1))
        (close-word x)
        (close-word other)
        ok)]
    [(NoWord)
      (close-word other)
      false]))

(define (main) : i64
  (unless (check-foreign) (return 7))
  (unless (check (Word 2) (Word 2)) (return 1))
  (unless (= closes 4) (return 2))
  (when (same? (& (Word 3)) (& (Word 3))) (return 3))
  (unless (= closes 10) (return 4))
  (let
    [x (Wide 5 7)]
    [y (Wide 5 7)]
    [ok
      (and
        (= (wide-second (& x)) 7)
        (= x x)
        (!= x y)
        (wide-same? (& x) (& x))
        (not (wide-same? (& x) (& y))))]
    (close-wide x)
    (close-wide y)
    (unless ok (return 5)))
  (unless (check-loop-local) (return 8))
  (unless (check-loop-pattern (SomeWord (Word 19)) (Word 19)) (return 9))
  (if (= closes 106)
    42
    6))