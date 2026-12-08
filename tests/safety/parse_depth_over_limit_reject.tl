;; #10913: an expression nested deeper than 4096 list forms is a parse
;; diagnostic, not a stack overflow in a later recursive pass. The generated
;; `main` body nests 4097 forms.
(defmacro (define-deep-main) : Decls
  (let
    [body : Expr `0]
    [i : i64 0]
    (while (< i 2048)
      (set! body `(+ 1 (+ 1 ,body)))
      (+= i 1))
    `(begin
      (define (main) : i64
        (- ,body 4054)))))

(define-deep-main)