;; #7863 metamorphic macro corpus: the helper declarations are spliced by a `: Decls` macro;
;; the program must be rejected (E0210) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-decls) : Decls
  `(begin
    (define (bad) : (& String)
      (let
        [s (string.copy "abc")]
        (& s)))))

(c200-decls)

(define (main) : i64
  (string.string-length (bad)))