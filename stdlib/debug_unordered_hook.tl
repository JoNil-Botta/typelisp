;# Debug owner-hook emission for unordered generated collections.
;#
;# `hashmap.tl` and `set.tl` expand `debug-hook` in a generated collection
;# module only when `stdlib.format` has finished loading at instantiation time.
;# This module has no runtime imports, so a program that never loads
;# `stdlib.format` pays nothing for collection Debug. The hook and its
;# `stdlib.format` / `stdlib.debug_unordered` imports are emitted only when
;# every key/value type already has safe Debug. Like derive registrations, this
;# depends on load order. The ordering algorithm lives in
;# `stdlib.debug_unordered`; emitted code reaches it and `stdlib.format`
;# through their default aliases.
(import stdlib.comptime)
(import stdlib.string)

;: Emit a generated collection's Debug owner hook. `kind` is "map" (in a
;: `hashmap` module: `debug-Map` over `Map` slots with `key`/`value` fields)
;: or "set" (in a `set` module: `debug-Set` over `Slot.Occupied` payloads,
;: with `V` equal to the key type). Both scan through `next-occupied` and
;: shared borrows only. Callers expand this only after `stdlib.format` has
;: finished loading. The hook is emitted only when `K` and `V` already have
;: safe Debug: a primitive, a safe owner hook, or a safe derive registration. Raw pointers and unsafe hooks are
;: not admitted; without the hook, formatting the collection reports missing
;: Debug while other uses are unaffected. An emitted hook imports
;: `stdlib.format` and `stdlib.debug_unordered` into the generated module.
(defmacro (debug-hook [K : type] [V : type] [kind : Expr]) : Decls
  (let
    [ready : bool true]
    [index : i64 0]
    (while (if ready
      (< index 2)
      false)
      (let
        [operand : Expr
          (if (= index 0)
            K
            V)]
        [kind : String (type-kind operand)]
        [leaf : bool
          (match kind
            ["unit" true]
            ["bool" true]
            ["char" true]
            ["string" true]
            ["f32" true]
            ["f64" true]
            ["i8" true]
            ["i16" true]
            ["i32" true]
            ["i64" true]
            ["u8" true]
            ["u16" true]
            ["u32" true]
            ["u64" true]
            [_ false])]
        [nominal : bool
          (match kind
            ["struct" true]
            ["enum" true]
            [_ false])]
        [tails : Expr
          (if nominal
            (comptime.module-value-type "stdlib.format" "debug-hook-tail")
            operand)]
        [info : ExprList
          (if nominal
            (comptime.borrowed-owner-hook operand "debug" tails)
            (comptime.expr-list-cons
              (comptime.expr-int 0)
              (comptime.expr-list-empty)))]
        [status : i64 0]
        [owner : String
          (comptime.string-append "stdlib.debug.generated." (type-key operand))]
        (match (comptime.expr-list-nth info 0)
          [(comptime.Expr.Int n) (set! status n)]
          [_ (set! status 3)])
        ;; Pointers are neither leaves nor nominal, and have no safe registration.
        (match status
          [1 (set! leaf true)]
          [0
            (if (comptime.module-value? owner "debug-root")
              (if (comptime.module-value? owner "debug-root-requires-unsafe")
                unit
                (set! leaf true))
              unit)]
          [_ unit])
        (if leaf
          unit
          (set! ready false))
        (set! index (+ index 1))))
    (if ready
      (let
        [map? : bool (string.eq (comptime.expr-string-value kind) "map")]
        [owner : Expr
          (comptime.expr-var
            (if map?
              "Map"
              "Set"))]
        [name : Expr
          (comptime.expr-var
            (if map?
              "debug-Map"
              "debug-Set"))]
        [next : Expr (comptime.expr-var "next-occupied")]
        [render : Expr
          (if map?
            `(let
              [slot (& (array-ref collection.slots scan))]
              (set!
                (array-ref fragments (* count 2))
                (stdlib.debug_unordered_hook.fragment!
                  ,K
                  (__tl-project-field-name slot "key")
                  child
                  status))
              (set!
                (array-ref fragments (+ (* count 2) 1))
                (stdlib.debug_unordered_hook.fragment!
                  ,V
                  (__tl-project-field-name slot "value")
                  child
                  status)))
            `(match (& (array-ref collection.slots scan))
              [(Slot.Occupied key _)
                (set!
                  (array-ref fragments count)
                  (stdlib.debug_unordered_hook.fragment! ,K key child status))]
              [_ unit]))]
        [length : Expr
          (if map?
            `(* 2 collection.len)
            `collection.len)]
        [finish : Expr
          (if map?
            `debug_unordered.finish-map!
            `debug_unordered.finish-set!)]
        `(begin
          (import stdlib.format)
          (import stdlib.debug_unordered)
          (define (,name
            [collection : (& collection ,owner)]
            [sink : (&mut sink format.Formatter)]
            [context : format.DebugContext]) : format.FormatResult
            (let
              [child : format.DebugContext
                (debug_unordered.entry-context context)]
              [fragments : (__tl_dyn-array String)
                (__tl_make-array String ,length)]
              [limit : i64 (array-length (& collection.slots))]
              [count : i64 0]
              [status : i64 0]
              [scan : i64 (,next collection 0)]
              (while (if (= status 0)
                (< scan limit)
                false)
                ,render
                (set! count (+ count 1))
                (set! scan (,next collection (+ scan 1))))
              (,finish sink context fragments count status)))))
      `(begin))))

;: Render one child into the scratch Formatter and capture its status.
(defmacro (fragment-at!
  [T : type]
  [formatter : Expr]
  [value : Expr]
  [context : Expr]
  [status : Expr]) : String
  `(begin
    (format.debug-child-resolved!
      ,(comptime.type-expr T)
      ,value
      ,formatter
      ,context)
    (debug_unordered.take-status! ,formatter ,status)))

;: Render one key or value exactly as a builder entry child would, as an
;: owned fragment. A child-hook error is recorded in the `status` place.
(defmacro (fragment! [T : type] [value : Expr] [context : Expr] [status : Expr]) : String
  `(format.format-materialize-at!
    stdlib.debug_unordered_hook.fragment-at!
    ,(comptime.type-expr T)
    ,value
    ,context
    (&mut ,status)))