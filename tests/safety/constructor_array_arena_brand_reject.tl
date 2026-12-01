(import stdlib.arena)

(defstruct Cells
  (:lifetimes cell)
  (items (__tl_dyn-array (& cell i64))))

(define (empty [_arena : (arena.Arena caller)]) : (Cells caller)
  (Cells (__tl_make-array)))

(define (escape [_arena : (arena.Arena caller)]) : (Cells caller)
  (with-arena
    scratch
    (let
      [cell (box (ann 7 : i64))]
      (Cells (__tl_make-array (& (deref cell)))))))

(define (main) : i64
  0)