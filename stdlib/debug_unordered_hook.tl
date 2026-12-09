;# Debug accessors for unordered generated collections.
;#
;# `hashmap.tl` and `set.tl` expand `debug-hook` in every generated collection
;# module. It emits only small accessors, no Debug hook: the
;# history-independent rendering is generated on demand by
;# `stdlib.format.debug-unordered!` at the first Debug use of the collection
;# type, so an instantiation that is never formatted costs a few tiny functions.
;# The accessors import nothing: an import emitted into a generated module is
;# expensive for the compiler. This module loads the format-free
;# `stdlib.debug_unordered` byte ordering, so it is present wherever a
;# generated collection exists; a program that never loads `stdlib.format`
;# loads neither `stdlib.format` nor any Debug rendering code.
(import stdlib.comptime)

;; Loads the byte ordering that stdlib.format's on-demand Debug rendering calls.
;; lint-allow: unused-import
(import stdlib.debug_unordered)
(import stdlib.string)

;: Emit a generated collection's Debug accessors for `stdlib.format`'s
;: on-demand rendering: `debug-unordered-len`, `debug-unordered-next` (the
;: next occupied slot index) and `debug-unordered-slot`, which borrows a slot
;: at an index from `debug-unordered-next`. `kind` is "map" (in a `hashmap`
;: module: a slot struct with `key`/`value` fields) or "set" (in a `set`
;: module: the `Slot` enum, whose `Occupied` payload is the key). Signatures
;: name the owner types through the module's canonical identity, so the
;: rendering may call them through `comptime.module-value-expr` from any module.
(defmacro (debug-hook [kind : Expr]) : Decls
  (let
    [module : String (comptime.current-module)]
    [map? : bool (string.eq (comptime.expr-string-value kind) "map")]
    [owner : Expr
      (comptime.expr-var
        (comptime.string-append
          module
          (if map?
            ".Map"
            ".Set")))]
    [slot : Expr
      (comptime.expr-var
        (comptime.string-append
          module
          (if map?
            ".GeneratedHashmapSlot"
            ".Slot")))]
    `(begin
      (define (debug-unordered-len [collection : (& collection ,owner)]) : i64
        (len collection))
      (define (debug-unordered-next
        [collection : (& collection ,owner)]
        [from : i64]) : i64
        (next-occupied collection from))
      (define (debug-unordered-slot
        [collection : (& collection ,owner)]
        [index : i64]) : (& collection ,slot)
        (& (array-ref collection.slots index))))))