(import stdlib.profile)

(defstruct Small
  (value i64))

(defstruct Pair
  (first i64)
  (second i64))

(defenum Choice
  (Empty)
  (Number i64))

(define stored : Small
  (Small 0))
(define stored-choice : Choice
  Choice.Empty)
(define stored-values : (Array i64 2)
  (array 0 0))
(define stored-pair : (Tuple i64 i64)
  (tuple 0 0))

(define (make-choice [n : i64]) : Choice
  (with-scratch (return (Choice.Number n)))
  Choice.Empty)

(define (make-values [n : i64]) : (Array i64 2)
  (with-scratch (return (array n 0)))
  (array 0 0))

(define (make-pair [n : i64]) : (Tuple i64 i64)
  (with-scratch (return (tuple n 0)))
  (tuple 0 0))

(define (number [c : Choice]) : i64
  (match c
    [Choice.Empty 0]
    [(Choice.Number n) n]))

(define (early [value : i64]) : Small
  (with-scratch (return (Small value)))
  (Small 0))

(define (check-tagged) : bool
  (with-arena
    r
    (let
      [n : (in r i64) 3]
      [local : Small (Small n)]
      [choice : Choice (Choice.Number n)]
      (with-scratch
        (let
          [nested : Small (Small n)]
          [nested-choice : Choice (Choice.Number n)]
          (and
            (= local.value 3)
            (= nested.value 3)
            (match choice
              [Choice.Empty false]
              [(Choice.Number value) (= value 3)])
            (match nested-choice
              [Choice.Empty false]
              [(Choice.Number value) (= value 3)])))))))

(define (check-tagged-assignment) : bool
  (with-arena
    r
    (let
      [n : (in r i64) 3]
      [local : (in r Small) (Small 0)]
      [choice : (in r Choice) (Choice.Empty)]
      (with-scratch (set! local (Small n)) (set! choice (Choice.Number n)))
      (and
        (= local.value 3)
        (match choice
          [Choice.Empty false]
          [(Choice.Number value) (= value 3)])
        (with-arena
          inner
          (let
            [m : (in inner i64) 5]
            [pair : (in inner Pair) (Pair 0 0)]
            (with-scratch (set! pair (Pair n m)))
            (and (= pair.first 3) (= pair.second 5))))))))

(define (main) : i64
  (let
    [local : Small (Small 0)]
    [choice : Choice Choice.Empty]
    [values : (Array i64 2) (array 0 0)]
    [pair : (Tuple i64 i64) (tuple 0 0)]
    [before : i64 (profile.alloc-total)]
    (with-scratch (set! stored (Small 42)))
    (with-scratch (set! local (Small 13)))
    (when (!= local.value 13) (return 4))
    (with-scratch (set! stored-choice (Choice.Number 11)))
    (with-scratch (set! choice (Choice.Number 17)))
    (with-scratch (set! choice (Choice.Empty)))
    (match choice
      [Choice.Empty unit]
      [(Choice.Number _) (return 3)])
    (with-scratch (set! choice (Choice.Number 17)))
    (when (!= (profile.alloc-total) before) (return 1))
    (unless (check-tagged) (return 5))
    (unless (check-tagged-assignment) (return 6))
    (let
      [returned : Small (early 23)]
      [scoped : Small (with-arena phase (Small 31))]
      (with-scratch (set! values (array 3 5)))
      (with-scratch (set! pair (tuple 7 9)))
      (with-scratch (set! stored-values (array 19 0)))
      (with-scratch (set! stored-pair (tuple 29 0)))
      (if (and
        (= (number stored-choice) 11)
        (= (array-ref stored-values 0) 19)
        (= (tuple-ref stored-pair 0) 29)
        (= (array-ref (make-values 37) 0) 37)
        (= (tuple-ref (make-pair 41) 0) 41)
        (= (number (make-choice 43)) 43)
        (= returned.value 23)
        (= scoped.value 31)
        (= (array-ref values 1) 5)
        (= (tuple-ref pair 0) 7)
        (match choice
          [(Choice.Number n) (= n 17)]
          [Choice.Empty false]))
        stored.value
        2))))