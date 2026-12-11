;; A `&mut` of caller storage does not coerce into an arena region: a growing
;; push through it would put arena storage into the caller's array (#9089).
(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [items : (__tl_dyn-array i64) (__tl_make-array 1 2)]
      (with-arena
        r
        (let
          [targets : (Array (&mut r (__tl_dyn-array i64)) 1)
            (array (&mut items))]
          (__tl_array-push! (deref (array-ref targets 0)) 3)))
      (with-arena
        r2
        (begin
          (__tl_make-array 9 9 9 9 9 9 9 9)
          0))
      (if (= (array-ref items 2) 3)
        42
        7))))