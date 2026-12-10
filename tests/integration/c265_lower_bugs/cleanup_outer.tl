;; cleanup_outer.tl - Non-root file module with nested Outer -> Inner :cleanup (#10831).
(import cleanup_inner as inner)

(defstruct Outer
  (:cleanup close-outer)
  (inner inner.Inner (:owned))
  (tag i64))

(defenum OuterChoice
  (:cleanup close-outer-choice)
  (Wrap inner.InnerChoice (:owned))
  (None))