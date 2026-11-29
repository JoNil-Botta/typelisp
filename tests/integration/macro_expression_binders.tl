(import macro_expression_binders.provider)

(define (string-length [_text : String]) : i64
  99)

(defstruct Root
  (unused i64))

(define count : i64
  23)

(define (main) : i64
  (if (and
    (= (provider.computed-name) 7)
    (= (provider.variant-name 1) 50)
    (= (provider.value-lambda) 17)
    (= (provider.value-pattern) 19)
    (= (provider.nearest-count) 8)
    (let
      [count : i64 9]
      (and (= count 9) (= (provider.declared-count Root) 25)))
    (let
      [red : i64 1]
      [array-length : i64 9]
      (and
        (= array-length 9)
        (= (provider.computed-name) 7)
        (= (provider.variant-name red) 50)
        (= (provider.value-name) 13)
        (= (provider.prelude-spelled) 42)
        (= (provider.binder-first) 4)
        (= (provider.builtin-first) 4)))
    (= (provider.string-size) 3)
    (= (string-length "abc") 99))
    42
    1))