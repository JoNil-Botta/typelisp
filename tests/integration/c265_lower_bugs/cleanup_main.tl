;; cleanup_main.tl - Regression for #10831: non-root file module struct and enum
;; type-level :cleanup functions without field hooks, including nested Outer -> Inner.
(import cleanup_inner as inner)
(import cleanup_outer as outer)

(define (main) : i64
  (let
    [a : i64
      (with
        ([o (outer.Outer (inner.Inner 12) 8) outer.close-outer])
        (+ o.inner.value o.tag))]
    [b : i64
      (with
        ([c
            (outer.OuterChoice.Wrap (inner.InnerChoice.Leaf 15))
            outer.close-outer-choice])
        (match c
          [(outer.OuterChoice.Wrap (inner.InnerChoice.Leaf n)) n]
          [_ 0]))]
    [direct : inner.DirectRes (inner.DirectRes 7)]
    [c : i64 direct.delta]
    (inner.close-direct direct)
    (+ a (+ b c))))