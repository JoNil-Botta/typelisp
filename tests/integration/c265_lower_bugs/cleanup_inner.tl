;; cleanup_inner.tl - Non-root file module with type-level :cleanup and no field hooks (#10831).
(defstruct Inner
  (:cleanup close-inner)
  (value i64))

(defenum InnerChoice
  (:cleanup close-inner-choice)
  (Leaf i64)
  (Empty))

(defstruct DirectRes
  (:cleanup close-direct)
  (delta i64))

(defstruct UnusedInner
  (:cleanup close-unused-inner)
  (dead i64))