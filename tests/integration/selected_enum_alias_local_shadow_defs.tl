;; Module aliased as `Sh` by selected_enum_alias_local_shadow.tl.
(module selected_enum_alias_local_shadow_defs)

;; The name must match the local enum's variant `Zq` to exercise the shadow.
;; lint-allow: function-name-case
(define (Zq [n : i64]) : i64
  (* n 1000))