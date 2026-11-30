;; #9098: a lambda that captures arena data cannot leave the arena through a
;; type that only names lifetimes of its own.
(import stdlib.string)

(define (main) : i64
  (let
    [f
      (with-arena
        r
        (let
          [t (string.append "owner" "-text")]
          (lambda ([q : (& i64)]) : i64
            (+ (deref q) (string.string-length t)))))]
    [y : i64 2]
    (f (& y))))