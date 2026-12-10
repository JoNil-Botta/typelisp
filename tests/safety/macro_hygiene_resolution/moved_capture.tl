;; The macro's `s` takes the caller's `s` by move; the caller's lambda still
;; captures the caller's (moved) `s`, so the body is rejected (#10963).
(import stdlib.string)

(defmacro (take-as-s [v : Expr] [e : Expr]) : Expr
  `(let
    [s : String ,v]
    ,e))

(define (main) : i64
  (let
    [s : String (string.copy "abc")]
    (take-as-s
      s
      ((lambda () : i64
          (string.string-length (& s)))))))