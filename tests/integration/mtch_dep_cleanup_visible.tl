;; The type-level cleanup a dependency Decls macro declares is visible at the use site (E0201 before).
(import mtch_dep)

(mtch_dep.gen)

(define (main) : i64
  (let
    [s : S (S 3)]
    (close-s s))
  mtch_dep.n)