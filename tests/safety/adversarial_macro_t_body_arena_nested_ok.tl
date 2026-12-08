;; #7863 metamorphic macro corpus: the body is a `[comptime T : type]` template instance;
;; the program must be accepted.
(import stdlib.string)

(define (c200-body [comptime T : type]) : i64
  (with-arena
    outer
    (let
      [s (string.copy "abc")]
      [n
        (with-arena
          inner
          (let
            [t (string.append (& s) "defg")]
            (string.string-length (& t))))]
      (+ n (string.string-length (& s))))))

(define (main) : i64
  (c200-body (type i64)))