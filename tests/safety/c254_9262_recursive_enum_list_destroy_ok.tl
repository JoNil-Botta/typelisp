;; #9262 positive: passing a normal recursive lifetime-parameterized enum
;; `(List owner)` containing `(in r String)` (no `Func`) to a helper must
;; short-circuit on the identical `(List, owner)` instantiation without hitting
;; the fail-closed depth cutoff, allowing `(arena.destroy-safe! owner)` cleanly.
(import stdlib.arena)
(import stdlib.string)

(defenum List
  (:lifetimes r)
  (Nil)
  (Cons (in r String) (Box (List r))))

(define (list-total-len [xs : (& a (List r))]) : i64
  (match xs
    [(List.Nil) 0]
    [(List.Cons s rest) (+ (string-length s) (list-total-len (& (deref rest))))]))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [s1 (in-arena owner (string.append "hel" "lo"))]
    [s2 (in-arena owner (string.append "wor" "ld"))]
    [xs (List.Cons s1 (box (List.Cons s2 (box (List.Nil)))))]
    [n (list-total-len (& xs))]
    (arena.destroy-safe! owner)
    (+ n 32)))