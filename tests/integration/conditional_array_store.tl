(define (store-ok? [choose : bool]) : bool
  (let
    [original : (Array i64 4) (array 1 2 3 4)]
    [source : (Array i64 4) (array 5 6 7 8)]
    [trace : i64 0]
    (begin
      (set!
        (array-ref
          (if (begin
            (set! trace (+ (* trace 10) 1))
            choose)
            (begin
              (set! trace (+ (* trace 10) 2))
              original)
            (let
              [copy : (Array i64 4)
                (begin
                  (set! trace (+ (* trace 10) 3))
                  source)]
              copy))
          (begin
            (set! trace (+ (* trace 10) 4))
            1))
        (begin
          (set! trace (+ (* trace 10) 5))
          42))
      (and
        (=
          trace
          (if choose
            1245
            1345))
        (=
          (array-ref original 1)
          (if choose
            42
            2))
        (= (array-ref source 1) 6)))))

(define (arena-store-ok? [choose : bool] [items : (Array i64 4)]) : bool
  (begin
    (set!
      (array-ref
        (if choose
          (with-arena r items)
          (let
            [copy : (Array i64 4) items]
            copy))
        0)
      99)
    (=
      (array-ref items 0)
      (if choose
        99
        7))))

(define (main) : i64
  (cond
    [(not (store-ok? true)) 1]
    [(not (store-ok? false)) 2]
    [(not (arena-store-ok? true (array 7 8 9 10))) 3]
    [(not (arena-store-ok? false (array 7 8 9 10))) 4]
    [else 42]))