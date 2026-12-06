(define (consume [_xs : (Array String 1)]) : unit
  unit)

(define (store [choose : bool] [move-first : bool]) : unit
  (let
    [original : (Array String 1) (array "a")]
    [source : (Array String 1) (array "b")]
    (begin
      (when move-first (consume source))
      (set!
        (array-ref
          (if choose
            original
            (let
              [copy : (Array String 1) source]
              copy))
          0)
        "c"))))

(define (main) : i64
  (begin
    (store false true)
    0))