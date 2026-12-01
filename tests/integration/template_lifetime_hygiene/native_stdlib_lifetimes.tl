;; Natively expanded stdlib macros (embedded TLCI templates) whose templates
;; bind their own lifetime names, and a caller lifetime inside an operand of
;; one, keep their meaning now that template lifetimes carry a template mark
;; (#9722): `eq.gen` binds `left`/`right`, `hash.gen` binds `value`, and the
;; generated deque's `slots` returns `(& q ...)` tied to its parameter `q`.
(import stdlib.eq)
(import stdlib.hash)
(import stdlib.queue)
(import (queue.deque i64) as ints)

(defstruct Pair
  (left i64)
  (right i64))

(eq.gen Pair)

(hash.gen Pair)

(import (eq.eq Pair) as pair_eq)
(import (hash.hash Pair) as pair_hash)

;; The operand's `a` is the caller's parameter lifetime.
(define (read-through [p : (& a i64)]) : i64
  (eq.eq-value
    (let
      [r : (& a i64) p]
      r)))

(define (main) : i64
  (let
    [x : Pair (Pair 40 2)]
    [y : Pair (Pair 40 2)]
    [q : ints.Deque (ints.new)]
    [v : i64 42]
    (ints.push-back-ref! (&mut q) 7)
    (if (and
      (pair_eq.eq? (& x) (& y))
      (= (pair_hash.hash (& x)) (pair_hash.hash (& y)))
      (= (array-length (deref (ints.slots (& q)))) (ints.capacity (& q)))
      (= (ints.len (& q)) 1)
      (= (read-through (& v)) 42))
      42
      1)))