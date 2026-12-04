(defmacro (constant-module [_tag : Expr]) : Module
  `(begin
    (module generated.identity_fixture)
    (cfg
      linux
      (define (constant) : i64
        42))))

(import (constant-module first) as sample)

(define (main) : i64
  0)