;; Shared deterministic module-set helpers for package and standalone producers.
;; The cold-load/typecheck/encode entry belongs to tools/embedded-stdlib-tlci.
(import stdlib.iterator)
(import compiler_ast_types as ast)
(import compiler_surface_identity as surface_identity)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as surface_svec)
(import stdlib.sort)
(import (sort.vec String) as surface_sort)

(define (prelude-surface-path-present?
  [items : (& items surface_svec.Vec)]
  [path : (& path str)]) : bool
  (let
    [index : i64 0]
    [present : bool false]
    (while (and (not present) (< index (surface_svec.len items)))
      (if (string.eq (surface_svec.get items index "") path)
        (set! present true)
        (+= index 1)))
    present))

(define (prelude-surface-path-less? [left : String] [right : String]) : bool
  (surface_identity.surface-identity-string-less? (& left) (& right)))

(define (prelude-surface-module-set [paths : ast.AstDeclPathList]) : (__tl_dyn-array
    String)
  (let
    [items : surface_svec.Vec (surface_svec.new)]
    [count : i64 (ast.ast-decl-path-list-len (& paths))]
    (for [index (iterator.range 0 count)]
      (let
        [path (& (array-ref paths.slots (+ paths.offset index)))]
        (unless
          (prelude-surface-path-present? (& items) path)
          (surface_svec.push-ref! (&mut items) (string.copy path)))))
    (surface_sort.sort! (&mut items) prelude-surface-path-less?)
    (let
      [out (__tl_make-array String (surface_svec.len (& items)))]
      (for [index (iterator.range 0 (surface_svec.len (& items)))]
        (set! (array-ref out index) (surface_svec.get (& items) index "")))
      out)))