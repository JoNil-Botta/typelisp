;; Helper for adversarial_types_* (#7063): a one-field `Thing` that shares its
;; name with types in sibling helpers and importers.
(module adversarial_types_dep_a)

(defstruct Thing
  (a i64))