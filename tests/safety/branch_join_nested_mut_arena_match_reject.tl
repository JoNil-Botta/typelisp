;; Mutable references are invariant in their referent and arena region at any
;; depth: a `&mut` of caller storage nested in a tuple or array does not join a
;; `&mut` of arena storage, or a growing push would put arena storage into the
;; caller's array (#9089). Here the join is a `match`.
(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [items : (__tl_dyn-array i64) (__tl_make-array 1 2)]
      (with-arena
        r
        (let
          [local : (__tl_dyn-array i64) (__tl_make-array 5 6)]
          [rf
            (match (array-ref items 0)
              [1 (tuple (&mut items))]
              [_ (tuple (&mut local))])]
          (__tl_array-push! (deref (tuple-ref rf 0)) 3)))
      (with-arena
        r2
        (begin
          (__tl_make-array 9 9 9 9 9 9 9 9)
          0))
      (if (= (array-ref items 2) 3)
        42
        7))))