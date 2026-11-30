(import stdlib.vector)

;; lint-allow: unused-import
(import stdlib.byte_buf)

;; The definition site reaches `byte_buf.new` only qualified: the output's flat
;; import supplies the bare `new`.
(defmacro (vector-user [T : type]) : Module
  (let
    [module-name : Expr
      (expr-var (string-append "generated.dmh_defsite_qualified." (type-key T)))]
    `(begin
      (module ,module-name)
      (import (vector.vector ,T))
      (define (score [first : ,T]) : i64
        (let
          [items : Vec (new)]
          (push! items first)
          (+ 10 (len (& items))))))))

(import (vector-user i64) as user)

(define (main) : i64
  (user.score 7))