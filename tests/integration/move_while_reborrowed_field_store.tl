;; #10291 accepted twin: the parameter is stored in a field after the
;; reborrow's last use.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut r i64)] [h : (&mut (Holder r))]) : i64
  (let
    [inner (&mut (deref x))]
    [_set : unit (set! (deref inner) 2)]
    [seen : i64 (deref inner)]
    (set! h.slot x)
    (set! (deref h.slot) (+ seen 40))
    (deref h.slot)))

(define (wrap [x : (&mut r i64)] [y : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder y)]
    (exercise x (&mut h))))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (wrap (&mut first) (&mut second))))