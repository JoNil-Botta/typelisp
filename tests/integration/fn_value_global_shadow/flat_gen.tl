(import stdlib.comptime)

(defmacro (picker [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "flat_gen.generated." (type-key T)))]
    `(begin
      (module ,module-name)
      (define (pick [x : ,T]) : ,T
        (+ x x))
      (define slot : (-> ,T ,T)
        pick)
      (define (apply-pick [f : (-> ,T ,T)] [x : ,T]) : ,T
        (f x)))))