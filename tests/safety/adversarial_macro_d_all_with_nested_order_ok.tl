;; #7863 metamorphic macro corpus: every declaration, `main` included, is spliced by one `: Decls` macro;
;; the program must be accepted.
(defmacro (c200-decls) : Decls
  `(begin
    (define log : i64
      0)
    (define (record [d : i64]) : unit
      (set! log (+ (* 10 log) d)))
    (defstruct Handle
      (:cleanup close-handle)
      (fd i64 (:cleanup record)))
    (define (main) : i64
      (with
        ([a (Handle 1) close-handle])
        (with ([b (Handle 2) close-handle]) (+ a.fd b.fd)))
      log)))

(c200-decls)