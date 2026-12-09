;; #10929: branded callee taking rewound escape-target (& s) and writable (&mut owner (__tl_dyn-array String)) must be rejected (E0205).
(import stdlib.arena)
(import stdlib.string)

(define (push-in
  [a : (& (arena.Arena owner))]
  [arr : (&mut owner (__tl_dyn-array String))]) : unit
  (in-arena a (set! (array-ref (deref arr) 0) (string.int->string 123456789))))

(define (main) : i64
  (let
    [s (arena.make)]
    [arr (in-arena s (__tl_make-array String 1))]
    (with-escape s (push-in (& s) (&mut arr)) 0)
    (string.string-length (& (array-ref arr 0)))))