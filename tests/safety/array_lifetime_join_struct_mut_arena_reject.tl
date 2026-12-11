;; A nominal's lifetime argument that its declaration uses as a `&mut` region
;; is invariant in its arena region: a holder of a caller `&mut` neither joins
;; nor coerces into a holder of an arena `&mut` (#9089).
(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes r)
  (target (&mut r (__tl_dyn-array i64))))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [items : (__tl_dyn-array i64) (__tl_make-array 1 2)]
      (with-arena
        r
        (let
          [local : (__tl_dyn-array i64) (__tl_make-array 5 6)]
          [holders (array (Holder (&mut local)) (Holder (&mut items)))]
          (__tl_array-push! (deref (array-ref holders 1).target) 3)))
      (with-arena
        r2
        (begin
          (__tl_make-array 9 9 9 9 9 9 9 9)
          0))
      (if (= (array-ref items 2) 3)
        42
        7))))