;; Helper for adversarial_types_* (#7063): a two-field `Thing`, same name as
;; adversarial_types_dep_a.Thing with a different layout.
(module adversarial_types_dep_b)

(defstruct Thing
  (p i64)
  (q i64))