;; A module alias next to a same-named local enum: `Sh.Zq` is the aliased
;; module's function, not the local enum's variant (#10609).
(module selected_enum_alias_local_shadow)

(import selected_enum_alias_local_shadow_defs as Sh)

(defenum Sh
  (Zq i64)
  (Zz))

(define (main) : i64
  (- (Sh.Zq 3) 2958))