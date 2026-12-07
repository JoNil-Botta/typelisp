;; A dependency Decls macro whose type-level cleanup is used inside its own output compiles (aborted before).
(import mtch_dep)

(mtch_dep.gen-with-drop)

(define (main) : i64
  (drop-t (T 4))
  mtch_dep.n)