;; #8586: an entry-module struct and enum may share their names with types of
;; an imported module; the imported types stay reachable through the module.
(import c217_root_type_shadows_import_dep as lib)

(defstruct ResB
  (v i64))

(defenum Pt
  (A i64)
  (B))

(define (main) : i64
  (let
    [r : ResB (ResB 30)]
    [imported : lib.ResB (lib.mk 2)]
    [p : Pt (Pt.A 6)]
    (+
      r.v
      (match imported
        [(lib.ResB.Ok v) v]
        [(lib.ResB.Err _) 100])
      (lib.pt-x (lib.pt 4))
      (match p
        [(Pt.A v) v]
        [(Pt.B) 200]))))