;; #10291 accepted twin: a tuple holding a `&mut`, and one slot of it, move
;; after the last use of a reborrow of the slot's referent.
(define (whole [t : (Tuple (&mut r i64) i64)]) : i64
  (let
    [inner (&mut (deref (tuple-ref t 0)))]
    [_set : unit (set! (deref inner) 20)]
    [alias t]
    (set!
      (deref (tuple-ref alias 0))
      (+ (deref (tuple-ref alias 0)) (tuple-ref alias 1)))
    (deref (tuple-ref alias 0))))

(define (slot [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [t (tuple x y)]
    [inner (&mut (deref (tuple-ref t 0)))]
    [_set : unit (set! (deref inner) 20)]
    [alias (tuple-ref t 0)]
    (set! (deref alias) (+ (deref alias) 1))
    (deref alias)))

(define (exercise [x : (&mut r i64)] [y : (&mut r i64)] [z : (&mut r i64)]) : i64
  (+ (whole (tuple x 1)) (slot y z)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    [third : i64 0]
    (exercise (&mut first) (&mut second) (&mut third))))