;# History-independent Debug for unordered generated collections.
;#
;# `hashmap.Map` and `set.Set` store entries in open-addressed bucket order,
;# which depends on capacity and on insertion/removal history. Their Debug
;# owner hooks therefore render every logical key/value once into an owned
;# fragment, using exactly the child context a `DebugMap`/`DebugSet` entry
;# would receive, and then emit the fragments ordered by their final rendered
;# bytes (map entries by key bytes, then value bytes). Equal logical contents
;# print identically regardless of history or capacity. The order is computed
;# per formatting mode, so `{:#?}` and `{:x?}` order by their own bytes.
;#
;# Only dense i64 indices are sorted; fragments are compared through shared
;# borrows and are never cloned by the sort. Each child hook runs exactly once;
;# its relative invocation order across entries is unspecified. The first
;# explicit child-hook error stops the scan and is returned; final-sink
;# failures follow the canonical emission order.
;#
;# A generated collection emits its hook through `when-debug-ready`, which
;# keeps the hook only when every key/value type already has safe Debug: a
;# primitive, a safe owner hook, or a safe `stdlib.debug.derive` registration
;# made before the collection is instantiated. Other collections get no hook,
;# so formatting them reports the ordinary missing-Debug diagnostic while
;# programs that never format them are unaffected.
(import stdlib.comptime)
(import stdlib.format)
(import stdlib.sort)
(import stdlib.string)

;: Emit a generated collection's Debug owner hook. `kind` is "map" (in a
;: `hashmap` module: `debug-Map` over `Map` slots with `key`/`value` fields)
;: or "set" (in a `set` module: `debug-Set` over `Slot.Occupied` payloads,
;: with `V` equal to the key type). Both scan through `next-occupied` and
;: shared borrows only. The hook is emitted only when `K` and `V` already have
;: safe Debug: a primitive, a safe owner hook, or a safe derive registration.
;: Raw pointers and unsafe hooks are not admitted; without the hook, formatting
;: the collection reports missing Debug while other uses are unaffected. The
;: generated module must import `stdlib.format` under its default alias.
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
        ;; A collection instantiated while stdlib.format is still loading
        ;; cannot classify nominal hooks yet, so it gets no Debug hook.
        [format-ready : bool
          (comptime.module-value? "stdlib.format" "debug-hook-tail")]
        [lookup : bool
          (if nominal
            format-ready
            false)]
        [tails : Expr
          (if lookup
            (comptime.module-value-type "stdlib.format" "debug-hook-tail")
            operand)]
        [info : ExprList
          (if lookup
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
                (stdlib.debug_unordered.fragment!
                  ,K
                  (__tl-project-field-name slot "key")
                  child
                  status))
              (set!
                (array-ref fragments (+ (* count 2) 1))
                (stdlib.debug_unordered.fragment!
                  ,V
                  (__tl-project-field-name slot "value")
                  child
                  status)))
            `(match (& (array-ref collection.slots scan))
              [(Slot.Occupied key _)
                (set!
                  (array-ref fragments count)
                  (stdlib.debug_unordered.fragment! ,K key child status))]
              [_ unit]))]
        [length : Expr
          (if map?
            `(* 2 collection.len)
            `collection.len)]
        [finish : Expr
          (if map?
            `stdlib.debug_unordered.finish-map!
            `stdlib.debug_unordered.finish-set!)]
        `(define (,name
          [collection : (& collection ,owner)]
          [sink : (&mut sink format.Formatter)]
          [context : format.DebugContext]) : format.FormatResult
          (let
            [child : format.DebugContext
              (stdlib.debug_unordered.entry-context context)]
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
            (,finish sink context fragments count status))))
      `(begin))))

;: Context a builder entry passes to its children: one more indentation level.
(define (entry-context [context : format.DebugContext]) : format.DebugContext
  (format.DebugContext
    context.options
    context.remaining-depth
    (+ context.indentation 1)
    context.width-present))

;: Move the scratch Formatter's first error into `status` and clear it, so the
;: String sink never treats a child-hook error as its own failure.
(define (take-status!
  [formatter : (&mut formatter format.Formatter)]
  [status : (&mut status i64)]) : String
  (when
    (!= formatter.status 0)
    (when (= (deref status) 0) (set! (deref status) formatter.status))
    (set! formatter.status 0))
  "")

;: Render one child into the scratch Formatter and capture its status.
(defmacro (fragment-at!
  [T : type]
  [formatter : Expr]
  [value : Expr]
  [context : Expr]
  [status : Expr]) : String
  `(begin
    (stdlib.format.debug-child-resolved!
      ,(comptime.type-expr T)
      ,value
      ,formatter
      ,context)
    (stdlib.debug_unordered.take-status! ,formatter ,status)))

;: Render one key or value exactly as a builder entry child would, as an
;: owned fragment. A child-hook error is recorded in the `status` place.
(defmacro (fragment! [T : type] [value : Expr] [context : Expr] [status : Expr]) : String
  `(stdlib.format.format-materialize-at!
    stdlib.debug_unordered.fragment-at!
    ,(comptime.type-expr T)
    ,value
    ,context
    (&mut ,status)))

;: Whether record `left` sorts before record `right`. A record is `stride`
;: consecutive fragments compared in order by their rendered bytes.
(define (record-less?
  [fragments : (& fragments (__tl_dyn-array String))]
  [stride : i64]
  [left : i64]
  [right : i64]) : bool
  (let
    [field : i64 0]
    [decided : bool false]
    [less : bool false]
    (while (and (not decided) (< field stride))
      (let
        [a : (& fragments str)
          (& (array-ref fragments (+ (* left stride) field)))]
        [b : (& fragments str)
          (& (array-ref fragments (+ (* right stride) field)))]
        (if (sort.string-less-borrowed? a b)
          (begin
            (set! less true)
            (set! decided true))
          (if (sort.string-less-borrowed? b a)
            (set! decided true)
            (set! field (+ field 1))))))
    less))

;: Stable ascending order of `count` records, as record indices. Runs of 16
;: use insertion sort; longer inputs merge bottom-up with O(n) i64 scratch.
(define (record-order
  [fragments : (& fragments (__tl_dyn-array String))]
  [stride : i64]
  [count : i64]) : (__tl_dyn-array i64)
  (let
    [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [i : i64 0]
    [chunk-start : i64 0]
    (while (< i count)
      (set! (array-ref order i) i)
      (set! i (+ i 1)))
    (while (< chunk-start count)
      (let
        [chunk-end : i64
          (if (> 16 (- count chunk-start))
            count
            (+ chunk-start 16))]
        [next : i64 (+ chunk-start 1)]
        (while (< next chunk-end)
          (let
            [value : i64 (array-ref order next)]
            [j : i64 next]
            (while (if (> j chunk-start)
              (record-less? fragments stride value (array-ref order (- j 1)))
              false)
              (set! (array-ref order j) (array-ref order (- j 1)))
              (set! j (- j 1)))
            (set! (array-ref order j) value)
            (set! next (+ next 1))))
        (set! chunk-start chunk-end)))
    (when
      (> count 16)
      (let
        [scratch : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [width : i64 16]
        (while (< width count)
          (let
            [left : i64 0]
            (while (< left count)
              (let
                [mid : i64
                  (if (> width (- count left))
                    count
                    (+ left width))]
                [right : i64
                  (if (> width (- count mid))
                    count
                    (+ mid width))]
                [left-index : i64 left]
                [right-index : i64 mid]
                [out : i64 left]
                (while (< out right)
                  (if (if (< left-index mid)
                    (if (< right-index right)
                      (not
                        (record-less?
                          fragments
                          stride
                          (array-ref order right-index)
                          (array-ref order left-index)))
                      true)
                    false)
                    (begin
                      (set!
                        (array-ref scratch out)
                        (array-ref order left-index))
                      (set! left-index (+ left-index 1)))
                    (begin
                      (set!
                        (array-ref scratch out)
                        (array-ref order right-index))
                      (set! right-index (+ right-index 1))))
                  (set! out (+ out 1)))
                (set! out left)
                (while (< out right)
                  (set! (array-ref order out) (array-ref scratch out))
                  (set! out (+ out 1)))
                (set! left right)))
            (set! width (* width 2))))))
    order))

;: Write one pre-rendered entry with the builder's punctuation and layout.
;: A nonempty `key` is a map key followed by `": "`; set entries pass "".
(define (emit-entry!
  [state : (&mut builder (format.DebugBuilderState sink))]
  [key : String]
  [value : String]) : unit
  (format.debug-builder-before! state)
  (when
    (> (string.string-length (& key)) 0)
    (format.formatter-write-string! state.formatter key)
    (format.formatter-write-string! state.formatter ": "))
  (format.formatter-write-string! state.formatter value)
  (format.debug-builder-after! state))

;: Report the first child-hook error without writing any collection output.
(define (scan-failed [sink : (&mut sink format.Formatter)] [status : i64]) : format.FormatResult
  (format.debug-note-result! sink (FormatErr status))
  (FormatErr status))

;: Emit `count` rendered key/value records as a map in canonical order.
(define (finish-map!
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]
  [fragments : (__tl_dyn-array String)]
  [count : i64]
  [status : i64]) : format.FormatResult
  (if (!= status 0)
    (scan-failed sink status)
    (let
      [order : (__tl_dyn-array i64) (record-order (& fragments) 2 count)]
      [builder (format.debug-map sink context)]
      [i : i64 0]
      (while (< i count)
        (let
          [record : i64 (array-ref order i)]
          (emit-entry!
            (format.debug-map-state (&mut builder))
            (replace! (array-ref fragments (* record 2)) "")
            (replace! (array-ref fragments (+ (* record 2) 1)) "")))
        (set! i (+ i 1)))
      (format.debug-map-finish builder))))

;: Emit `count` rendered values as a set in canonical order.
(define (finish-set!
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]
  [fragments : (__tl_dyn-array String)]
  [count : i64]
  [status : i64]) : format.FormatResult
  (if (!= status 0)
    (scan-failed sink status)
    (let
      [order : (__tl_dyn-array i64) (record-order (& fragments) 1 count)]
      [builder (format.debug-set sink context)]
      [i : i64 0]
      (while (< i count)
        (emit-entry!
          (format.debug-set-state (&mut builder))
          ""
          (replace! (array-ref fragments (array-ref order i)) ""))
        (set! i (+ i 1)))
      (format.debug-set-finish builder))))