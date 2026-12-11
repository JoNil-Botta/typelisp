;; Mutable references are invariant in their referent and arena region at any
;; depth: a `&mut` of caller storage nested in a tuple or array does not join a
;; `&mut` of arena storage, or a growing push would put arena storage into the
;; caller's array (#9089). Array nesting, reversed order.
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
          [rf (array (array (&mut local)) (array (&mut items)))]
          (__tl_array-push! (deref (array-ref (array-ref rf 1) 0)) 3)))
      (with-arena
        r2
        (begin
          (__tl_make-array 9 9 9 9 9 9 9 9)
          0))
      (if (= (array-ref items 2) 3)
        42
        7))))