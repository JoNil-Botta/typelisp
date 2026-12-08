;; #10913: the parser accepts expressions nested up to 4096 list forms deep.
;; The generated `main` body nests 4095 forms, the deepest the ownership
;; checker also accepts, and must compile and run at every optimization level.
(defmacro (define-deep-main) : Decls
  (let
    [body : Expr `0]
    [i : i64 0]
    (while (< i 2047)
      (set! body `(+ 1 (+ 1 ,body)))
      (+= i 1))
    `(begin
      (define (main) : i64
        (- ,body 4052)))))

(define-deep-main)