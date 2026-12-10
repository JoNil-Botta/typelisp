;; #9262 positive: passing a normal recursive lifetime-parameterized enum
;; `(Tree owner)` containing `(in r String)` (no `Func`) to a helper must
;; short-circuit on the identical `(Tree, owner)` instantiation without hitting
;; the fail-closed depth cutoff, allowing `(arena.destroy-safe! owner)` cleanly.
(import stdlib.arena)
(import stdlib.string)

(defenum Tree
  (:lifetimes r)
  (Leaf (in r String))
  (Branch (Box (Tree r)) (Box (Tree r))))

(define (tree-total-len [t : (& a (Tree r))]) : i64
  (match t
    [(Tree.Leaf s) (string-length s)]
    [(Tree.Branch left right)
      (+ (tree-total-len (& (deref left))) (tree-total-len (& (deref right))))]))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [s1 (in-arena owner (string.append "hel" "lo"))]
    [s2 (in-arena owner (string.append "wor" "ld"))]
    [t (Tree.Branch (box (Tree.Leaf s1)) (box (Tree.Leaf s2)))]
    [n (tree-total-len (& t))]
    (arena.destroy-safe! owner)
    (+ n 32)))