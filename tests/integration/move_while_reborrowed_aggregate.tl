;; #10291 accepted twin: a struct holding a `&mut`, and the field itself, move
;; after the last use of a reborrow of the field's referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (whole [h : (Holder r)]) : i64
  (let
    [inner (&mut (deref h.slot))]
    [_set : unit (set! (deref inner) 20)]
    [alias h]
    (set! (deref alias.slot) (+ (deref alias.slot) 1))
    (deref alias.slot)))

(define (field [h : (Holder r)]) : i64
  (let
    [inner (&mut (deref h.slot))]
    [_set : unit (set! (deref inner) 20)]
    [alias h.slot]
    (set! (deref alias) (+ (deref alias) 1))
    (deref alias)))

(define (exercise [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (+ (whole (Holder x)) (field (Holder y))))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (exercise (&mut first) (&mut second))))