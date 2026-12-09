;; #10929: branded callee taking rewound escape-target (& s) and writable (&mut owner (RefBox owner)) must be rejected (E0205).
(import stdlib.arena)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (store-in
  [a : (& (arena.Arena owner))]
  [out : (&mut owner (RefBox owner))]) : unit
  (in-arena
    a
    (let
      [cell (box (ann 9 : i64))]
      (set! out.value (& (deref cell))))))

(define (main) : i64
  (let
    [s (arena.make)]
    [init (in-arena s (box (ann 1 : i64)))]
    [out (in-arena s (RefBox (& (deref init))))]
    (with-escape s (store-in (& s) (&mut out)) 0)
    (deref out.value)))