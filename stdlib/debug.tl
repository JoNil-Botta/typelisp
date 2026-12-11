;# Register structural Debug writers for a root and its reachable children.
(import stdlib.comptime)
(import stdlib.format)
(import stdlib.string)

;: Call the selected child directly, retaining the formatter's first error.
(defmacro (invoke!
  [call : Expr]
  [borrowed : Expr]
  [sink : Expr]
  [context : Expr]) : unit
  (comptime.expr-let-scope
    "__debug_operand"
    borrowed
    (comptime.expr-let-scope
      "__debug_sink"
      `(&mut (deref ,sink))
      (comptime.expr-let-scope
        "__debug_context"
        context
        `(let
          [result ,call]
          (stdlib.format.debug-note-result!
            ,(comptime.expr-var "__debug_sink")
            result))))))

;: Forward one checked reference descent through the referent's typed registration.
(defmacro (forward-root [T : type] [registration : Module]) : Decls
  (let
    [owner : String (comptime.module-name registration)]
    [entry : Expr (comptime.module-value-expr owner "debug-root")]
    [flag : bool (comptime.module-value? owner "debug-root-requires-unsafe")]
    [body : Expr
      `(begin
        (stdlib.format.debug-child-dispatch!
          sink
          context
          stdlib.debug.invoke!
          (,entry
            ,(comptime.expr-var "__debug_operand")
            ,(comptime.expr-var "__debug_sink")
            ,(comptime.expr-var "__debug_context"))
          value)
        (stdlib.format.formatter-result sink))]
    [element : Expr (reference-element-type T)]
    [writer-body : Expr
      (if flag
        `(unsafe
          ,body)
        body)]
    [decl : Expr
      `(define (debug-root
        [value : (& value ,element)]
        [sink : (&mut sink stdlib.format.Formatter)]
        [context : stdlib.format.DebugContext]) : stdlib.format.FormatResult
        ,writer-body)]
    (if flag
      `(begin
        (define debug-root-requires-unsafe : bool
          true)
        (unsafe
          ,decl))
      decl)))

;: Emit all reachable writers in one module, including mutually recursive writers.
(defmacro (derive [T : type]) : Module
  (let
    [root : Expr T]
    [kind : String (type-kind T)]
    [forward : bool
      (match kind
        ["ref" true]
        ["mut-ref" true]
        [_ false])]
    (if forward
      (match (type-kind (reference-element-type T))
        ["bytes" (set! forward false)]
        ["str" (set! forward false)]
        [_ unit])
      unit)
    (if forward
      (let
        [element : Expr (reference-element-type T)]
        [wrapper : Expr
          (comptime.expr-var
            (comptime.string-append "stdlib.debug.generated." (type-key T)))]
        `(begin
          (module ,wrapper)
          (import stdlib.debug)
          (import stdlib.format)
          (import (stdlib.debug.derive ,element) as referent)
          (stdlib.debug.forward-root ,T referent)))
      (let
        [key : String (type-key root)]
        [registration : Expr
          (comptime.expr-var
            (comptime.string-append "stdlib.debug.generated." key))]
        [plan : Expr
          (comptime.expr-var (comptime.string-append "stdlib.debug.plan." key))]
        `(begin
          (module ,registration)
          (import stdlib.debug)
          (import stdlib.format)
          (import (stdlib.debug.discover ,root (state)) as discovery)
          (import ,plan as plan)
          (plan.install))))))

;: Discover a bounded group of structural writers, in breadth-first order.
(defmacro (discover [root : type] [state : Expr]) : Module
  (let
    [state-fields : ExprList (comptime.expr-call-args state)]
    [work : ExprList
      (comptime.expr-list-cons
        (comptime.type-expr root)
        (comptime.expr-list-empty))]
    [paths : ExprList
      (comptime.expr-list-cons
        (comptime.expr-string "")
        (comptime.expr-list-empty))]
    [keys : ExprList
      (comptime.expr-list-cons
        (comptime.expr-string (type-key root))
        (comptime.expr-list-empty))]
    [tails : Expr
      (comptime.module-value-type "stdlib.format" "debug-hook-tail")]
    [hooks : ExprList (comptime.expr-list-empty)]
    [edges : ExprList (comptime.expr-list-empty)]
    [unsafe-bits : String ""]
    [changed : bool false]
    [owner-names : ExprList (comptime.expr-list-empty)]
    [imports : ExprList (comptime.expr-list-empty)]
    [ordinal : i64 0]
    [start : i64 0]
    (if (= (comptime.expr-list-length state-fields) 0)
      unit
      (begin
        (set!
          work
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 0)))
        (set!
          paths
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 1)))
        (set!
          keys
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 2)))
        (set!
          hooks
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 3)))
        (set!
          edges
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 4)))
        (set!
          owner-names
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 5)))
        (set!
          imports
          (comptime.expr-call-args (comptime.expr-list-nth state-fields 6)))
        (set!
          unsafe-bits
          (comptime.expr-string-value (comptime.expr-list-nth state-fields 7)))
        (match (comptime.expr-list-nth state-fields 8)
          [(comptime.Expr.Int n) (set! ordinal n)]
          [_ unit])
        (match (comptime.expr-list-nth state-fields 9)
          [(comptime.Expr.Int n) (set! changed (= n 1))]
          [_ unit])))
    (set! start ordinal)
    ;; Resume discovery with fresh fuel every four writers. The worklist and
    ;; its parallel columns grow by prepending, so ordinals count from the tail.
    (while (if (< ordinal (+ start 4))
      (< ordinal (comptime.expr-list-length work))
      false)
      (let
        [slot : i64 (- (- (comptime.expr-list-length work) 1) ordinal)]
        [node : Expr (comptime.expr-list-type-nth work slot)]
        [path : String
          (comptime.expr-string-value (comptime.expr-list-nth paths slot))]
        [kind : String (type-kind node)]
        [shape : String
          (match kind
            ["array" "element"]
            ["dyn-array" "element"]
            ["slice" "element"]
            ["box" "element"]
            ["ref" "element"]
            ["mut-ref" "element"]
            ["struct" "struct"]
            ["enum" "enum"]
            ["tuple" "tuple"]
            ["unit" "leaf"]
            ["bool" "leaf"]
            ["char" "leaf"]
            ["string" "leaf"]
            ["str" "leaf"]
            ["ptr" "leaf"]
            ["mut-ptr" "leaf"]
            ["f32" "leaf"]
            ["f64" "leaf"]
            ["i8" "leaf"]
            ["i16" "leaf"]
            ["i32" "leaf"]
            ["i64" "leaf"]
            ["u8" "leaf"]
            ["u16" "leaf"]
            ["u32" "leaf"]
            ["u64" "leaf"]
            [_ "unsupported"])]
        [nominal : bool
          (match kind
            ["struct" true]
            ["enum" true]
            [_ false])]
        [info : ExprList
          (if nominal
            (comptime.borrowed-owner-hook node "debug" tails)
            (comptime.expr-list-cons
              (comptime.expr-int 0)
              (comptime.expr-list-empty)))]
        [status : i64 0]
        [children : ExprList (comptime.expr-list-empty)]
        [steps : ExprList (comptime.expr-list-empty)]
        [ordinals : ExprList (comptime.expr-list-empty)]
        [index : i64 0]
        (if (match kind
          ["ref" true]
          ["mut-ref" true]
          [_ false])
          (let
            [element : Expr (reference-element-type node)]
            [element-kind : String (type-kind element)]
            ;; The checked view is the terminal shape. Bare bytes cannot be
            ;; supplied as the type operand of a generated writer.
            (match element-kind
              ["bytes" (set! shape "leaf")]
              ["str" (set! shape "leaf")]
              [_ unit]))
          unit)
        (match (comptime.expr-list-nth info 0)
          [(comptime.Expr.Int n) (set! status n)]
          [_ unit])
        ;; Status 5: a generated Map/Set rendered on demand by stdlib.format.
        (if (if (= status 0)
          nominal
          false)
          (let
            [module : String (type-nominal-module node)]
            [length : i64 (__tl_string_length module)]
            (match (type-nominal-name node)
              ["Map"
                (if (> length 25)
                  (if (string.eq
                    (comptime.string-slice module 0 25)
                    "stdlib.hashmap.generated.")
                    (set! status 5)
                    unit)
                  unit)]
              ["Set"
                (if (> length 21)
                  (if (string.eq
                    (comptime.string-slice module 0 21)
                    "stdlib.set.generated.")
                    (set! status 5)
                    unit)
                  unit)]
              [_ unit]))
          unit)
        (if (= status 5)
          (set!
            info
            (comptime.expr-list-cons
              (comptime.expr-int 5)
              (comptime.expr-list-empty)))
          unit)
        (set!
          hooks
          (comptime.expr-list-cons
            (comptime.expr-call (comptime.expr-var "hook") info)
            hooks))
        (if (match kind
          ["ptr" true]
          ["mut-ptr" true]
          [_ (= status 2)])
          (begin
            (set! unsafe-bits (comptime.string-append unsafe-bits "1"))
            (set! changed true))
          (set! unsafe-bits (comptime.string-append unsafe-bits "0")))
        (if (= status 0)
          (match shape
            ["struct"
              (while (< index (struct-field-count node))
                (set!
                  children
                  (comptime.expr-list-cons
                    (comptime.type-expr (struct-field-type node index))
                    children))
                (set!
                  steps
                  (comptime.expr-list-cons
                    (comptime.expr-string
                      (comptime.string-append
                        "."
                        (struct-field-name node index)))
                    steps))
                (set! index (+ index 1)))
              unit]
            ["enum"
              (let
                [owner : String (type-nominal-module node)]
                [scan : i64 0]
                [known : bool false]
                (if (string.eq owner "")
                  unit
                  (begin
                    (while (< scan (comptime.expr-list-length owner-names))
                      (if (string.eq
                        owner
                        (comptime.expr-string-value
                          (comptime.expr-list-nth owner-names scan)))
                        (set! known true)
                        unit)
                      (set! scan (+ scan 1)))
                    (if known
                      unit
                      (let
                        [alias : String
                          (comptime.string-append
                            "debug_owner_"
                            (comptime.int->string ordinal))]
                        (set!
                          owner-names
                          (comptime.expr-list-cons
                            (comptime.expr-string owner)
                            owner-names))
                        (set!
                          imports
                          (comptime.expr-list-cons
                            `(import ,(comptime.expr-var owner) as ,(comptime.expr-var
                              alias))
                            imports))))))
                (while (< index (enum-variant-count node))
                  (let
                    [payload : i64 0]
                    (while (< payload (enum-variant-payload-count node index))
                      (set!
                        children
                        (comptime.expr-list-cons
                          (comptime.type-expr
                            (enum-variant-payload-type node index payload))
                          children))
                      (set!
                        steps
                        (comptime.expr-list-cons
                          (comptime.expr-string
                            (comptime.string-append
                              "."
                              (comptime.string-append
                                (enum-variant-name node index)
                                (comptime.string-append
                                  "["
                                  (comptime.string-append
                                    (comptime.int->string payload)
                                    "]")))))
                          steps))
                      (set! payload (+ payload 1))))
                  (set! index (+ index 1)))
                unit)]
            ["tuple"
              (while (< index (tuple-element-count node))
                (set!
                  children
                  (comptime.expr-list-cons
                    (comptime.type-expr (tuple-element-type node index))
                    children))
                (set!
                  steps
                  (comptime.expr-list-cons
                    (comptime.expr-string
                      (comptime.string-append
                        ".tuple["
                        (comptime.string-append
                          (comptime.int->string index)
                          "]")))
                    steps))
                (set! index (+ index 1)))
              unit]
            ["element"
              (let
                [child : Expr
                  (match kind
                    ["box" (box-element-type node)]
                    ["ref" (reference-element-type node)]
                    ["mut-ref" (reference-element-type node)]
                    [_ (array-element-type node)])]
                [step : String
                  (match kind
                    ["box" ".box"]
                    ["ref" ".deref"]
                    ["mut-ref" ".deref"]
                    [_ "[0]"])]
                (set!
                  children
                  (comptime.expr-list-cons (comptime.type-expr child) children))
                (set!
                  steps
                  (comptime.expr-list-cons (comptime.expr-string step) steps)))]
            ["leaf" unit]
            [_
              (comptime.comptime-error
                (comptime.string-append
                  "debug: unsupported kind "
                  (comptime.string-append
                    kind
                    (comptime.string-append
                      " in "
                      (comptime.string-append (type-key root) path)))))])
          unit)
        (set! index (- (comptime.expr-list-length children) 1))
        (while (>= index 0)
          (let
            [child : Expr (comptime.expr-list-type-nth children index)]
            [key : String (type-key child)]
            [count : i64 (comptime.expr-list-length work)]
            [child-ordinal : i64 count]
            [scan : i64 0]
            (while (< scan count)
              (if (string.eq
                key
                (comptime.expr-string-value (comptime.expr-list-nth keys scan)))
                (begin
                  (set! child-ordinal (- (- count 1) scan))
                  (set! scan count))
                unit)
              (set! scan (+ scan 1)))
            (if (= child-ordinal count)
              (begin
                (set!
                  work
                  (comptime.expr-list-cons (comptime.type-expr child) work))
                (set!
                  keys
                  (comptime.expr-list-cons (comptime.expr-string key) keys))
                (set!
                  paths
                  (comptime.expr-list-cons
                    (comptime.expr-string
                      (comptime.string-append
                        path
                        (comptime.expr-string-value
                          (comptime.expr-list-nth steps index))))
                    paths)))
              unit)
            (set!
              ordinals
              (comptime.expr-list-cons
                (comptime.expr-int child-ordinal)
                ordinals))
            (set! index (- index 1))))
        (let
          [ordered : ExprList (comptime.expr-list-empty)]
          (set! index 0)
          (while (< index (comptime.expr-list-length ordinals))
            (set!
              ordered
              (comptime.expr-list-cons
                (comptime.expr-list-nth ordinals index)
                ordered))
            (set! index (+ index 1)))
          (set!
            edges
            (comptime.expr-list-cons
              (comptime.expr-call (comptime.expr-var "children") ordered)
              edges)))
        (set! ordinal (+ ordinal 1))))
    (let
      [key : String (type-key root)]
      [has-seed : Expr
        (comptime.expr-int
          (if changed
            1
            0))]
      (if (< ordinal (comptime.expr-list-length work))
        (let
          [stage : Expr
            (comptime.expr-var
              (comptime.string-append
                "stdlib.debug.discovery."
                (comptime.string-append
                  key
                  (comptime.string-append "." (comptime.int->string start)))))]
          `(begin
            (module ,stage)
            (import stdlib.debug)
            (import (stdlib.debug.discover
              ,root
              (state
                (column ,@work)
                (column ,@paths)
                (column ,@keys)
                (column ,@hooks)
                (column ,@edges)
                (column ,@owner-names)
                (column ,@imports)
                ,(comptime.expr-string unsafe-bits)
                ,(comptime.expr-int ordinal)
                ,has-seed)) as next)))
        (let
          [request : Expr
            `(stdlib.debug.install-writers
              (column ,@work)
              (column ,@hooks)
              (column ,@edges)
              (column ,@imports)
              ,(comptime.expr-string unsafe-bits)
              ,has-seed)]
          ;; Carry just the completed plan into the canonical registration.
          [quoted : Expr
            (comptime.expr-call
              (comptime.expr-var "quote")
              (comptime.expr-list-cons request (comptime.expr-list-empty)))]
          `(begin
            (module
              ,(comptime.expr-var
                (comptime.string-append "stdlib.debug.plan." key)))
            (import stdlib.debug)
            (defmacro (install) : Decls
              ,quoted)))))))

;: Emit all writer signatures in one declaration splice. Each body expands
;: only after the group has made its sibling signatures visible.
(defmacro (install-writers
  [work-expr : Expr]
  [hooks-expr : Expr]
  [edges-expr : Expr]
  [imports-expr : Expr]
  [seed : Expr]
  [has-seed : Expr]) : Decls
  (let
    [work : ExprList (comptime.expr-call-args work-expr)]
    [hooks : ExprList (comptime.expr-call-args hooks-expr)]
    [edges : ExprList (comptime.expr-call-args edges-expr)]
    [imports : ExprList (comptime.expr-call-args imports-expr)]
    [unsafe-bits : String (comptime.expr-string-value seed)]
    [changed : bool false]
    [count : i64 (comptime.expr-list-length work)]
    [decls : ExprList (comptime.expr-list-empty)]
    [slot : i64 0]
    (match has-seed
      [(comptime.Expr.Int n) (set! changed (= n 1))]
      [_ unit])
    ;; Edges are in reverse discovery order. Skip parents already marked.
    (while changed
      (set! changed false)
      (set! slot 0)
      (while (< slot count)
        (let
          [parent : i64 (- (- count 1) slot)]
          (if (string.eq (comptime.string-slice unsafe-bits parent 1) "0")
            (let
              [children : ExprList
                (comptime.expr-call-args (comptime.expr-list-nth edges slot))]
              [index : i64 0]
              (while (< index (comptime.expr-list-length children))
                (match (comptime.expr-list-nth children index)
                  [(comptime.Expr.Int child)
                    (if (string.eq
                      (comptime.string-slice unsafe-bits child 1)
                      "1")
                      (let
                        [after : i64 (+ parent 1)]
                        (set!
                          unsafe-bits
                          (comptime.string-append
                            (comptime.string-slice unsafe-bits 0 parent)
                            (comptime.string-append
                              "1"
                              (comptime.string-slice
                                unsafe-bits
                                after
                                (- count after)))))
                        (set! changed true)
                        (set! index (comptime.expr-list-length children)))
                      unit)]
                  [_ unit])
                (set! index (+ index 1))))
            unit))
        (set! slot (+ slot 1))))
    (set! slot 0)
    (while (< slot count)
      (let
        [ordinal : i64 (- (- count 1) slot)]
        [node : Expr (comptime.expr-list-type-nth work slot)]
        [kind : String (type-kind node)]
        [root-text : bool
          (if (= ordinal 0)
            (string.eq kind "string")
            false)]
        [param : Expr
          (match kind
            ["string"
              (if root-text
                node
                (comptime.expr-var "str"))]
            ["ref" (reference-element-type node)]
            ["mut-ref" (reference-element-type node)]
            [_ node])]
        [name : Expr
          (comptime.expr-var
            (if (= ordinal 0)
              "debug-root"
              (comptime.string-append
                "debug-node-"
                (comptime.int->string ordinal))))]
        [flag : bool
          (string.eq (comptime.string-slice unsafe-bits ordinal 1) "1")]
        [hook : Expr (comptime.expr-list-nth hooks slot)]
        [ids : Expr (comptime.expr-list-nth edges slot)]
        ;; Render small enums inline. Larger enums use -1 for the dispatcher
        ;; and the variant ordinal for each typed helper.
        [mode : i64 -2]
        [prefix : String ""]
        [structural? : bool false]
        (if (string.eq kind "enum")
          (let
            [hook-info : ExprList (comptime.expr-call-args hook)]
            (match (comptime.expr-list-nth hook-info 0)
              [(comptime.Expr.Int n) (set! structural? (= n 0))]
              [_ unit]))
          unit)
        (if structural?
          (let
            [id-list : ExprList (comptime.expr-call-args ids)]
            [offset : i64 (comptime.expr-list-length id-list)]
            [variants : i64 (enum-variant-count node)]
            [variant : i64 (- variants 1)]
            [all : ExprList (comptime.expr-list-empty)]
            [split? : bool (> variants 8)]
            (if split?
              (begin
                (set!
                  prefix
                  (comptime.string-append
                    "debug-variant-"
                    (comptime.string-append (comptime.int->string ordinal) "-")))
                (set! mode -1))
              unit)
            (while (>= variant 0)
              (let
                [payloads : i64 (enum-variant-payload-count node variant)]
                [index : i64 (- payloads 1)]
                [parts : ExprList (comptime.expr-list-empty)]
                (set! offset (- offset payloads))
                (while (>= index 0)
                  (let
                    [child-id : Expr
                      (comptime.expr-list-nth id-list (+ offset index))]
                    [descriptor : Expr child-id]
                    (if (string.eq
                      (type-kind (enum-variant-payload-type node variant index))
                      "box")
                      (match child-id
                        [(comptime.Expr.Int n)
                          (let
                            [box-ids : ExprList
                              (comptime.expr-call-args
                                (comptime.expr-list-nth edges (- (- count 1) n)))]
                            (set!
                              descriptor
                              `(box-edge ,(comptime.expr-list-nth box-ids 0))))]
                        [_ unit])
                      unit)
                    (if split?
                      (set! parts (comptime.expr-list-cons descriptor parts))
                      (set! all (comptime.expr-list-cons descriptor all))))
                  (set! index (- index 1)))
                (if split?
                  (let
                    [helper : Expr
                      (comptime.expr-var
                        (comptime.string-append
                          prefix
                          (comptime.int->string variant)))]
                    [render : Expr
                      `(stdlib.debug.write-body
                        ,node
                        value
                        sink
                        context
                        ,hook
                        (children ,@parts)
                        ,(comptime.expr-int variant)
                        ""
                        0)]
                    [helper-body : Expr
                      (if flag
                        `(unsafe
                          ,render)
                        render)]
                    [decl : Expr
                      `(define (,helper
                        [value : (& value ,param)]
                        [sink : (&mut sink stdlib.format.Formatter)]
                        [context : stdlib.format.DebugContext]) : stdlib.format.FormatResult
                        ,helper-body)]
                    [writer : Expr
                      (if flag
                        `(unsafe
                          ,decl)
                        decl)]
                    (set! decls (comptime.expr-list-cons writer decls)))
                  unit))
              (set! variant (- variant 1)))
            (set! ids `(children ,@all)))
          unit)
        ;; Keep calls direct. The body gains an unsafe scope only when its
        ;; own declaration is unsafe, even for caller-supplied plan syntax.
        (let
          [text-mode : Expr
            (comptime.expr-int
              (if root-text
                1
                0))]
          [body : Expr
            `(stdlib.debug.write-body
              ,node
              value
              sink
              context
              ,hook
              ,ids
              ,(comptime.expr-int mode)
              ,(comptime.expr-string prefix)
              ,text-mode)]
          [writer-body : Expr
            (if flag
              `(unsafe
                ,body)
              body)]
          [decl : Expr
            `(define (,name
              [value : (& value ,param)]
              [sink : (&mut sink stdlib.format.Formatter)]
              [context : stdlib.format.DebugContext]) : stdlib.format.FormatResult
              ,writer-body)]
          [writer : Expr
            (if flag
              `(unsafe
                ,decl)
              decl)]
          (set! decls (comptime.expr-list-cons writer decls))))
      (set! slot (+ slot 1)))
    (if (string.eq (comptime.string-slice unsafe-bits 0 1) "1")
      (set!
        decls
        (comptime.expr-list-cons
          `(define debug-root-requires-unsafe : bool
            true)
          decls))
      unit)
    `(begin
      ,@imports
      ,@decls)))

;: Resolve a single writer's compact ordinal arguments into typed direct calls.
(defmacro (write-body
  [T : type]
  [value : Expr]
  [sink : Expr]
  [context : Expr]
  [hook : Expr]
  [ids : Expr]
  [mode : Expr]
  [prefix : Expr]
  [root-text : Expr]) : Expr
  (let
    [info : ExprList (comptime.expr-call-args hook)]
    (match (comptime.expr-list-nth info 0)
      [(comptime.Expr.Int status)
        ;; Macro CTFE runs before cond is available.
        ;; lint-allow: nested-if-ladder
        (if (= status 0)
          (let
            [id-list : ExprList (comptime.expr-call-args ids)]
            [children : ExprList (comptime.expr-list-empty)]
            [index : i64 (- (comptime.expr-list-length id-list) 1)]
            [as-borrow : bool false]
            (match root-text
              [(comptime.Expr.Int n) (set! as-borrow (= n 1))]
              [_ unit])
            (let
              [view : Expr
                (if as-borrow
                  `(& (deref ,value))
                  value)]
              (while (>= index 0)
                (let
                  [id : Expr (comptime.expr-list-nth id-list index)]
                  [args : ExprList (comptime.expr-call-args id)]
                  [child-id : Expr
                    (if (> (comptime.expr-list-length args) 0)
                      (comptime.expr-list-nth args 0)
                      id)]
                  [ordinal : i64 -1]
                  (match child-id
                    [(comptime.Expr.Int n) (set! ordinal n)]
                    [_ unit])
                  (let
                    [writer : Expr
                      (comptime.expr-var
                        (if (= ordinal 0)
                          "debug-root"
                          (comptime.string-append
                            "debug-node-"
                            (comptime.int->string ordinal))))]
                    [call : Expr
                      `(,writer
                        ,(comptime.expr-var "__debug_operand")
                        ,(comptime.expr-var "__debug_sink")
                        ,(comptime.expr-var "__debug_context"))]
                    (set! children (comptime.expr-list-cons call children))))
                (set! index (- index 1)))
              `(stdlib.debug.render
                ,T
                ,view
                ,sink
                ,context
                ,mode
                ,prefix
                ,@children)))
          (if (= (comptime.expr-list-length info) 2)
            `(,(comptime.expr-list-nth info 1) ,value ,sink ,context)
            (if (= status 5)
              `(stdlib.format.debug-unordered! ,T ,value ,sink ,context)
              `(begin
                (stdlib.format.debug-owner-dispatch!
                  ,T
                  ,(comptime.expr-int status)
                  unit
                  (deref ,value)
                  ,sink
                  ,context)
                (stdlib.format.formatter-result ,sink)))))]
      [_ (comptime.comptime-error "debug: invalid owner hook descriptor")])))

;: Emit a depth-guarded builder entry for its preselected child writer.
(defmacro (entry!
  [state : Expr]
  [prefix-kind : Expr]
  [prefix : Expr]
  [call : Expr]
  [borrowed : Expr]) : unit
  `(stdlib.format.debug-builder-render!
    ,state
    ,prefix-kind
    ,prefix
    stdlib.debug.invoke!
    ,call
    ,borrowed))

;: Borrowed enum matching exposes a Box payload as a reference to its
;: contents. Spend the Box descent before invoking the referent writer.
(defmacro (boxed-payload!
  [call : Expr]
  [borrowed : Expr]
  [sink : Expr]
  [context : Expr]) : unit
  `(stdlib.format.debug-child-dispatch!
    ,sink
    ,context
    stdlib.debug.invoke!
    ,call
    ,borrowed))

;: Borrow a Copy payload or reuse a shared projection from a borrowed match.
(defmacro (payload-view [T : type] [value : Expr]) : Expr
  (let
    [actual : Expr (comptime.expr-type value)]
    (match (type-kind T)
      ["ref"
        (if (string.eq
          (type-kind (reference-element-type actual))
          (type-kind (reference-element-type T)))
          value
          `(deref ,value))]
      ["mut-ref"
        (if (string.eq (type-kind actual) "mut-ref")
          `(& (deref ,value))
          `(& (deref (deref ,value))))]
      [_
        (if (string.eq (type-key T) (type-key actual))
          `(& ,value)
          value)])))

;: Render a single discovered shape. Child descriptors are in declaration order.
(defmacro (render
  [T : type]
  [value : Expr]
  [sink : Expr]
  [context : Expr]
  [mode : Expr]
  [prefix : Expr]
  [children : Expr ...]) : Expr
  (let
    [kind : String (type-kind T)]
    [shape : String
      (match kind
        ["struct" "fields"]
        ["tuple" "fields"]
        ["array" "list"]
        ["dyn-array" "list"]
        ["slice" "list"]
        ["box" "indirect"]
        ["ref" "indirect"]
        ["mut-ref" "indirect"]
        ["string" "text"]
        ["str" "text"]
        [_ kind])]
    (if (match kind
      ["ref" true]
      ["mut-ref" true]
      [_ false])
      (let
        [element : Expr (reference-element-type T)]
        [element-kind : String (type-kind element)]
        (match element-kind
          ["bytes" (set! shape "view")]
          ["str" (set! shape "view")]
          [_ unit]))
      unit)
    (match shape
      ["fields"
        (let
          [fields : bool (string.eq kind "struct")]
          [prefix-kind : i64
            (if fields
              1
              0)]
          [index : i64 (- (comptime.expr-list-length children) 1)]
          [entries : ExprList (comptime.expr-list-empty)]
          [open : Expr
            (if fields
              `(stdlib.format.debug-struct
                ,sink
                ,context
                ,(comptime.expr-string (type-nominal-name T)))
              `(stdlib.format.debug-tuple ,sink ,context))]
          [close : Expr
            (comptime.expr-var
              (if fields
                "stdlib.format.debug-struct-finish"
                "stdlib.format.debug-tuple-finish"))]
          (while (>= index 0)
            (let
              [field : String
                (if fields
                  (struct-field-name T index)
                  "")]
              [projection : Expr
                (if fields
                  (comptime.expr-struct-get value field)
                  (comptime.expr-tuple-ref `(deref ,value) index))]
              [state : Expr
                (if fields
                  `(stdlib.format.debug-struct-state (&mut builder))
                  `(stdlib.format.debug-tuple-state (&mut builder)))]
              (set!
                entries
                (comptime.expr-list-cons
                  `(stdlib.debug.entry!
                    ,state
                    ,(comptime.expr-int prefix-kind)
                    ,(comptime.expr-string field)
                    ,(comptime.expr-list-nth children index)
                    (& ,projection))
                  entries))
              (set! index (- index 1))))
          `(let
            [builder ,open]
            ,@entries
            (,close builder)))]
      ["list"
        (let
          [element : Expr (array-element-type T)]
          [projection : Expr
            (match (type-kind element)
              ["ref" `(array-ref ,value index)]
              ["mut-ref" `(& (deref (array-ref ,value index)))]
              [_ `(& (array-ref ,value index))])]
          `(let
            [builder (stdlib.format.debug-list ,sink ,context)]
            [index : i64 0]
            [count : i64 (array-length ,value)]
            (let
              [state (&mut builder.state)]
              (while (and
                (< index count)
                (stdlib.format.debug-formatter-ready? state.formatter))
                (stdlib.debug.entry!
                  (&mut (deref state))
                  0
                  unit
                  ,(comptime.expr-list-nth children 0)
                  ,projection)
                (set! index (+ index 1))))
            (stdlib.format.debug-list-finish builder)))]
      ["enum"
        (let
          [selected : i64 -2]
          [split-prefix : String (comptime.expr-string-value prefix)]
          [arms : comptime.MatchArmList (comptime.match-arm-list-empty)]
          [variants : i64 (enum-variant-count T)]
          [variant : i64 (- variants 1)]
          [offset : i64 (comptime.expr-list-length children)]
          (match mode
            [(comptime.Expr.Int n) (set! selected n)]
            [_ unit])
          (if (>= selected 0)
            (begin
              (set! variant selected)
              (set!
                arms
                (comptime.match-arm-list-cons
                  (comptime.match-arm
                    (comptime.pattern-wildcard)
                    `(stdlib.format.formatter-result ,sink))
                  arms)))
            unit)
          (while (>= variant 0)
            (let
              [name : String (enum-variant-name T variant)]
              [count : i64 (enum-variant-payload-count T variant)]
              [index : i64 (- count 1)]
              [entries : ExprList (comptime.expr-list-empty)]
              [pattern : comptime.Pattern
                (comptime.pattern-variant
                  name
                  (comptime.pattern-list-bindings "part" count))]
              (if (= selected -1)
                (let
                  [helper : Expr
                    (comptime.expr-var
                      (comptime.string-append
                        split-prefix
                        (comptime.int->string variant)))]
                  (set!
                    arms
                    (comptime.match-arm-list-cons
                      (comptime.match-arm
                        pattern
                        `(,helper ,value ,sink ,context))
                      arms)))
                (begin
                  (set! offset (- offset count))
                  (while (>= index 0)
                    (let
                      [part : Expr
                        (comptime.expr-var
                          (comptime.string-append
                            "part"
                            (comptime.int->string index)))]
                      [child : Expr (enum-variant-payload-type T variant index)]
                      [slot : i64 (+ offset index)]
                      [call : Expr (comptime.expr-list-nth children slot)]
                      [state : Expr
                        `(stdlib.format.debug-tuple-state (&mut builder))]
                      [entry : Expr `(begin)]
                      (if (string.eq (type-kind child) "box")
                        (let
                          [inner : Expr (box-element-type child)]
                          [projected : Expr
                            (match (type-kind inner)
                              ["ref" `(stdlib.debug.payload-view ,inner ,part)]
                              ["mut-ref"
                                `(stdlib.debug.payload-view ,inner ,part)]
                              [_ part])]
                          (set!
                            entry
                            `(stdlib.format.debug-builder-render!
                              ,state
                              0
                              unit
                              stdlib.debug.boxed-payload!
                              ,call
                              ,projected)))
                        (set!
                          entry
                          `(stdlib.debug.entry!
                            ,state
                            0
                            unit
                            ,call
                            (stdlib.debug.payload-view ,child ,part))))
                      (set! entries (comptime.expr-list-cons entry entries))
                      (set! index (- index 1))))
                  (set!
                    arms
                    (comptime.match-arm-list-cons
                      (comptime.match-arm
                        pattern
                        `(let
                          [builder
                            (stdlib.format.debug-variant
                              ,sink
                              ,context
                              ,(comptime.expr-string name))]
                          ,@entries
                          (stdlib.format.debug-tuple-finish builder)))
                      arms))))
              (set!
                variant
                (if (>= selected 0)
                  -1
                  (- variant 1)))))
          (comptime.expr-match value arms))]
      ["indirect"
        (let
          [borrowed : Expr
            (if (string.eq kind "box")
              (match (type-kind (box-element-type T))
                ["ref" `(deref (deref ,value))]
                ["mut-ref" `(& (deref (deref (deref ,value))))]
                [_ `(& (deref (deref ,value)))])
              value)]
          `(begin
            (stdlib.format.debug-child-dispatch!
              ,sink
              ,context
              stdlib.debug.invoke!
              ,(comptime.expr-list-nth children 0)
              ,borrowed)
            (stdlib.format.formatter-result ,sink)))]
      ["view"
        ;; The writer receives a shared view and accounts for the reference edge.
        (let
          [element : Expr (reference-element-type T)]
          [renderer : Expr
            (comptime.expr-var
              (if (string.eq (type-kind element) "bytes")
                "stdlib.format.debug-render-bytes!"
                "stdlib.format.debug-render-str!"))]
          `(begin
            (stdlib.format.debug-child-dispatch!
              ,sink
              ,context
              ,renderer
              ,value)
            (stdlib.format.formatter-result ,sink)))]
      ["text"
        `(begin
          (stdlib.format.debug-render-str! ,value ,sink ,context)
          (stdlib.format.formatter-result ,sink))]
      [_
        `(begin
          (stdlib.format.debug-render-resolved!
            ,T
            (deref ,value)
            ,sink
            ,context)
          (stdlib.format.formatter-result ,sink))])))