;; #7863 metamorphic macro corpus: every declaration, `main` included, is spliced by one `: Decls` macro;
;; the program must be rejected (E0211) exactly like the hand-written form.
(import stdlib.string)

(defmacro (c200-decls) : Decls
  `(begin
    (define (take [s : String]) : i64
      (string.string-length (& s)))
    (define (main) : i64
      (let
        [s (string.copy "abcd")]
        [i : i64 0]
        [acc : i64 0]
        (while (< i 3)
          (set! acc (+ acc (take s)))
          (set! i (+ i 1)))
        acc))))

(c200-decls)