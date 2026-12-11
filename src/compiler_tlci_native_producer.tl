;; compiler_tlci_native_producer.tl - Generate and map normal-backend
;; transformer programs for tlci native package images (refs #5213, #5596).
;;
;; The producer captures checked defmacro identities, parameters, and bodies,
;; desugars eligible bodies (general quasiquote templates -- nested calls,
;; literals, plain symbols, unquoted operands and computed unquotes, and
;; unquote-splicing -- array intrinsic nodes, literal templates,
;; match-on-type-kind computed bodies, operand-count computed ifs and integer
;; matches, indexed operand access, and the expr-list fold intrinsics) into ordinary
;; TypeLisp entry functions whose comptime primitives are host callback calls,
;; and resolves the compiled entries by the compact function-symbol contract.
;; Bodies outside the supported subset compile to ok-with-no-result shells so
;; the dispatch route keeps its counted interpreted fallback.
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import compiler_ast_types as ast)
(import compiler_diagnostic)
(import compiler_backend)
(import compiler_lower)
(import compiler_optimize)
(import compiler_profile_state as profile_state)
(import stdlib.text_buf)
(import compiler_tlci_native_image)
(import tlci_core)
(import compiler_intern as ci)
(import stdlib.comptime)
(import stdlib.byte_buf_core as source_buf)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

;; Captured IDs are meaningful only in these live source owners. This context
;; borrows their storage for source generation; it neither installs them nor
;; copies the intern table. The caller finishes generation before either owner
;; is reset or retired. Generated source alone crosses that lifetime boundary.
(defstruct TlciNativeSourceContext
  (pools ast.AstNodePoolContext)
  (intern-state ci.InternCompatState)
  (module-id i64)
  (lower-module-id i64)
  (decls-id i64)
  (lower-decls-id i64)
  (unquote-id i64)
  (unquote-set-target-id i64))

(define (tlci-native-source-name-id
  [intern-state : (& state ci.InternCompatState)]
  [name : String])
  (:cold) : i64
  (match (ci.intern-compat-state-lookup intern-state (& name))
    [(InternLookupFound id) id]
    [(InternLookupMissing) -1]))

(define (tlci-native-source-context-new
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState])
  (:cold) : TlciNativeSourceContext
  (let
    [module-id : i64 (tlci-native-source-name-id (& intern-state) "Module")]
    [lower-module-id : i64
      (tlci-native-source-name-id (& intern-state) "module")]
    [decls-id : i64 (tlci-native-source-name-id (& intern-state) "Decls")]
    [lower-decls-id : i64 (tlci-native-source-name-id (& intern-state) "decls")]
    [unquote-id : i64 (tlci-native-source-name-id (& intern-state) "unquote")]
    [unquote-set-target-id : i64
      (tlci-native-source-name-id (& intern-state) "__tl_unquote_set_target")]
    (TlciNativeSourceContext
      pools
      intern-state
      module-id
      lower-module-id
      decls-id
      lower-decls-id
      unquote-id
      unquote-set-target-id)))

(define (embedded-stdlib-tlci-identity
  [context : (& context TlciNativeSourceContext)]
  [module : String]
  [name-id : i64])
  (:cold) : String
  (if (= (string.string-length module) 0)
    (native-intern-str context name-id)
    (str_cat.str-cat module "/" (native-intern-str context name-id))))

;; Every collected macro's parsed source is captured so the producer can
;; compile each eligible expression body to a native entry; identities whose
;; bodies fall outside the supported subset stay registration shells with the
;; counted interpreted fallback. Captures are an explicit producer input so
;; package dependency builds cannot observe stale sources from an earlier
;; image in the same process. Refs #5212, #5213, #2754.
(defstruct TlciNativeMacroCapture
  (identity String)
  (params ast.AstMacroParamList)
  (result-kind i64)
  (body i64))

(define (embedded-native-macro-result-kind
  [context : (& context TlciNativeSourceContext)]
  [ret : ast.AstType])
  (:cold) : i64
  (match ret
    [(Var name)
      (if (and
        (>= name 0)
        (or (= name context.module-id) (= name context.lower-module-id)))
        1
        (if (and
          (>= name 0)
          (or (= name context.decls-id) (= name context.lower-decls-id)))
          2
          0))]
    [_ 0]))

;; Compile-time let-local session slots for the body currently compiling
;; (let* scoping; the length is saved and restored around nested bodies).
;; Names are source spellings looked up newest-first so later bindings
;; shadow earlier ones. Module generators can bind a broad public surface in
;; one let (vector's full family currently exceeds 32), so keep this aligned
;; with the host session's immediate-slot budget. Refs #5603, #6556.
(define native-locals-cap : i64
  64)
(define native-local-names : (__tl_dyn-array String)
  (__tl_make-array String native-locals-cap))
(define native-local-bools : (__tl_dyn-array bool)
  (__tl_make-array bool native-locals-cap))
(define embedded-native-local-len : (__tl_dyn-array i64)
  (__tl_make-array 0))

;; Compile-time i64 locals for the body currently compiling: a binder arm of a
;; computed integer match binds the scrutinee's generated i64 variable, so a
;; later `(comptime.expr-int n)` reads the count as data instead of a literal.
;; A scalar `let` binding over comptime data joins the same table, which is why
;; the budget is well above what binder arms alone need: the scanner
;; bodies bind six at once, while the shared format-spec plan keeps its option
;; scalars live beside the existing display-dispatch probes. Keep the producer
;; table aligned with the host session's immediate-slot budget. Refs #5617,
;; #5701, #6646.
(define native-data-locals-cap : i64
  64)
(define native-data-local-names : (__tl_dyn-array String)
  (__tl_make-array String native-data-locals-cap))
(define native-data-local-texts : (__tl_dyn-array String)
  (__tl_make-array String native-data-locals-cap))
(define native-data-local-len : (__tl_dyn-array i64)
  (__tl_make-array 0))

;; Serial number for generated i64 temporaries; unique names keep an arm body's
;; own temporaries from shadowing a scrutinee its default arm still reads.
(define native-temp-seq : (__tl_dyn-array i64)
  (__tl_make-array 0))

(define (native-locals-reset!)
  (:cold) : unit
  (set! (array-ref embedded-native-local-len 0) 0)
  (set! (array-ref native-data-local-len 0) 0)
  (set! (array-ref native-temp-seq 0) 0))

(define (native-temp-name!)
  (:cold) : String
  (let
    [seq : i64 (array-ref native-temp-seq 0)]
    (set! (array-ref native-temp-seq 0) (+ seq 1))
    (str_cat.str-cat "k" (string.int->string seq))))

;; Source spelling for a plain interned id, or "" for an expansion-produced
;; (hygienic/structural) id that has no plain pool slot.
(define (native-intern-str
  [context : (& context TlciNativeSourceContext)]
  [id : i64])
  (:cold) : String
  (ci.intern-compat-state-syntax-name-text-or context.intern-state id ""))

;; The generated i64 variable of a compile-time data local, or "" when unbound.
(define (native-data-local-text [name : String])
  (:cold) : String
  (if (= (string.string-length (& name)) 0)
    ""
    (let
      [index : i64 (- (array-ref native-data-local-len 0) 1)]
      [found : i64 -1]
      (while (and (< found 0) (>= index 0))
        (if (string.eq (array-ref native-data-local-names index) name)
          (set! found index)
          (-= index 1)))
      (if (< found 0)
        ""
        (string.copy (& (array-ref native-data-local-texts found)))))))

;; Bind `name` to the generated i64 variable `text`; false when the slot budget
;; is exhausted or `name` is empty (the caller then keeps the fallback shell).
(define (native-data-local-push! [name : String] [text : String])
  (:cold) : bool
  (let
    [slot : i64 (array-ref native-data-local-len 0)]
    (if (or
      (= (string.string-length (& name)) 0)
      (>= slot native-data-locals-cap))
      false
      (begin
        (set! (array-ref native-data-local-names slot) name)
        (set! (array-ref native-data-local-texts slot) text)
        (set! (array-ref native-data-local-len 0) (+ slot 1))
        true))))

;; The session-slot index of a let-bound local, or -1 when unbound.
(define (native-local-index [name : String])
  (:cold) : i64
  (if (= (string.string-length (& name)) 0)
    -1
    (let
      [index : i64 (- (array-ref embedded-native-local-len 0) 1)]
      [found : i64 -1]
      (while (and (< found 0) (>= index 0))
        (if (string.eq (array-ref native-local-names index) name)
          (set! found index)
          (-= index 1)))
      found)))

;; Bind `name` into the next session slot; returns the slot, or -1 when the
;; slot budget is exhausted or `name` is empty (the caller keeps the fallback).
(define (native-local-push-kind! [name : String] [boolean? : bool])
  (:cold) : i64
  (let
    [slot : i64 (array-ref embedded-native-local-len 0)]
    (if (or (= (string.string-length (& name)) 0) (>= slot native-locals-cap))
      -1
      (begin
        (set! (array-ref native-local-names slot) name)
        (set! (array-ref native-local-bools slot) boolean?)
        (set! (array-ref embedded-native-local-len 0) (+ slot 1))
        slot))))

(define (native-local-push! [name : String])
  (:cold) : i64
  (native-local-push-kind! name false))

;; A pattern binder's local slot, or -1 for an expansion-produced (hygienic)
;; binder that has no source spelling: such a pattern stays interpreted.
(define (native-binder-push!
  [context : (& context TlciNativeSourceContext)]
  [bind-id : i64])
  (:cold) : i64
  (if (and (>= bind-id 0) (< bind-id (ci.intern-capacity)))
    (native-local-push! (native-intern-str context bind-id))
    -1))

(defstruct TlciNativeMacroCaptures
  (slots (__tl_dyn-array TlciNativeMacroCapture))
  (len i64))

(define (tlci-native-macro-captures-new)
  (:cold) : TlciNativeMacroCaptures
  (TlciNativeMacroCaptures (__tl_make-array TlciNativeMacroCapture 0) 0))

(define (tlci-native-macro-captures-copy-range!
  [dst : (&mut dst (__tl_dyn-array TlciNativeMacroCapture))]
  [src : (& src (__tl_dyn-array TlciNativeMacroCapture))]
  [index : i64]
  [count : i64])
  (:cold) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))
    (tlci-native-macro-captures-copy-range! dst src (+ index 1) count)))

(define (tlci-native-macro-captures-grow!
  [captures : (&mut captures TlciNativeMacroCaptures)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length captures.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array TlciNativeMacroCapture)
      (__tl_make-array TlciNativeMacroCapture new-cap)]
    (tlci-native-macro-captures-copy-range!
      (&mut bigger)
      (& captures.slots)
      0
      captures.len)
    (set! captures.slots bigger)))

(define (tlci-native-macro-captures-push!
  [captures : (&mut captures TlciNativeMacroCaptures)]
  [capture : TlciNativeMacroCapture])
  (:cold) : unit
  (when
    (>= captures.len (array-length captures.slots))
    (tlci-native-macro-captures-grow! captures))
  (let
    [index : i64 captures.len]
    (set! (array-ref captures.slots index) capture)
    (set! captures.len (+ index 1))))

(define (embedded-stdlib-tlci-unwrap-expr
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : ast.AstExpr
  (match (ast.ast-node-pool-context-expr-get context.pools node)
    [(MacroExpansion inner _ _)
      (embedded-stdlib-tlci-unwrap-expr context inner)]
    [_ (ast.ast-node-pool-context-expr-get context.pools node)]))

;; Is this template position an unquote? Its substituted value already carries
;; the caller's span, so the template span only applies when it does not --
;; `ctfe-quote-preserve-unquoted-source-span?` states the same rule for the
;; interpreted quote.
(define (native-unquote-template-node?
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : bool
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Unquote _) true]
    [_ false]))

;; A reference selects an operand only while its parameter is visible.
(define (embedded-stdlib-tlci-param-index
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [name-id : i64])
  (:cold) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index params.len))
      (match (array-ref params.slots index)
        [(Param pname _ _ _)
          (if (= pname name-id)
            (set! found index)
            unit)])
      (+= index 1))
    (if (and
      (>= found 0)
      (or
        (> (array-ref embedded-native-local-len 0) 0)
        (> (array-ref native-data-local-len 0) 0)))
      (let
        [name : String (native-intern-str context name-id)]
        (if (or
          (>= (native-local-index (string.copy (& name))) 0)
          (not (string.eq (native-data-local-text name) "")))
          -1
          found))
      found)))

(define embedded-stdlib-tlci-native-report-count : (__tl_dyn-array i64)
  (__tl_make-array 0))

;; A native entry can still hand single arms back to the interpreter: an arm
;; body outside the supported subset compiles to ok-with-no-result instead of
;; poisoning the whole entry. That is deliberate -- partial nativeness is still
;; a win -- but it makes the native entry count an upper bound on coverage, so
;; the emitted arm carries a marker comment and the producer reports how many
;; such sites and entries the image contains. Refs #5596.
(define native-interpreted-arm-marker : String
  ";; tlci-interpreted-arm")

(define (native-interpreted-arm-code) : String
  "  ;; tlci-interpreted-arm\n  0\n")

;; Why the last body compiled fell back to a registration shell. The producer
;; decides eligibility across a dozen return points, so the reason is recorded
;; where the decision is actually made (rather than inferred afterwards from
;; the body's AST) and reported per identity. It never reaches generated text,
;; so images stay byte-identical. Refs #5596.
(define native-fallback-reason : (__tl_dyn-array String)
  (__tl_make-array ""))

;; Per-identity shell reasons for this image, one `identity<TAB>reason` line
;; each. The build tool prints them on request; nothing here reaches generated
;; text, so the image stays byte-identical either way.
(define embedded-stdlib-tlci-native-report-reasons : (__tl_dyn-array String)
  (__tl_make-array ""))

;; Opt-in second-pass diagnostics for fallback shells. The emitting pass above
;; stays first-writer-wins and is the sole authority for generated bytes. When
;; enabled by the build tool, each shell is walked again with neutral recovery
;; values: a rejected child records its blocker but returns an inert placeholder
;; so later siblings are still inspected. No text from this pass reaches the
;; package source or image. Refs #5742.
(define embedded-native-full-blocker-report-enabled : bool
  false)
(define embedded-native-full-blocker-diagnostic-active : bool
  false)
(define native-full-blocker-cap : i64
  256)
(define native-full-blockers : (__tl_dyn-array String)
  (__tl_make-array String native-full-blocker-cap))
(define native-full-blocker-len : i64
  0)
(define native-full-blocker-events : i64
  0)
(define native-full-walked : (__tl_dyn-array String)
  (__tl_make-array String native-full-blocker-cap))
(define native-full-walked-len : i64
  0)
(define native-full-blocker-overflow : bool
  false)
(define native-full-walked-overflow : bool
  false)

;; Full-mode lines are explicit about polarity:
;;   identity<TAB>blocked<TAB>capability
;;   identity<TAB>walked<TAB>capability
;; The default report above remains byte-for-byte unchanged.
(define embedded-stdlib-tlci-native-report-full-reasons : (__tl_dyn-array
    String)
  (__tl_make-array ""))

(define (embedded-native-full-blocker-report-set! [enabled : bool])
  (:cold) : unit
  (set! embedded-native-full-blocker-report-enabled enabled))

(define (native-full-string-set-contains?
  [items : (& items (__tl_dyn-array String))]
  [len : i64]
  [item : (& item str)])
  (:cold) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index len))
      (if (string.eq (& (array-ref items index)) item)
        (set! found true)
        (+= index 1)))
    found))

(define (native-full-string-set-add!
  [items : (&mut items (__tl_dyn-array String))]
  [len : i64]
  [item : (& item str)])
  (:cold) : i64
  (if (or
    (>= len native-full-blocker-cap)
    (native-full-string-set-contains? (& items) len item))
    len
    (begin
      (set! (array-ref items len) (string.copy item))
      (+ len 1))))

(define (native-full-blocker-reset!)
  (:cold) : unit
  (set! native-full-blocker-len 0)
  (set! native-full-blocker-events 0)
  (set! native-full-walked-len 0)
  (set! native-full-blocker-overflow false)
  (set! native-full-walked-overflow false))

(define (native-full-walked-note! [capability : String])
  (:cold) : unit
  (when
    embedded-native-full-blocker-diagnostic-active
    (when
      (and
        (>= native-full-walked-len native-full-blocker-cap)
        (not
          (native-full-string-set-contains?
            (& native-full-walked)
            native-full-walked-len
            capability)))
      (set! native-full-walked-overflow true))
    (set!
      native-full-walked-len
      (native-full-string-set-add!
        (&mut native-full-walked)
        native-full-walked-len
        capability))))

;; First writer wins: the outermost walker that gives up would otherwise
;; overwrite the specific inner construct that actually failed.
(define (native-fallback-reason-note! [reason : String])
  (:cold) : unit
  (if embedded-native-full-blocker-diagnostic-active
    (begin
      (+= native-full-blocker-events 1)
      (when
        (and
          (>= native-full-blocker-len native-full-blocker-cap)
          (not
            (native-full-string-set-contains?
              (& native-full-blockers)
              native-full-blocker-len
              reason)))
        (set! native-full-blocker-overflow true))
      (set!
        native-full-blocker-len
        (native-full-string-set-add!
          (&mut native-full-blockers)
          native-full-blocker-len
          reason)))
    (let
      [empty : bool
        (= (string.string-length (& (array-ref native-fallback-reason 0))) 0)]
      (when empty (set! (array-ref native-fallback-reason 0) reason)))))

;; Recovery helpers are used only at explicit give-up leaves. The normal pass
;; retains its load-bearing failure sentinels; diagnostic mode substitutes a
;; neutral value so the parent can keep walking other children.
(define (native-fallback-opened [reason : String])
  (:cold) : i64
  (native-fallback-reason-note! reason)
  (if embedded-native-full-blocker-diagnostic-active
    0
    -1))

(define (native-fallback-code [reason : String])
  (:cold) : String
  (native-fallback-reason-note! reason)
  (if embedded-native-full-blocker-diagnostic-active
    "  0\n"
    ""))

(define (native-fallback-unreported-since? [blockers-before : i64])
  (:cold) : bool
  (if embedded-native-full-blocker-diagnostic-active
    (= native-full-blocker-events blockers-before)
    (= (string.string-length (& (array-ref native-fallback-reason 0))) 0)))

;; The source-level spelling of an expression node, for the reason string.
(define (native-expr-kind-name [e : ast.AstExpr])
  (:cold) : String
  (match e
    [(Literal (Float _)) "float-literal"]
    [(or (MacroExpansion _ _ _) (TypeLiteral _) (ForOwnedState _)
         (ForOwnedStep _) (SpmdBroadcast _ _) (SpmdShuffle _ _)
         (SpmdProgramIndex) (SpmdProgramCount) (BinaryData _) (ProgramArgc)
         (ProgramArgv) (ProgramEnvp) (CpuIdEax _ _) (CpuIdEbx _ _)
         (CpuIdEcx _ _) (CpuIdEdx _ _) (Xgetbv _) (Syscall _))
      "unclassified"]
    [_ (ast.ast-expr-kind-name (& e))]))

;: Entries that compiled natively but still contain at least one interpreted
;: arm site.
(define embedded-stdlib-tlci-native-report-partial-count : (__tl_dyn-array i64)
  (__tl_make-array 0))

;: Interpreted arm sites across every native entry in the image.
(define embedded-stdlib-tlci-native-report-interpreted-arms : (__tl_dyn-array
    i64)
  (__tl_make-array 0))

;: How many non-overlapping occurrences of `needle` appear in `text`.
(define (embedded-native-count-occurrences
  [text : (& text str)]
  [needle : String])
  (:cold) : i64
  (let
    [needle-len : i64 (string.string-length needle)]
    [limit : i64 (string.string-length text)]
    [index : i64 0]
    [count : i64 0]
    (when
      (> needle-len 0)
      (while (<= (+ index needle-len) limit)
        (if (string.is-string-prefix-at text needle index)
          (begin
            (+= count 1)
            (+= index needle-len))
          (+= index 1))))
    count))

(define (tlci-native-macro-capture-slot
  [captures : (& captures TlciNativeMacroCaptures)]
  [identity : (& identity str)])
  (:cold) : i64
  (let
    [count : i64 captures.len]
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index count))
      (if (string.eq
        (__tl-project-field (array-ref captures.slots index) identity)
        identity)
        (set! found index)
        (+= index 1)))
    found))

;; Instance-proof producer result: callers across import spellings match on
;; this producer-owned enum and receive raw bytes.
(defenum ResultProducerBytes
  (:must-use)
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (clone-result-producer-bytes [value : (& ResultProducerBytes)])
  (:cold) : ResultProducerBytes
  (match value
    [(Ok bytes) (Ok (tlci_core.tlci-copy-bytes bytes))]
    [(Err message) (Err (string.copy message))]))

;; Per-body op budget. A template node costs its construction op plus the
;; span op that rebuilds the parser's wrapper, so a body needs about two ops
;; per template node; a 4096 cap drops `stdlib.text_buf_family/owned` back to a
;; registration shell.
(define native-ops-cap : i64
  8192)

;; Large native arms use bounded chunks only when necessary; ordinary entries
;; retain their exact legacy nested source shape.
(define native-op-chunk-cap : i64
  256)

(define (native-ops-push!
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))]
  [line : String])
  (:cold) : unit
  (let
    [slot : i64 (array-ref ops-count 0)]
    (when
      (< slot native-ops-cap)
      (set! (array-ref ops slot) line)
      (set! (array-ref ops-count 0) (+ slot 1)))))

(define (native-op-call
  [op : String]
  [arg-a : String]
  [arg-b : String]
  [arg-c : String])
  (:cold) : String
  (str_cat.str-cat
    "(comptime-host-"
    op
    " host session "
    arg-a
    " "
    arg-b
    " "
    arg-c
    ")"))

;; Render a neutral callback call as one link in the legacy nested data-probe
;; chain. The data-value paths still close one let/if pair per operation.
(define (native-op-open-from-call [status-index : i64] [call : (& call str)])
  (:cold) : String
  (let
    [sname : String (str_cat.str-cat "q" (string.int->string status-index))]
    (str_cat.str-cat
      "  (let ["
      (string.copy (& sname))
      " : i64 "
      (string.copy call)
      "] (if (not (= "
      (string.copy (& sname))
      " 0)) "
      sname
      "\n")))

(define (native-name-arg [name : (& name str)])
  (:cold) : String
  (string.concat3-borrowed
    "(cast (unsafe (ptr->int (string-data \""
    name
    "\"))) : i64)"))

;; Emit the push for an unquoted name in template/computed position: a macro
;; parameter pushes its operand, while a let-bound local pushes its session
;; slot. Returns 1, or -1 when the name is unbound. Refs #5603.
(define (native-unquote-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [pname : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [param : i64 (embedded-stdlib-tlci-param-index context params pname)]
    (if (>= param 0)
      (begin
        (native-push-op! ops ops-count push-operand (string.int->string param))
        1)
      (let
        [slot : i64 (native-local-index (native-intern-str context pname))]
        (if (< slot 0)
          -1
          (begin
            (native-push-op! ops ops-count local-get (string.int->string slot))
            1))))))

;; Emit neutral callback calls for one eligible body into `ops`; returns the
;; count of emitted operations, or -1 when the body is outside the subset.
;; Quasiquoted bodies go through the general template walker; plain bodies may
;; be a macro parameter (the identity transformer), a `(comptime.expr-var
;; "name")` builder call, or one of the expr-list fold intrinsics.
(define (native-body-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(Quasiquote quoted)
      (native-template-ops context params quoted ops ops-count)]
    [(Var pname)
      (let
        [param : i64 (embedded-stdlib-tlci-param-index context params pname)]
        (if (< param 0)
          -1
          (begin
            (native-push-op!
              ops
              ops-count
              push-operand
              (string.int->string param))
            1)))]
    [(Call fold-func fold-args)
      ;; Plain (not quasiquoted) call to the expr-list fold intrinsic: the
      ;; and/or shape. The host op mirrors the interpreted fold exactly, so
      ;; the whole expansion is one dispatch.
      (match (embedded-stdlib-tlci-unwrap-expr context fold-func)
        [(Var fold-head)
          (if (and
            (or
              (string.eq
                (native-intern-str context fold-head)
                "comptime.expr-clause-list-fold-if")
              (string.eq
                (native-intern-str context fold-head)
                "expr-clause-list-fold-if"))
            (= (ast.ast-expr-list-len (& fold-args)) 3))
            (let
              [clauses-index : i64
                (native-var-param-index
                  context
                  params
                  (ast.ast-expr-list-get (& fold-args) 0 0))]
              [missing-opened : i64
                (native-computed-expr-ops
                  context
                  params
                  (ast.ast-expr-list-get (& fold-args) 1 0)
                  ops
                  ops-count)]
              [else-not-final-opened : i64
                (native-computed-expr-ops
                  context
                  params
                  (ast.ast-expr-list-get (& fold-args) 2 0)
                  ops
                  ops-count)]
              (if (or
                (< clauses-index 0)
                (< missing-opened 0)
                (< else-not-final-opened 0))
                -1
                (begin
                  (native-ops-push!
                    ops
                    ops-count
                    (native-op-call
                      (tlci_core.tlci-host-callback-name
                        expr-clause-list-fold-if)
                      (string.int->string clauses-index)
                      "0"
                      "0"))
                  (+ missing-opened else-not-final-opened 1))))
            (if (and
              (or
                (string.eq
                  (native-intern-str context fold-head)
                  "comptime.expr-list-fold-if")
                (string.eq
                  (native-intern-str context fold-head)
                  "expr-list-fold-if"))
              (= (ast.ast-expr-list-len (& fold-args)) 4))
              (let
                [items-index : i64
                  (native-var-param-index
                    context
                    params
                    (ast.ast-expr-list-get (& fold-args) 0 0))]
                [when-true : i64
                  (native-expr-bool-flag
                    context
                    (ast.ast-expr-list-get (& fold-args) 1 0))]
                [when-false : i64
                  (native-expr-bool-flag
                    context
                    (ast.ast-expr-list-get (& fold-args) 2 0))]
                [continue-flag : i64
                  (native-bool-literal-flag
                    context
                    (ast.ast-expr-list-get (& fold-args) 3 0))]
                (if (or
                  (< items-index 0)
                  (< when-true 0)
                  (< when-false 0)
                  (< continue-flag 0))
                  -1
                  (begin
                    (native-ops-push!
                      ops
                      ops-count
                      (native-op-call
                        (tlci_core.tlci-host-callback-name expr-bool-literal)
                        (string.int->string when-true)
                        "0"
                        "0"))
                    (native-ops-push!
                      ops
                      ops-count
                      (native-op-call
                        (tlci_core.tlci-host-callback-name expr-bool-literal)
                        (string.int->string when-false)
                        "0"
                        "0"))
                    (native-ops-push!
                      ops
                      ops-count
                      (native-op-call
                        (tlci_core.tlci-host-callback-name expr-list-fold-if)
                        (string.int->string items-index)
                        (string.int->string continue-flag)
                        "0"))
                    3)))
              (let
                [var-name : String (native-expr-var-name context body-node)]
                (if (= (string.string-length var-name) 0)
                  -1
                  (begin
                    (native-push-op!
                      ops
                      ops-count
                      expr-var
                      (native-name-arg (& var-name))
                      (string.int->string (string.string-length var-name))
                      "1")
                    1)))))]
        [_ -1])]
    [_ -1]))

;: The literal name of a (comptime.expr-var "name") argument; "" otherwise.
(define (native-expr-var-name
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call var-func var-args)
      (match (embedded-stdlib-tlci-unwrap-expr context var-func)
        [(Var var-head)
          (if (and
            (or
              (string.eq
                (native-intern-str context var-head)
                "comptime.expr-var")
              (string.eq (native-intern-str context var-head) "expr-var"))
            (= (ast.ast-expr-list-len (& var-args)) 1))
            (match (embedded-stdlib-tlci-unwrap-expr
              context
              (ast.ast-expr-list-get (& var-args) 0 0))
              [(Literal lit)
                (match lit
                  [(String text) (native-intern-str context text)]
                  [_ ""])]
              [_ ""])
            "")]
        [_ ""])]
    [_ ""]))

;: 1/0 for a (comptime.expr-bool <literal>) argument; -1 otherwise.
(define (native-expr-bool-flag
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call bool-func bool-args)
      (match (embedded-stdlib-tlci-unwrap-expr context bool-func)
        [(Var bool-head)
          (if (and
            (or
              (string.eq
                (native-intern-str context bool-head)
                "comptime.expr-bool")
              (string.eq (native-intern-str context bool-head) "expr-bool"))
            (= (ast.ast-expr-list-len (& bool-args)) 1))
            (native-bool-literal-flag
              context
              (ast.ast-expr-list-get (& bool-args) 0 0))
            -1)]
        [_ -1])]
    [_ -1]))

;: 1/0 for a literal bool node; -1 otherwise.
(define (native-bool-literal-flag
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Literal lit)
      (match lit
        [(Bool flag)
          (if flag
            1
            0)]
        [_ -1])]
    [_ -1]))

;; Escape `text` for embedding inside a generated source string literal. The
;; generated transformer source is re-lexed by the ordinary lexer, whose
;; string escapes are \\, \", \n, \t, and \r.
(define (embedded-native-escape-string [text : (& text str)])
  (:cold) : String
  (let
    [out : String ""]
    [length : i64 (string.string-length text)]
    (for [index (iterator.range 0 length)]
      (let
        [c : char (string.string-ref text index)]
        (cond
          [(= c '\\') (set! out (str_cat.str-cat out "\\\\"))]
          [(= c '"') (set! out (str_cat.str-cat out "\\\""))]
          [(= c '\n') (set! out (str_cat.str-cat out "\\n"))]
          [(= c '\t') (set! out (str_cat.str-cat out "\\t"))]
          [(= c '\r') (set! out (str_cat.str-cat out "\\r"))]
          [else
            (set! out (str_cat.str-cat out (string.substring text index 1)))])))
    out))

;; Push one neutral host-op call, keeping operation order stable across the
;; whole entry; consumers choose nested-data or flat-status rendering later.
(define (native-template-push!
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))]
  [op : String]
  [arg-a : String]
  [arg-b : String]
  [arg-c : String])
  (:cold) : unit
  (native-ops-push! ops ops-count (native-op-call op arg-a arg-b arg-c)))

;; AstBinOp ordinal contract shared with the host callback consumer; the
;; embedded image and its consumer are always the same source-bound binary.
(define (native-binop-ordinal [op : ast.AstBinOp])
  (:cold) : i64
  (match op
    [(Add) 0]
    [(Sub) 1]
    [(Mul) 2]
    [(Div) 3]
    [(Mod) 4]
    [(Eq) 5]
    [(Ne) 6]
    [(Lt) 7]
    [(Le) 8]
    [(Gt) 9]
    [(Ge) 10]
    [(And) 11]
    [(Or) 12]
    [(BitAnd) 13]
    [(BitOr) 14]
    [(BitXor) 15]
    [(Shl) 16]
    [(Shr) 17]))

(define (native-unop-ordinal [op : ast.AstUnOp])
  (:cold) : i64
  (match op
    [(Neg) 0]
    [(Not) 1]
    [(BitNot) 2]))

(define (native-comparison-spelling [ordinal : i64])
  (:cold) : String
  (cond
    [(= ordinal 5) "="]
    [(= ordinal 6) "!="]
    [(= ordinal 7) "<"]
    [(= ordinal 8) "<="]
    [(= ordinal 9) ">"]
    [(= ordinal 10) ">="]
    [else "="]))

;; Descriptor for a template expression lowered uniformly: walk its Expr and
;; TypeId children in payload order via `ast-expr-children`, bail on -1, and
;; push one host callback with fixed immediates.
(defstruct EmbeddedNativeTemplateOpSpec
  (op String)
  (arg-a String)
  (arg-b String)
  (arg-c String))

(define (native-op-spec [op : String] [arg-a : String])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (EmbeddedNativeTemplateOpSpec op arg-a "0" "0"))

(define (native-text-op-spec
  [op : String]
  [text : (& text str)]
  [escape? : bool])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (EmbeddedNativeTemplateOpSpec
    op
    (if escape?
      (native-name-arg (embedded-native-escape-string text))
      (native-name-arg text))
    (string.int->string (string.string-length text))
    "0"))

(define (native-name-op-spec
  [context : (& context TlciNativeSourceContext)]
  [op : String]
  [name-id : i64])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (if (not (ci.intern-renderable-id? name-id))
    (native-op-spec "" "0")
    (let
      [name : String (native-intern-str context name-id)]
      (native-text-op-spec op (& name) false))))

;; Per-variant TLCI host callback name for uniform zero-immediate template
;; expressions whose children walk in payload order via `ast-expr-children`.
(define (native-template-uniform-callback [expr : (& expr ast.AstExpr)])
  (:cold) : String
  (match expr
    [(Break) (tlci_core.tlci-host-callback-name expr-break)]
    [(Continue) (tlci_core.tlci-host-callback-name expr-continue)]
    [(If _ _ _) (tlci_core.tlci-host-callback-name expr-if)]
    [(ArraySet _ _ _) (tlci_core.tlci-host-callback-name expr-array-set)]
    [(ArrayTake _ _ _) (tlci_core.tlci-host-callback-name expr-array-take)]
    [(Return _) (tlci_core.tlci-host-callback-name expr-return)]
    [(Box _) (tlci_core.tlci-host-callback-name expr-box)]
    [(BoxGet _) (tlci_core.tlci-host-callback-name expr-box-get)]
    [(BoxTake _) (tlci_core.tlci-host-callback-name expr-box-take)]
    [(PtrRead _) (tlci_core.tlci-host-callback-name expr-ptr-read)]
    [(PtrAddrOf _) (tlci_core.tlci-host-callback-name expr-ptr-addr-of)]
    [(PtrToInt _) (tlci_core.tlci-host-callback-name expr-ptr-to-int)]
    [(IntToPtr _ _) (tlci_core.tlci-host-callback-name expr-int-to-ptr)]
    [(StringData _) (tlci_core.tlci-host-callback-name expr-string-data)]
    [(PtrWrite _ _) (tlci_core.tlci-host-callback-name expr-ptr-write)]
    [(PtrOffset _ _) (tlci_core.tlci-host-callback-name expr-ptr-offset)]
    [(PtrCast _ _) (tlci_core.tlci-host-callback-name expr-ptr-cast)]
    [(ArrayData _) (tlci_core.tlci-host-callback-name expr-array-data)]
    [(StringFromBytes _ _)
      (tlci_core.tlci-host-callback-name expr-string-from-bytes)]
    [(Comptime _) (tlci_core.tlci-host-callback-name expr-comptime)]
    [(Cast _ _) (tlci_core.tlci-host-callback-name expr-cast)]
    [(Ann _ _) (tlci_core.tlci-host-callback-name expr-ann)]
    [(ArrayRef _ _) (tlci_core.tlci-host-callback-name expr-array-ref)]
    [(Replace _ _) (tlci_core.tlci-host-callback-name expr-replace)]
    [(ArrayPush _ _) (tlci_core.tlci-host-callback-name expr-array-push)]
    [(MakeArray _ _) (tlci_core.tlci-host-callback-name expr-make-array)]
    [(FixedMakeArray _ _)
      (tlci_core.tlci-host-callback-name expr-fixed-make-array)]
    [_ ""]))

;; Append the `<flag>:<name>\n` payload record the host reads a template
;; binder name from.
(define (native-binder-record
  [context : (& context TlciNativeSourceContext)]
  [payload : (& payload str)]
  [name-id : i64]
  [flag : bool])
  (:cold) : EmbeddedNativePayloadResult
  (if (not (ci.intern-renderable-id? name-id))
    EmbeddedNativePayloadUnrenderable
    (EmbeddedNativePayloadOk
      (str_cat.str-cat
        (string.copy payload)
        (if flag
          "1:"
          "0:")
        (native-intern-str context name-id)
        "\n"))))

(define (native-reduce-op-ordinal [op : ast.AstReduceOp])
  (:cold) : i64
  (match op
    [(Sum) 0]
    [(Min) 1]
    [(Max) 2]
    [(All) 3]
    [(Any) 4]))

;; A binder-bearing node rebuilt by expr-binder-node from its children in
;; payload order: form ordinal `form` (see `host-binder-skeleton`) with reduce
;; operator ordinal `op`, and binder names `first`/`second` (-1 when absent),
;; which the host marks as template source like the interpreted quote does.
(define (native-binder-op-spec
  [context : (& context TlciNativeSourceContext)]
  [form : i64]
  [op : i64]
  [first : i64]
  [second : i64])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (match (if (< first 0)
    (EmbeddedNativePayloadOk "")
    (match (native-binder-record context "" first false)
      [(EmbeddedNativePayloadOk one)
        (if (< second 0)
          (EmbeddedNativePayloadOk one)
          (native-binder-record context (& one) second false))]
      [(EmbeddedNativePayloadUnrenderable) EmbeddedNativePayloadUnrenderable]))
    [(EmbeddedNativePayloadOk text)
      (EmbeddedNativeTemplateOpSpec
        (tlci_core.tlci-host-callback-name expr-binder-node)
        (string.int->string (+ (* form 8) op))
        (native-name-arg (embedded-native-escape-string (& text)))
        (string.int->string (string.string-length (& text))))]
    [(EmbeddedNativePayloadUnrenderable) (native-op-spec "" "0")]))

;; Map every uniform template expression (zero-immediate or scalar/name
;; immediate) to its callback descriptor; empty `op` marks unsupported nodes.
(define (native-template-uniform-spec
  [context : (& context TlciNativeSourceContext)]
  [expr : (& expr ast.AstExpr)])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (match expr
    [(Var name-id)
      (native-name-op-spec
        context
        (tlci_core.tlci-host-callback-name expr-var)
        name-id)]
    [(StructGet _ field)
      (native-name-op-spec
        context
        (tlci_core.tlci-host-callback-name expr-struct-get)
        field)]
    [(Set name-id _)
      (native-name-op-spec
        context
        (tlci_core.tlci-host-callback-name expr-set-var)
        name-id)]
    [(StructSet _ field _)
      ;; Sentinel field id marks `(set! ,place value)`; see #6550.
      (if (and
        (>= context.unquote-set-target-id 0)
        (= field context.unquote-set-target-id))
        (native-op-spec
          (tlci_core.tlci-host-callback-name expr-set-from-place)
          "0")
        (native-name-op-spec
          context
          (tlci_core.tlci-host-callback-name expr-struct-set)
          field))]
    [(TupleRef _ index)
      (native-op-spec
        (tlci_core.tlci-host-callback-name expr-tuple-ref)
        (string.int->string index))]
    [(Binary op _ _)
      (native-op-spec
        (tlci_core.tlci-host-callback-name expr-binary-op)
        (string.int->string (native-binop-ordinal op)))]
    [(Unary op _)
      (native-op-spec
        (tlci_core.tlci-host-callback-name expr-unary-op)
        (string.int->string (native-unop-ordinal op)))]
    [(Borrow mutable lifetime-id _)
      (let
        [mut-flag : String
          (if mutable
            "1"
            "0")]
        (match (ast.ast-borrow-lifetime-from-id lifetime-id)
          [(Inferred)
            (native-op-spec
              (tlci_core.tlci-host-callback-name expr-borrow)
              mut-flag)]
          [(Named lid)
            (if (not (ci.intern-renderable-id? lid))
              (native-op-spec "" "0")
              (let
                [lname : String (native-intern-str context lid)]
                (EmbeddedNativeTemplateOpSpec
                  (tlci_core.tlci-host-callback-name expr-borrow)
                  mut-flag
                  (native-name-arg (& lname))
                  (string.int->string (string.string-length (& lname))))))]))]
    [(Foreach payload)
      (match payload
        [(Foreach index _ _ _ _) (native-binder-op-spec context 0 0 index -1)]
        [(Foreach2 outer _ _ _ inner _ _ _ _)
          (native-binder-op-spec context 1 0 outer inner)])]
    [(ForeachActive lane _) (native-binder-op-spec context 2 0 lane -1)]
    [(LaneValue _) (native-binder-op-spec context 3 0 -1 -1)]
    [(SpmdReduce payload)
      (match payload
        [(Reduce op index _ _ _ _ _)
          (native-binder-op-spec
            context
            4
            (native-reduce-op-ordinal op)
            index
            -1)])]
    [(SpmdScan payload)
      (match payload
        [(Scan op index _ _ _ prefix _ _ _ _)
          (native-binder-op-spec
            context
            5
            (native-reduce-op-ordinal op)
            index
            prefix)])]
    [(SpmdCompact payload)
      (match payload
        [(Compact index _ _ _ slot _ _ _ _)
          (native-binder-op-spec context 6 0 index slot)])]
    [(SpmdBroadcast _ _) (native-binder-op-spec context 7 0 -1 -1)]
    [(SpmdShuffle _ _) (native-binder-op-spec context 8 0 -1 -1)]
    [_ (native-op-spec (native-template-uniform-callback expr) "0")]))

;; Walk every Expr and TypeId child of `expr` in payload order via
;; `ast-expr-children`, bailing on -1, then push `spec` and return sum + 1.
(define (native-template-uniform-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [expr : ast.AstExpr]
  [spec : EmbeddedNativeTemplateOpSpec]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [children : ast.AstExprChildList (ast.ast-expr-children expr)]
    [index : i64 0]
    [opened : i64 0]
    [ok : bool true]
    (while (and ok (< index children.len))
      (let
        [child-opened : i64
          (match (ast.ast-expr-child-list-get
            (& children)
            index
            (ast.ast-expr-child-fallback))
            [(Expr child-id)
              (native-template-ops context params child-id ops ops-count)]
            [(TypeId type-id)
              (native-template-type-ops
                context
                params
                (ast.ast-node-pool-context-type-get context.pools type-id)
                ops
                ops-count)]
            ;; A binder form's inline type, which the interpreted quote keeps.
            [(Type ty)
              (native-template-type-ops context params ty ops ops-count)]
            [_ -1])]
        (if (< child-opened 0)
          (set! ok false)
          (begin
            (+= opened child-opened)
            (+= index 1)))))
    (if ok
      (begin
        (native-template-push!
          ops
          ops-count
          spec.op
          spec.arg-a
          spec.arg-b
          spec.arg-c)
        (+ opened 1))
      -1)))

;; The callback rebuilding a list-bearing template node, or an empty `op`
;; when `expr` is not one. A `with-arena` region is a template binder.
(define (native-template-list-spec
  [context : (& context TlciNativeSourceContext)]
  [expr : (& expr ast.AstExpr)])
  (:cold) : EmbeddedNativeTemplateOpSpec
  (match expr
    [(Call _ _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-call) "0")]
    [(While _ _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-while) "1")]
    [(Begin _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-begin) "0")]
    [(Tuple _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-tuple) "0")]
    [(Array _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-array) "0")]
    [(DynArray _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-array) "1")]
    [(BracketClause _)
      (native-op-spec
        (tlci_core.tlci-host-callback-name expr-bracket-clause)
        "0")]
    [(Unsafe _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-unsafe) "0")]
    [(InArena _ _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-scoped-list) "0")]
    [(WithEscape _ _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-scoped-list) "1")]
    [(WithScratch _)
      (native-op-spec (tlci_core.tlci-host-callback-name expr-scoped-list) "2")]
    [(WithRegion region _)
      (match (native-binder-record context "" region false)
        [(EmbeddedNativePayloadOk text)
          (EmbeddedNativeTemplateOpSpec
            (tlci_core.tlci-host-callback-name expr-scoped-list)
            "3"
            (native-name-arg (embedded-native-escape-string (& text)))
            (string.int->string (string.string-length (& text))))]
        [(EmbeddedNativePayloadUnrenderable) (native-op-spec "" "0")])]
    [_ (native-op-spec "" "0")]))

;; Lower template nodes carrying a spliceable `AstExprList` (`Begin`, `Tuple`,
;; `Array`, `DynArray`, `BracketClause`, `Unsafe`, `Call`, `While`, and the
;; scoped `in-arena`, `with-escape`, `with-scratch` and `with-arena` forms).
;; Returns -2 when `expr` is not one.
(define (native-template-list-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [expr : (& expr ast.AstExpr)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [spec : EmbeddedNativeTemplateOpSpec
      (native-template-list-spec context expr)]
    (if (= (string.string-length (& spec.op)) 0)
      (match expr
        [(WithRegion _ _) (native-fallback-opened "template-node:with-arena")]
        [_ -2])
      (let
        [head : i64
          (match expr
            [(or (Call h _) (While h _) (InArena h _) (WithEscape h _)) h]
            [_ -1])]
        [head-opened : i64
          (if (< head 0)
            0
            (native-template-ops context params head ops ops-count))]
        (if (< head-opened 0)
          -1
          (let
            [items-opened : i64
              (match expr
                [(or (Call _ items) (While _ items) (Begin items) (Tuple items)
                     (Array items) (DynArray items) (BracketClause items)
                     (Unsafe items) (InArena _ items) (WithEscape _ items)
                     (WithScratch items) (WithRegion _ items))
                  (native-template-args-ops context params items ops ops-count)]
                [_ -1])]
            (if (< items-opened 0)
              -1
              (begin
                (native-template-push!
                  ops
                  ops-count
                  spec.op
                  spec.arg-a
                  spec.arg-b
                  spec.arg-c)
                (+ head-opened items-opened 1)))))))))

;; Emit the op chain that pushes exactly one session-stack value for one
;; quasiquoted template node, mirroring the interpreted quote's reconstruction
;; of calls, if/begin/binary/unary forms, literals, plain symbols, unquoted
;; operands, and the intrinsic array nodes. Returns the number of opened op
;; lets, or -1 when the node is outside the supported template subset (the
;; caller then keeps the counted fallback shell). Refs #5596.
(define (native-template-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (native-full-walked-note!
    (str_cat.str-cat
      "template-node:"
      (native-expr-kind-name (embedded-stdlib-tlci-unwrap-expr context node))))
  (native-template-spanned-ops context params node ops ops-count))

;; `ctfe-quote-expr` gives every template node it reconstructs the template
;; node's own source views (its located span, then its view span when they
;; differ). A native expansion that dropped them handed lowering a differently
;; spanned tree than the interpreted one -- same instructions, different
;; located runtime-abort sites -- so apply each view here in the same order and
;; leave the node kinds themselves to `native-template-ops-inner`. A
;; MacroExpansion wrapper stays transparent, as the reconstruction has always
;; treated it.
(define (native-template-spanned-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [opened : i64
      (match (ast.ast-node-pool-context-expr-get context.pools node)
        [(MacroExpansion inner _ _)
          (native-template-spanned-ops context params inner ops ops-count)]
        [_ (native-template-ops-inner context params node ops ops-count)])]
    (match (ast.ast-node-pool-context-expr-own-span context.pools node)
      [(No) opened]
      [(Some located)
        (if (< opened 0)
          -1
          (let
            [view : ast.AstSourceSpan
              (match (ast.ast-node-pool-context-expr-view-span
                context.pools
                node)
                [(Some span) span]
                [(No) located])]
            [unquoted? : bool (native-unquote-template-node? context node)]
            (native-template-span-op! ops ops-count unquoted? located)
            (if (ast.ast-source-span-eq? located view)
              (+ opened 1)
              (begin
                (native-template-span-op! ops ops-count unquoted? view)
                (+ opened 2)))))])))

(define (native-template-span-op!
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))]
  [unquoted? : bool]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (native-template-push!
    ops
    ops-count
    (if unquoted?
      (tlci_core.tlci-host-callback-name expr-span-unquoted)
      (tlci_core.tlci-host-callback-name expr-span))
    (string.int->string (ast.ast-source-span-start-line span))
    (string.int->string (ast.ast-source-span-start-col span))
    (string.int->string
      (bit-or
        (shl (ast.ast-source-span-end-line span) 32)
        (ast.ast-source-span-end-col span)))))

;; Stage each child in order and skip the remaining operations on the first
;; unsupported child. Expansion retains the unrolled, straight-line staging.
(defmacro (native-op-sequence [steps : Expr ...]) : Expr
  (let
    [count : i64 (expr-list-length steps)]
    [names : ExprList (expr-list-empty)]
    [sum : Expr (comptime.expr-int 0)]
    [index : i64 0]
    (while (< index count)
      (let
        [name : Expr
          (comptime.expr-var
            (comptime.syntax-name-fresh
              (comptime.string-append "opened-" (comptime.int->string index))))]
        (set! names (expr-list-cons name names))
        (set! sum `(+ ,sum ,name))
        (+= index 1)))
    (let
      [result : Expr `(cast ,sum : i64)]
      [reverse-index : i64 0]
      (while (> index 0)
        (-= index 1)
        (let
          [name : Expr (expr-list-nth names reverse-index)]
          [step : Expr (expr-list-nth steps index)]
          (match name
            [(comptime.Expr.Var binding)
              (set!
                result
                (comptime.expr-let-scope
                  binding
                  `(cast ,step : i64)
                  `(if (< ,name 0)
                    -1
                    ,result)))]
            [_ (comptime-error "expected a generated operation binding")])
          (+= reverse-index 1)))
      result)))

;; Callback immediates omitted at the call site are zero.
(defmacro (native-push-op!
  [ops : Expr]
  [count : Expr]
  [callback : Expr]
  [immediates : Expr ...]) : Expr
  (let
    [size : i64 (expr-list-length immediates)]
    [a : Expr
      (if (> size 0)
        (expr-list-nth immediates 0)
        `"0")]
    [b : Expr
      (if (> size 1)
        (expr-list-nth immediates 1)
        `"0")]
    [c : Expr
      (if (> size 2)
        (expr-list-nth immediates 2)
        `"0")]
    `(native-template-push!
      ,ops
      ,count
      (tlci_core.tlci-host-callback-name ,callback)
      ,a
      ,b
      ,c)))

;; A resource scope: each binding's init and cleanup in order, then the
;; spliceable body list, rebuilt by expr-with-resource with the binder names
;; and move-aware marks as payload records, matching the interpreted quote's
;; binding list and body.
(define (native-template-resource-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [bindings : (& bindings ast.AstResourceBindingList)]
  [body : (& body ast.AstExprList)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [count : i64 (ast.ast-resource-binding-list-len bindings)]
    [payload : String ""]
    [opened : i64 0]
    (for [index (iterator.range 0 count)]
      (match (ast.ast-resource-binding-list-get
        bindings
        index
        (ast.ast-resource-binding-fallback))
        [(Binding name init cleanup move-aware?)
          (match (native-binder-record context (& payload) name move-aware?)
            [(EmbeddedNativePayloadOk next) (set! payload next)]
            [(EmbeddedNativePayloadUnrenderable)
              (return (native-fallback-opened "template-node:with"))])
          (let
            [binding-opened : i64
              (native-op-sequence
                (native-template-ops context params init ops ops-count)
                (native-template-ops context params cleanup ops ops-count))]
            (when (< binding-opened 0) (return -1))
            (+= opened binding-opened))]))
    (let
      [body-opened : i64
        (native-template-args-ops context params body ops ops-count)]
      (if (< body-opened 0)
        -1
        (begin
          (native-push-op!
            ops
            ops-count
            expr-with-resource
            (string.int->string count)
            (native-name-arg (embedded-native-escape-string (& payload)))
            (string.int->string (string.string-length (& payload))))
          (+ opened body-opened 1))))))

(define (native-template-ops-inner
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [expr : ast.AstExpr (embedded-stdlib-tlci-unwrap-expr context node)]
    (match (& expr)
      [(Unquote inner)
        (match (embedded-stdlib-tlci-unwrap-expr context inner)
          [(Var pname) (native-unquote-ops context params pname ops ops-count)]
          ;; Any other unquoted operand is a computed comptime expression whose
          ;; value substitutes into the template, matching the interpreted
          ;; quote's unquote step. Refs #5617.
          [_ (native-computed-expr-ops context params inner ops ops-count)])]
      [(Literal lit)
        (let
          [spec : EmbeddedNativeTemplateOpSpec
            (match lit
              [(Bool flag)
                (native-op-spec
                  (tlci_core.tlci-host-callback-name expr-bool-literal)
                  (if flag
                    "1"
                    "0"))]
              [(Int value text)
                (if (or
                  (= (string.string-length text) 0)
                  (string.eq text (string.int->string value)))
                  (native-op-spec
                    (tlci_core.tlci-host-callback-name expr-int-literal)
                    (string.int->string value))
                  (native-op-spec "" "0"))]
              [(String sid)
                (let
                  [text : String (native-intern-str context sid)]
                  (native-text-op-spec
                    (tlci_core.tlci-host-callback-name expr-string)
                    (& text)
                    true))]
              [(Char c)
                (native-op-spec
                  (tlci_core.tlci-host-callback-name expr-char-literal)
                  (string.int->string (cast c : i64)))]
              [(Unit)
                (native-op-spec
                  (tlci_core.tlci-host-callback-name expr-unit-literal)
                  "0")]
              [(Float text)
                (native-text-op-spec
                  (tlci_core.tlci-host-callback-name expr-float-literal)
                  text
                  true)]
              [_ (native-op-spec "" "0")])]
          (if (= (string.string-length (& spec.op)) 0)
            -1
            (begin
              (native-template-push!
                ops
                ops-count
                spec.op
                spec.arg-a
                spec.arg-b
                spec.arg-c)
              1)))]
      [(Match match-node)
        (match match-node
          [(Match scrutinee arms)
            (native-op-sequence
              (native-template-ops context params scrutinee ops ops-count)
              (native-template-match-arms-ops context params arms ops ops-count)
              (begin
                (native-push-op! ops ops-count expr-match)
                1))])]
      [(Let let-node)
        (match let-node
          [(Let bindings body)
            (native-push-op! ops ops-count let-binding-list-empty)
            (native-op-sequence
              (native-template-let-bindings-ops
                context
                params
                bindings
                0
                ops
                ops-count)
              (native-template-ops context params body ops ops-count)
              (begin
                (native-push-op! ops ops-count expr-let)
                2))])]
      [(WithResource resource-node)
        (match resource-node
          [(WithResource bindings body)
            (native-template-resource-ops
              context
              params
              bindings
              body
              ops
              ops-count)])]
      [(Lambda lambda-node)
        (match lambda-node
          [(Lambda lambda-params maybe-ret body)
            (match (native-template-lambda-param-payload context lambda-params)
              [(EmbeddedNativePayloadUnrenderable) -1]
              [(EmbeddedNativePayloadOk payload)
                (let
                  [param-count : i64 (ast.ast-param-list-len lambda-params)]
                  (native-op-sequence
                    (native-template-lambda-param-type-ops
                      context
                      params
                      lambda-params
                      0
                      ops
                      ops-count)
                    (match maybe-ret
                      [(No) 0]
                      [(Some ret-ty)
                        (native-template-type-ops
                          context
                          params
                          ret-ty
                          ops
                          ops-count)])
                    (native-template-ops context params body ops ops-count)
                    (begin
                      (native-push-op!
                        ops
                        ops-count
                        expr-lambda
                        (native-name-arg
                          (embedded-native-escape-string (& payload)))
                        (string.int->string (string.string-length (& payload)))
                        (string.int->string
                          (+
                            (* param-count 2)
                            (match maybe-ret
                              [(No) 0]
                              [(Some _) 1]))))
                      1)))])])]
      [_
        (let
          [list-opened : i64
            (native-template-list-ops context params (& expr) ops ops-count)]
          (if (not (= list-opened -2))
            list-opened
            (let
              [spec : EmbeddedNativeTemplateOpSpec
                (native-template-uniform-spec context (& expr))]
              (if (> (string.string-length (& spec.op)) 0)
                (native-template-uniform-ops
                  context
                  params
                  expr
                  spec
                  ops
                  ops-count)
                (native-fallback-opened
                  (str_cat.str-cat
                    "template-node:"
                    (native-expr-kind-name expr)))))))])))

;; Emit ops building one template argument/expression list: expr-list-empty,
;; then per item either list-append of a pushed template value or expr-splice
;; of a variadic operand's whole ExprList, matching the interpreted quote's
;; unquote-splicing step. Returns the opened op-let count or -1 when an item
;; is outside the supported subset.
(define (native-template-args-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [args : (& args ast.AstExprList)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [count : i64 (ast.ast-expr-list-len args)]
    [index : i64 0]
    [opened : i64 1]
    [ok : bool true]
    (native-push-op! ops ops-count expr-list-empty)
    (while (and ok (< index count))
      (let
        [item : i64 (ast.ast-expr-list-get args index 0)]
        (match (embedded-stdlib-tlci-unwrap-expr context item)
          [(UnquoteSplicing inner)
            (match (embedded-stdlib-tlci-unwrap-expr context inner)
              [(Var pname)
                (let
                  [param : i64
                    (embedded-stdlib-tlci-param-index context params pname)]
                  [slot : i64
                    (if (< param 0)
                      (native-local-index (native-intern-str context pname))
                      -1)]
                  (if (and (< param 0) (< slot 0))
                    (set! ok false)
                    (begin
                      (native-template-push!
                        ops
                        ops-count
                        (if (< param 0)
                          (tlci_core.tlci-host-callback-name local-get)
                          (tlci_core.tlci-host-callback-name push-operand))
                        (string.int->string
                          (if (< param 0)
                            slot
                            param))
                        "0"
                        "0")
                      (native-push-op! ops ops-count expr-splice)
                      (+= opened 2)
                      (+= index 1))))]
              [_
                (native-fallback-reason-note! "template-splice:non-variable")
                (if embedded-native-full-blocker-diagnostic-active
                  (+= index 1)
                  (set! ok false))])]
          [_
            (let
              [item-opened : i64
                (native-template-ops context params item ops ops-count)]
              (if (< item-opened 0)
                (set! ok false)
                (begin
                  (native-push-op! ops ops-count expr-list-append)
                  (set! opened (+ opened item-opened 1))
                  (+= index 1))))])))
    (if ok
      opened
      -1)))

;; Emit ops building one template match arm list: match-arm-list-empty, then
;; per arm the pattern, the body template, match-arm, and match-arm-list-cons.
;; Returns the opened op-let count or -1 when any piece is outside the
;; supported subset. Refs #5603.
(define (native-template-match-arms-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [count : i64 arms.len]
    [index : i64 0]
    [opened : i64 1]
    [ok : bool true]
    (native-push-op! ops ops-count match-arm-list-empty)
    (while (and ok (< index count))
      (match (& (array-ref arms.slots index))
        [(Arm pattern body-node)
          (let
            [pat-opened : i64
              (match pattern
                [(Wildcard)
                  (native-push-op! ops ops-count pattern-wildcard)
                  1]
                [(Binding pat-name-id)
                  (if (not (ci.intern-renderable-id? pat-name-id))
                    -1
                    (let
                      [pat-name : String
                        (native-intern-str context pat-name-id)]
                      (native-push-op!
                        ops
                        ops-count
                        pattern-binding
                        (native-name-arg (& pat-name))
                        (string.int->string (string.string-length pat-name)))
                      1))]
                [(Var pat-name-id pat-maybe-ty)
                  (match pat-maybe-ty
                    [(No)
                      (if (not (ci.intern-renderable-id? pat-name-id))
                        -1
                        (let
                          [pat-name : String
                            (native-intern-str context pat-name-id)]
                          (native-push-op!
                            ops
                            ops-count
                            pattern-var
                            (native-name-arg (& pat-name))
                            (string.int->string (string.string-length pat-name)))
                          1))]
                    [_ -1])]
                [(Variant pat-name-id pat-args-box)
                  (if (not (ci.intern-renderable-id? pat-name-id))
                    -1
                    (let
                      [pat-name : String
                        (native-intern-str context pat-name-id)]
                      [pat-arg-opened : i64
                        (native-pattern-list-ops
                          context
                          pat-args-box
                          ops
                          ops-count
                          0)]
                      (if (< pat-arg-opened 0)
                        -1
                        (begin
                          (native-push-op!
                            ops
                            ops-count
                            pattern-variant
                            (native-name-arg (& pat-name))
                            (string.int->string (string.string-length pat-name))
                            (string.int->string pat-args-box.len))
                          (+ pat-arg-opened 1)))))]
                [_
                  (native-fallback-opened
                    "template-match-arm:unsupported-pattern")])]
            (if (< pat-opened 0)
              (set! ok false)
              (let
                [body-opened : i64
                  (native-template-ops context params body-node ops ops-count)]
                (if (< body-opened 0)
                  (set! ok false)
                  (begin
                    (native-push-op! ops ops-count match-arm)
                    (native-push-op! ops ops-count match-arm-list-cons)
                    (set! opened (+ opened pat-opened body-opened 2))
                    (+= index 1))))))]
        [_ (set! ok false)]))
    (if ok
      opened
      -1)))

;; Emit the ops producing one template pattern. Variant constructor names pass
;; through unmarked; binding and unit-variable names carry the template-source
;; mark, matching the interpreted quote. Returns the opened op-let count or
;; -1 outside the supported subset.
(define (native-pattern-ops
  [context : (& context TlciNativeSourceContext)]
  [pattern : ast.AstPattern]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (match pattern
    [(Wildcard)
      (native-push-op! ops ops-count pattern-wildcard)
      1]
    [(Binding name-id)
      (if (not (ci.intern-renderable-id? name-id))
        -1
        (let
          [name : String (native-intern-str context name-id)]
          (native-push-op!
            ops
            ops-count
            pattern-binding
            (native-name-arg (& name))
            (string.int->string (string.string-length name)))
          1))]
    [(Var name-id maybe-ty)
      (match maybe-ty
        [(No)
          (if (not (ci.intern-renderable-id? name-id))
            -1
            (let
              [name : String (native-intern-str context name-id)]
              (native-push-op!
                ops
                ops-count
                pattern-var
                (native-name-arg (& name))
                (string.int->string (string.string-length name)))
              1))]
        [_ -1])]
    [(Variant name-id args-box)
      (if (not (ci.intern-renderable-id? name-id))
        -1
        (let
          [name : String (native-intern-str context name-id)]
          [arg-opened : i64
            (native-pattern-list-ops
              context
              (& (__tl-box-place args-box))
              ops
              ops-count
              0)]
          (if (< arg-opened 0)
            -1
            (begin
              (native-push-op!
                ops
                ops-count
                pattern-variant
                (native-name-arg (& name))
                (string.int->string (string.string-length name))
                (string.int->string
                  (__tl-project-field (__tl-box-place args-box) len)))
              (+ arg-opened 1)))))]
    [_ (native-fallback-opened "template-pattern:unsupported")]))

(define (native-pattern-list-ops
  [context : (& context TlciNativeSourceContext)]
  [args : (& args ast.AstPatternList)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))]
  [opened : i64])
  (:cold) : i64
  (for [index (iterator.range 0 args.len)]
    (let
      [item-opened : i64
        (native-pattern-ops
          context
          (ast.ast-pattern-list-get args index (ast.ast-pattern-fallback))
          ops
          ops-count)]
      (if (< item-opened 0)
        (return -1)
        (set! opened (+ opened item-opened)))))
  opened)

;; Scalar AstType ordinal contract shared with the host callback consumer;
;; the embedded image and its consumer are always the same source-bound
;; binary. Refs #5603.
(define (native-scalar-type-ordinal [ty : ast.AstType])
  (:cold) : i64
  (match ty
    [(I64) 0]
    [(I32) 1]
    [(I16) 2]
    [(I8) 3]
    [(U64) 4]
    [(U32) 5]
    [(U16) 6]
    [(U8) 7]
    [(F64) 8]
    [(F32) 9]
    [(Bool) 10]
    [(Char) 11]
    [(String) 12]
    [(Str) 13]
    [(Bytes) 14]
    [(Expr) 15]
    [(ExprList) 16]
    [(Unit) 17]
    [(Never) 18]
    [_ -1]))

;; Emit ops building one template let-binding list: empty, then per binding
;; the init template, the (possibly typed) binding, and cons. Plain `Var`
;; type annotations pass through as type-var; unquoted annotations are not
;; supported yet (the caller keeps the fallback shell). Returns the opened
;; op-let count or -1 outside the subset.
;; Emit the type-template ops for one binding annotation: plain `Var` names
;; and scalar types. Other shapes keep the fallback shell. Returns the opened
;; op-let count or -1 outside the subset.
;; The element/inner type template followed by a one-immediate wrapper op.
(define (native-template-type-wrap-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [elem-id : i64]
  [op : String]
  [immediate : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [elem-opened : i64
      (native-template-type-ops
        context
        params
        (ast.ast-node-pool-context-type-get context.pools elem-id)
        ops
        ops-count)]
    (if (< elem-opened 0)
      -1
      (begin
        (native-template-push! ops ops-count op immediate "0" "0")
        (+ elem-opened 1)))))

(defenum EmbeddedNativePayloadResult
  (EmbeddedNativePayloadOk String)
  (EmbeddedNativePayloadUnrenderable))

;; `(& r T)` / `(&mut r T)`: the inner template, then the wrapper carrying the
;; mutability flag and the lifetime name.
(define (native-template-type-ref-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [inner-id : i64]
  [region-id : i64]
  [mutable : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (not (ci.intern-renderable-id? region-id))
    -1
    (let
      [region : String (native-intern-str context region-id)]
      [inner-opened : i64
        (native-template-type-ops
          context
          params
          (ast.ast-node-pool-context-type-get context.pools inner-id)
          ops
          ops-count)]
      (if (< inner-opened 0)
        -1
        (begin
          (native-push-op!
            ops
            ops-count
            type-ref
            (string.int->string mutable)
            (native-name-arg (& region))
            (string.int->string (string.string-length region)))
          (+ inner-opened 1))))))

;; Pack a nominal type name followed by its ordered lifetime names. Source
;; identifiers cannot contain newlines, so the host callback can validate and
;; reconstruct the list without allocating an operation or stack value per
;; lifetime. The callback also receives the exact item count; truncated,
;; trailing, or empty fields therefore fail closed. Refs #6551.
(define (native-template-type-var-args-payload
  [context : (& context TlciNativeSourceContext)]
  [name : i64]
  [bases : i64]
  [lifetimes : i64])
  (:cold) : EmbeddedNativePayloadResult
  (if (not (ci.intern-renderable-id? name))
    EmbeddedNativePayloadUnrenderable
    (let
      [payload : String (native-intern-str context name)]
      (for [index
        (iterator.range 0 (ast.ast-type-list-store-len bases lifetimes))]
        (let
          [lifetime-id : i64
            (ast.ast-type-list-store-get bases lifetimes index)]
          (when
            (not (ci.intern-renderable-id? lifetime-id))
            (return EmbeddedNativePayloadUnrenderable))
          (set!
            payload
            (str_cat.str-cat
              payload
              "\n"
              (native-intern-str context lifetime-id)))))
      (EmbeddedNativePayloadOk payload))))

(define (native-template-type-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [ty : ast.AstType]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (match (& ty)
    ;; Composite annotations: the element/inner type is a *type-pool node id*,
    ;; read through the capture's explicit type-pool owner. Each arm emits its
    ;; element template before the wrapper op; the installed pool is irrelevant.
    [(Ptr elem-id)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-ptr)
        "0"
        ops
        ops-count)]
    [(MutPtr elem-id)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-ptr)
        "1"
        ops
        ops-count)]
    [(Box elem-id)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-box)
        "0"
        ops
        ops-count)]
    [(DynArray elem-id)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-dyn-array)
        "0"
        ops
        ops-count)]
    [(Slice elem-id)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-slice)
        "0"
        ops
        ops-count)]
    [(Array elem-id count)
      (native-template-type-wrap-ops
        context
        params
        elem-id
        (tlci_core.tlci-host-callback-name type-array)
        (string.int->string count)
        ops
        ops-count)]
    [(Ref region-id inner-id)
      (native-template-type-ref-ops
        context
        params
        inner-id
        region-id
        0
        ops
        ops-count)]
    [(MutRef region-id inner-id)
      (native-template-type-ref-ops
        context
        params
        inner-id
        region-id
        1
        ops
        ops-count)]
    [(Tuple elems-box)
      (let
        [elem-opened : i64
          (native-template-type-list-ops
            context
            params
            elems-box
            0
            ops
            ops-count)]
        (if (< elem-opened 0)
          -1
          (begin
            (native-push-op!
              ops
              ops-count
              type-tuple
              (string.int->string
                (ast.ast-type-list-store-len
                  (ast.ast-node-pool-context-type-segment-bases
                    (& context.pools))
                  elems-box)))
            (+ elem-opened 1))))]
    ;; Quasiquoted `,T` in type position is represented by the parser as the
    ;; internal `(unquote T)` VarArgs sentinel. Mirror interpreted quote
    ;; evaluation by pushing either the direct type operand or a computed
    ;; let-bound type value. Refs #5606.
    [(VarArgs name lifetimes)
      (let
        [bases : i64
          (ast.ast-node-pool-context-type-segment-bases (& context.pools))]
        (if (and (>= context.unquote-id 0) (= name context.unquote-id))
          (let
            [valid : bool (= (ast.ast-type-list-store-len bases lifetimes) 1)]
            [operand-name : i64
              (if valid
                (ast.ast-type-list-store-get bases lifetimes 0)
                -1)]
            [param : i64
              (if valid
                (embedded-stdlib-tlci-param-index context params operand-name)
                -1)]
            [slot : i64
              (if (and valid (< param 0))
                (native-local-index (native-intern-str context operand-name))
                -1)]
            (if (and (< param 0) (< slot 0))
              (native-fallback-opened "template-type:unquote")
              (begin
                (native-template-push!
                  ops
                  ops-count
                  (if (>= param 0)
                    (tlci_core.tlci-host-callback-name push-operand)
                    (tlci_core.tlci-host-callback-name local-get))
                  (string.int->string
                    (if (>= param 0)
                      param
                      slot))
                  "0"
                  "0")
                1)))
          (let
            [count : i64 (ast.ast-type-list-store-len bases lifetimes)]
            (if (= count 0)
              (native-fallback-opened "template-type:var-args-empty")
              (match (native-template-type-var-args-payload
                context
                name
                bases
                lifetimes)
                [(EmbeddedNativePayloadUnrenderable) -1]
                [(EmbeddedNativePayloadOk payload)
                  (native-push-op!
                    ops
                    ops-count
                    type-var-args
                    (string.int->string count)
                    (native-name-arg
                      (embedded-native-escape-string (& payload)))
                    (string.int->string (string.string-length payload)))
                  1])))))]
    [(Var type-name-id)
      (if (not (ci.intern-renderable-id? type-name-id))
        -1
        (let
          [type-name : String (native-intern-str context type-name-id)]
          (native-push-op!
            ops
            ops-count
            type-var
            (native-name-arg (& type-name))
            (string.int->string (string.string-length type-name)))
          1))]
    [_
      (let
        [ordinal : i64 (native-scalar-type-ordinal ty)]
        (if (< ordinal 0)
          (native-fallback-opened "template-type:non-scalar")
          (begin
            (native-push-op!
              ops
              ops-count
              type-scalar
              (string.int->string ordinal))
            1)))]))

(define (native-template-type-list-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [types : i64]
  [index : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (>=
    index
    (ast.ast-type-list-store-len
      (ast.ast-node-pool-context-type-segment-bases (& context.pools))
      types))
    0
    (let
      [head-opened : i64
        (native-template-type-ops
          context
          params
          (ast.ast-node-pool-context-type-get
            context.pools
            (ast.ast-type-list-store-get
              (ast.ast-node-pool-context-type-segment-bases (& context.pools))
              types
              index))
          ops
          ops-count)]
      (if (< head-opened 0)
        -1
        (let
          [rest-opened : i64
            (native-template-type-list-ops
              context
              params
              types
              (+ index 1)
              ops
              ops-count)]
          (if (< rest-opened 0)
            -1
            (+ head-opened rest-opened)))))))

;; Lambda parameter names cannot contain newlines. Pack each as
;; `<flags>:<name>\n`, where bit 0 is comptime, and emit
;; the corresponding types on the host value stack in the same order. The
;; final expr-lambda callback validates and combines both streams. Refs #6868.
(define (native-template-lambda-param-payload
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstParamList)])
  (:cold) : EmbeddedNativePayloadResult
  (let
    [payload : String ""]
    (for [index (iterator.range 0 (ast.ast-param-list-len params))]
      (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
        [(Param name _ comptime?)
          (match (native-binder-record context (& payload) name comptime?)
            [(EmbeddedNativePayloadOk next) (set! payload next)]
            [(EmbeddedNativePayloadUnrenderable)
              (return EmbeddedNativePayloadUnrenderable)])]))
    (EmbeddedNativePayloadOk payload)))

(define (native-template-lambda-param-type-ops
  [context : (& context TlciNativeSourceContext)]
  [macro-params : (& macro-params ast.AstMacroParamList)]
  [lambda-params : (& lambda-params ast.AstParamList)]
  [index : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (>= index (ast.ast-param-list-len lambda-params))
    0
    (match (ast.ast-param-list-get lambda-params index (ast.ast-param-fallback))
      [(Param _ ty _)
        (let
          [head-opened : i64
            (native-template-type-ops context macro-params ty ops ops-count)]
          (if (< head-opened 0)
            -1
            (let
              [rest-opened : i64
                (native-template-lambda-param-type-ops
                  context
                  macro-params
                  lambda-params
                  (+ index 1)
                  ops
                  ops-count)]
              (if (< rest-opened 0)
                -1
                (+ head-opened rest-opened)))))])))

(define (native-template-let-bindings-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [bindings : (& bindings ast.AstLetBindingList)]
  [index : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (>= index bindings.len)
    0
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name-id maybe-ty init)
        (if (not (ci.intern-renderable-id? name-id))
          -1
          (let
            [name : String (native-intern-str context name-id)]
            [init-opened : i64
              (native-template-ops context params init ops ops-count)]
            (if (< init-opened 0)
              -1
              (let
                [binding-opened : i64
                  (match maybe-ty
                    [(No)
                      (native-push-op!
                        ops
                        ops-count
                        let-binding
                        (native-name-arg (& name))
                        (string.int->string (string.string-length name)))
                      1]
                    [(Some ty)
                      (let
                        [type-opened : i64
                          (native-template-type-ops
                            context
                            params
                            ty
                            ops
                            ops-count)]
                        (if (< type-opened 0)
                          -1
                          (begin
                            (native-push-op!
                              ops
                              ops-count
                              let-binding-typed
                              (native-name-arg (& name))
                              (string.int->string (string.string-length name)))
                            (+ type-opened 1))))]
                    [_
                      (native-fallback-opened
                        "template-let-binding:unsupported")])]
                (if (< binding-opened 0)
                  -1
                  (begin
                    (native-push-op! ops ops-count let-binding-list-cons)
                    (let
                      [rest-opened : i64
                        (native-template-let-bindings-ops
                          context
                          params
                          bindings
                          (+ index 1)
                          ops
                          ops-count)]
                      (if (< rest-opened 0)
                        -1
                        (+ init-opened binding-opened 1 rest-opened)))))))))]
      [_ -1])))

;; Preserve the exact legacy nested source shape for ordinary-sized arms.
(define (native-arm-block-legacy
  [ops : (__tl_dyn-array String)]
  [ops-count : i64]
  [opened : i64]
  [final : (& final str)])
  (:cold) : String
  (let
    [out : String (embedded-native-ops-open-text-range ops 0 ops-count)]
    (string.concat3-borrowed out final (native-closing-parens (* 2 opened)))))

;; Bound lowering depth only for the rare arms whose callback count exceeds the
;; legacy chain cap. Each chunk remains a balanced nested chain; the outer
;; status block sequences those chunks without constructing one giant AST.
(define (native-arm-block-chunked
  [ops : (__tl_dyn-array String)]
  [ops-count : i64]
  [final : (& final str)])
  (:cold) : String
  (let
    [out : String "  (let [qstatus : i64 0]\n    (begin\n"]
    [start : i64 0]
    [chunk-index : i64 0]
    (while (< start ops-count)
      (let
        [remaining : i64 (- ops-count start)]
        [chunk-count : i64
          (if (< remaining native-op-chunk-cap)
            remaining
            native-op-chunk-cap)]
        [chunk : String
          (str_cat.str-cat
            (embedded-native-ops-open-text-range (& ops) start chunk-count)
            "0\n"
            (native-closing-parens (* 2 chunk-count)))]
        (set!
          out
          (str_cat.str-cat
            out
            (if (= chunk-index 0)
              (str_cat.str-cat "      (set! qstatus " chunk ")\n")
              (str_cat.str-cat
                "      (if (= qstatus 0)\n"
                "        (set! qstatus "
                chunk
                ")\n"
                "        unit)\n"))))
        (+= start chunk-count)
        (+= chunk-index 1)))
    (set!
      out
      (string.concat4-borrowed
        out
        "      (if (not (= qstatus 0))\n        qstatus\n        "
        final
        "      )))\n"))
    out))

;; Keep ordinary-sized arms in the legacy nested shape and use bounded status
;; chunks only when that chain would be too deep.
(define (native-arm-block-with-final
  [ops : (__tl_dyn-array String)]
  [ops-count : i64]
  [opened : i64]
  [final : (& final str)])
  (:cold) : String
  (if (<= ops-count native-op-chunk-cap)
    (native-arm-block-legacy ops ops-count opened final)
    (native-arm-block-chunked ops ops-count final)))

(define (native-arm-block
  [ops : (__tl_dyn-array String)]
  [ops-count : i64]
  [opened : i64])
  (:cold) : String
  (native-arm-block-with-final
    ops
    ops-count
    opened
    "  (comptime-host-commit-result host session 0 0 0)\n"))

(define (native-var-param-index
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Var pname) (embedded-stdlib-tlci-param-index context params pname)]
    [_ -1]))

;; Emit the op chain for one computed (non-template) expression, producing
;; exactly one session value: string literals as comptime String values,
;; string-append, the expr-var builder, type-key/type-kind reflection on a
;; type parameter, a parameter operand, or a let-bound local. Returns the
;; opened op-let count, or -1 outside the subset. Refs #5603.
(define (native-computed-expr-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (native-full-walked-note!
    (str_cat.str-cat
      "computed-node:"
      (native-expr-kind-name (embedded-stdlib-tlci-unwrap-expr context node))))
  (native-computed-expr-ops-inner context params node ops ops-count))

;; The table pairs each surface spelling with its stack or immediate-argument
;; protocol. Explicit tests retain the specialized operand handling.
(defmacro (native-computed-call?
  [head : Expr]
  [argc : Expr]
  [name : Expr]
  [arity : Expr]) : Expr
  (match name
    [(comptime.Expr.Var text)
      `(if (if (string.eq
        ,head
        ,(comptime.expr-string (comptime.string-append "comptime." text)))
        true
        (string.eq ,head ,(comptime.expr-string text)))
        (= ,argc ,arity)
        false)]
    [_ (comptime-error "expected a computed call name")]))

(defmacro (native-computed-call-cases
  [context : Expr]
  [params : Expr]
  [first-arg : Expr]
  [second-arg : Expr]
  [third-arg : Expr]
  [ops : Expr]
  [ops-count : Expr]
  [head : Expr]
  [argc : Expr]
  [arms : ExprClause ...]) : Expr
  (let
    [index : i64 (- (expr-clause-list-length arms) 1)]
    [out : Expr (expr-clause-second (expr-clause-list-nth arms index))]
    (while (> index 0)
      (-= index 1)
      (match (expr-clause-list-nth arms index)
        [(ExprClause test result)
          (match test
            [(comptime.Expr.Var name)
              (match result
                [(comptime.Expr.Call mode fields)
                  (let
                    [count : i64 (expr-list-length fields)]
                    [callback : Expr
                      (if (= count 0)
                        test
                        (expr-list-nth fields 0))]
                    [selector : Expr
                      (if (< count 2)
                        `"0"
                        (expr-list-nth fields 1))]
                    [op : Expr `(tlci_core.tlci-host-callback-name ,callback)]
                    [kind : String
                      (match mode
                        [(comptime.Expr.Var text) text]
                        [_ (comptime-error "expected a computed call protocol")])]
                    [arity : i64
                      (match kind
                        ["nullary" 0]
                        ["unary" 1]
                        [(or "indexed" "binary") 2]
                        [(or "double-indexed" "ternary") 3]
                        [_ (comptime-error "unknown computed call protocol")])]
                    [call : Expr
                      (match kind
                        ["nullary"
                          `(begin
                            (native-template-push!
                              ,ops
                              ,ops-count
                              ,op
                              ,selector
                              "0"
                              "0")
                            1)]
                        ["unary"
                          `(native-computed-type-query-ops
                            ,context
                            ,params
                            ,first-arg
                            ,op
                            ,selector
                            ,ops
                            ,ops-count)]
                        ["indexed"
                          `(native-computed-data-arg-ops
                            ,context
                            ,params
                            ,first-arg
                            ,second-arg
                            ,op
                            ,ops
                            ,ops-count)]
                        ["double-indexed"
                          `(native-computed-double-indexed-type-query-ops
                            ,context
                            ,params
                            ,first-arg
                            ,second-arg
                            ,third-arg
                            ,op
                            ,ops
                            ,ops-count)]
                        ["binary"
                          `(native-computed-binary-ops
                            ,context
                            ,params
                            ,first-arg
                            ,second-arg
                            ,op
                            ,ops
                            ,ops-count)]
                        ["ternary"
                          `(native-computed-ternary-ops
                            ,context
                            ,params
                            ,first-arg
                            ,second-arg
                            ,third-arg
                            ,op
                            ,ops
                            ,ops-count)]
                        [_ (comptime-error "unknown computed call protocol")])]
                    (set!
                      out
                      `(if (if (if (string.eq
                        ,head
                        ,(comptime.expr-string
                          (comptime.string-append "comptime." name)))
                        true
                        (string.eq ,head ,(comptime.expr-string name)))
                        (= ,argc ,(comptime.expr-int arity))
                        false)
                        ,call
                        ,out)))]
                [_ (comptime-error "expected a computed call protocol")])]
            [_ (set! out (comptime.expr-if test result out))])]))
    out))

(define (native-computed-expr-ops-inner
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    ;; A quasiquote in computed position produces the same expression value as
    ;; a body-level template; reuse the template walker for its inner syntax.
    ;; This is needed for computed match-arm bodies in enum dispatch. Refs
    ;; #5626.
    [(Quasiquote inner)
      (native-template-ops context params inner ops ops-count)]
    [(Literal lit)
      (match lit
        [(String sid)
          (let
            [text : String (native-intern-str context sid)]
            (native-push-op!
              ops
              ops-count
              string-value
              (native-name-arg (embedded-native-escape-string (& text)))
              (string.int->string (string.string-length text)))
            1)]
        [(Unit)
          (native-push-op! ops ops-count value-unit)
          1]
        [(Int value _)
          (native-push-op! ops ops-count value-i64 (string.int->string value))
          1]
        [(Bool flag)
          (native-push-op!
            ops
            ops-count
            value-bool
            (if flag
              "1"
              "0"))
          1]
        [_ -1])]
    ;; A computed choice between two already-bound values can stay in the
    ;; linear op protocol by staging both Vars and selecting with the generated
    ;; i64 condition. Restricting both branches to Var keeps eager staging
    ;; observationally equivalent to interpreted `if`. Refs #5606.
    [(If cond-node then-node else-node)
      (let
        [condition : String (native-data-index-text context cond-node)]
        [safe : bool
          (and
            (match (embedded-stdlib-tlci-unwrap-expr context then-node)
              [(Var _) true]
              [_ false])
            (match (embedded-stdlib-tlci-unwrap-expr context else-node)
              [(Var _) true]
              [_ false]))]
        (if (or (string.eq condition "") (not safe))
          -1
          (let
            [then-opened : i64
              (native-computed-expr-ops context params then-node ops ops-count)]
            (if (< then-opened 0)
              -1
              (let
                [else-opened : i64
                  (native-computed-expr-ops
                    context
                    params
                    else-node
                    ops
                    ops-count)]
                (if (< else-opened 0)
                  -1
                  (begin
                    (native-push-op! ops ops-count value-select condition)
                    (+ then-opened else-opened 1))))))))]
    [(Var pname) (native-unquote-ops context params pname ops ops-count)]
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            [argc : i64 (ast.ast-expr-list-len (& args))]
            [first-arg : i64 (ast.ast-expr-list-get (& args) 0 0)]
            [second-arg : i64 (ast.ast-expr-list-get (& args) 1 0)]
            [third-arg : i64 (ast.ast-expr-list-get (& args) 2 0)]
            [_walked : unit
              (native-full-walked-note!
                (string.concat3-borrowed "computed-call:" (& head) ""))]
            (native-computed-call-cases
              context
              params
              first-arg
              second-arg
              third-arg
              ops
              ops-count
              head
              argc
              [string-append (binary)]
              [syntax-name-fresh (unary)]
              [expr-begin-unit (unary)]
              ;; `(comptime.int->string n)` over a computed i64 value: the host
              ;; op mirrors the interpreted builtin. Refs #5700.
              [(native-computed-call? head argc int->string 1)
                (let
                  [data-text : String
                    (native-data-index-text context first-arg)]
                  (if (not (string.eq data-text ""))
                    ;; A literal or compile-time data local: stage it as a
                    ;; comptime i64 first, since only stack values reach 113.
                    (begin
                      (native-push-op! ops ops-count value-i64 data-text)
                      (native-push-op! ops ops-count int->string)
                      ;; Two ops were pushed; the caller closes one op-let per
                      ;; counted op, so returning 1 here leaves the generated
                      ;; arm one paren short of balanced.
                      2)
                    (let
                      [opened : i64
                        (native-computed-expr-ops
                          context
                          params
                          first-arg
                          ops
                          ops-count)]
                      (if (< opened 0)
                        -1
                        (begin
                          (native-push-op! ops ops-count int->string)
                          (+ opened 1))))))]
              [(native-computed-call? head argc expr-var 1)
                (let
                  [lit-name : String (native-expr-var-name context node)]
                  (if (> (string.string-length lit-name) 0)
                    (begin
                      (native-push-op!
                        ops
                        ops-count
                        expr-var
                        (native-name-arg (& lit-name))
                        (string.int->string (string.string-length lit-name))
                        "1")
                      1)
                    (let
                      [inner-opened : i64
                        (native-computed-expr-ops
                          context
                          params
                          first-arg
                          ops
                          ops-count)]
                      (if (< inner-opened 0)
                        -1
                        (begin
                          (native-push-op! ops ops-count expr-var-from-value)
                          (+ inner-opened 1))))))]
              ;; Module operands arrive as canonical identity Strings. Preserve
              ;; that value through the module-name op so computed consumers use
              ;; same identity as interpreted `(comptime.module-name format)`.
              [(and
                  (or
                    (string.eq head "comptime.module-name")
                    (string.eq head "module-name"))
                  (= argc 1))
                (let
                  [inner-opened : i64
                    (native-computed-expr-ops
                      context
                      params
                      first-arg
                      ops
                      ops-count)]
                  (if (< inner-opened 0)
                    -1
                    (begin
                      (native-push-op! ops ops-count module-name)
                      (+ inner-opened 1))))]
              ;; Resolve a literal or computed hook name against a Module
              ;; operand through the host's interpreted-CTFE export index.
              [module-hook (binary)]
              ;; Resolve the public signature recorded for a module value. Both
              ;; names are computed Strings/Names, and the host replaces them
              ;; with the reflected type just like interpreted CTFE. Refs #5606.
              [module-value-type (binary)]
              [module-value-expr (binary)]
              ;; `(comptime.expr-type e)`: the checked type of an Expr operand
              ;; or let-bound expression value. Refs #5626, #5606.
              [expr-type (unary)]
              ;; `(comptime.type-expr T)`: turn any computed reflected Type
              ;; value into one opaque TypeLiteral Expr in the host pools.
              [type-expr (unary)]
              ;; `(comptime.expr-string-value p)`: the literal text of a
              ;; string-literal Expr operand, as a comptime String value.
              ;; Refs #5626.
              [(native-computed-call? head argc expr-string-value 1)
                (let
                  [param : i64
                    (native-var-param-index context params first-arg)]
                  (if (>= param 0)
                    (begin
                      (native-push-op!
                        ops
                        ops-count
                        operand-expr-string-value
                        (string.int->string param))
                      1)
                    (let
                      [opened : i64
                        (native-computed-expr-ops
                          context
                          params
                          first-arg
                          ops
                          ops-count)]
                      (if (< opened 0)
                        -1
                        (begin
                          (native-push-op! ops ops-count expr-string-value)
                          (+ opened 1))))))]
              ;; `(comptime.expr-string e)`: the argument's comptime String
              ;; value becomes a string-literal expression, carrying the same
              ;; intern id the interpreted builder reuses. Refs #5701.
              [(and
                  (or
                    (string.eq head "comptime.expr-string")
                    (string.eq head "expr-string"))
                  (= argc 1))
                (let
                  [inner-opened : i64
                    (native-computed-expr-ops
                      context
                      params
                      first-arg
                      ops
                      ops-count)]
                  (if (< inner-opened 0)
                    -1
                    (begin
                      (native-push-op! ops ops-count expr-string-from-value)
                      (+ inner-opened 1))))]
              ;; `(comptime.string-slice <String local> start len)`: the host
              ;; slices the bound local and pushes the generated String value,
              ;; with start and length as computed data immediates. Refs #5701.
              [(native-computed-call? head argc string-slice 3)
                (let
                  [slot : i64
                    (native-string-local-slot context params first-arg)]
                  [start-text : String
                    (native-data-index-text context second-arg)]
                  [len-text : String (native-data-index-text context third-arg)]
                  (if (or
                    (< slot 0)
                    (string.eq start-text "")
                    (string.eq len-text ""))
                    -1
                    (begin
                      (native-push-op!
                        ops
                        ops-count
                        local-string-slice
                        (string.int->string slot)
                        start-text
                        len-text)
                      1)))]
              [(or
                  (string.eq head "comptime.current-module")
                  (string.eq head "current-module"))
                (begin
                  (native-push-op!
                    ops
                    ops-count
                    type-key
                    "3"
                    (string.int->string argc))
                  1)]
              [type-key (unary)]
              [type-nominal-module (unary type-key "1")]
              [type-nominal-name (unary type-key "2")]
              [type-kind (unary)]
              [array-element-type (unary)]
              [box-element-type (unary)]
              [reference-element-type (unary)]
              [function-return-type (unary)]
              [type-cleanup-function (unary)]
              [struct-field-name (indexed)]
              [enum-variant-name (indexed)]
              [struct-field-type (indexed)]
              [enum-variant-payload-type (double-indexed)]
              [function-param-type (indexed)]
              [tuple-element-type (indexed)]
              [(native-computed-call? head argc expr-for-owned-state 4)
                (native-computed-for-owned-ops
                  context
                  params
                  (& args)
                  4
                  0
                  ops
                  ops-count)]
              [(native-computed-call? head argc expr-for-owned-step 5)
                (native-computed-for-owned-ops
                  context
                  params
                  (& args)
                  5
                  1
                  ops
                  ops-count)]
              [(native-computed-call? head argc expr-for-owned-step-typed 6)
                (native-computed-for-owned-ops
                  context
                  params
                  (& args)
                  6
                  2
                  ops
                  ops-count)]
              [(native-computed-call? head argc expr-resource-scope 5)
                (native-computed-resource-scope-ops
                  context
                  params
                  (& args)
                  ops
                  ops-count)]
              [expr-if (ternary)]
              [expr-let-scope (ternary)]
              [borrowed-owner-hook (ternary)]
              [expr-shared-let-scope (ternary)]
              [expr-lambda1 (ternary)]
              [expr-set-var (binary)]
              [expr-not (unary)]
              [expr-while (binary)]
              [(native-computed-call? head argc expr-bool 1)
                (let
                  [value : String (native-data-index-text context first-arg)]
                  (if (string.eq value "")
                    -1
                    (begin
                      (native-push-op! ops ops-count expr-bool-literal value)
                      1)))]
              [expr-call (binary)]
              [expr-shared-call1 (binary)]
              [expr-array-ref (binary)]
              [expr-replace (binary)]
              [expr-list-empty (nullary)]
              [expr-list-cons (binary)]
              [expr-borrow (unary)]
              [expr-mut-borrow (unary expr-borrow "1")]
              [expr-struct-get (binary expr-struct-get-from-value)]
              [expr-struct-set (ternary expr-struct-set-from-value)]
              [expr-tuple-ref (indexed)]
              [pattern-list-bindings (indexed)]
              [pattern-binding (unary)]
              [pattern-binding-typed (binary)]
              [pattern-list-empty (nullary)]
              [pattern-list-cons (binary pattern-list-cons-from-values)]
              [pattern-variant (binary pattern-variant-from-value)]
              [pattern-wildcard (nullary)]
              [match-arm (binary)]
              [match-arm-list-empty (nullary)]
              [match-arm-list-cons (binary match-arm-list-cons-from-values)]
              [expr-match (binary)]
              [(native-computed-call? head argc expr-int 1)
                (match (embedded-stdlib-tlci-unwrap-expr context first-arg)
                  [(Literal (Int value text))
                    (if (or
                      (= (string.string-length text) 0)
                      (string.eq text (string.int->string value)))
                      (begin
                        (native-push-op!
                          ops
                          ops-count
                          expr-int-literal
                          (string.int->string value))
                        1)
                      -1)]
                  ;; A compile-time data local (a computed match binder), or
                  ;; arithmetic over one, flows into the literal builder as
                  ;; data. Refs #5617, #5602.
                  [_
                    (let
                      [text : String (native-data-index-text context first-arg)]
                      (if (string.eq text "")
                        -1
                        (begin
                          (native-push-op!
                            ops
                            ops-count
                            expr-int-from-data
                            text)
                          1)))])]
              ;; `(comptime.expr-binding-clause-list-nth p index)` over the
              ;; variadic binding operand used by `for`. Refs #5606.
              [(native-computed-call? head argc expr-binding-clause-list-nth 2)
                (let
                  [list-param : i64
                    (native-var-param-index context params first-arg)]
                  [index-text : String
                    (native-data-index-text context second-arg)]
                  (if (or (< list-param 0) (string.eq index-text ""))
                    -1
                    (begin
                      (native-push-op!
                        ops
                        ops-count
                        expr-binding-clause-list-nth
                        (string.int->string list-param)
                        index-text)
                      1)))]
              [(and
                  (= argc 1)
                  (or
                    (string.eq head "comptime.expr-binding-clause-name")
                    (string.eq head "expr-binding-clause-name")
                    (string.eq head "comptime.expr-binding-clause-type")
                    (string.eq head "expr-binding-clause-type")
                    (string.eq head "comptime.expr-binding-clause-init")
                    (string.eq head "expr-binding-clause-init")
                    (string.eq head "comptime.expr-binding-clause-init-callee")
                    (string.eq head "expr-binding-clause-init-callee")
                    (string.eq head "comptime.expr-call-args")
                    (string.eq head "expr-call-args")))
                (let
                  [opened : i64
                    (native-computed-expr-ops
                      context
                      params
                      first-arg
                      ops
                      ops-count)]
                  [op : String
                    (cond
                      [(or
                          (string.eq head "comptime.expr-binding-clause-name")
                          (string.eq head "expr-binding-clause-name"))
                        (tlci_core.tlci-host-callback-name
                          expr-binding-clause-name)]
                      [(or
                          (string.eq head "comptime.expr-binding-clause-type")
                          (string.eq head "expr-binding-clause-type"))
                        (tlci_core.tlci-host-callback-name
                          expr-binding-clause-type)]
                      [(or
                          (string.eq
                            head
                            "comptime.expr-binding-clause-init-callee")
                          (string.eq head "expr-binding-clause-init-callee"))
                        (tlci_core.tlci-host-callback-name
                          expr-binding-clause-init-callee)]
                      [(or
                          (string.eq head "comptime.expr-call-args")
                          (string.eq head "expr-call-args"))
                        (tlci_core.tlci-host-callback-name expr-call-args)]
                      [else
                        (tlci_core.tlci-host-callback-name
                          expr-binding-clause-init)])]
                  (if (< opened 0)
                    -1
                    (begin
                      (native-template-push! ops ops-count op "0" "0" "0")
                      (+ opened 1))))]
              ;; Index an operand or local ExprList. The type variant resolves
              ;; a captured TypeLiteral for subsequent reflection.
              [(and
                  (or
                    (string.eq head "comptime.expr-list-type-nth")
                    (string.eq head "expr-list-type-nth")
                    (string.eq head "comptime.expr-list-nth")
                    (string.eq head "expr-list-nth"))
                  (= argc 2))
                (let
                  [type-item? : bool
                    (or
                      (string.eq head "comptime.expr-list-type-nth")
                      (string.eq head "expr-list-type-nth"))]
                  [list-param : i64
                    (native-var-param-index context params first-arg)]
                  ;; A destructured list payload lives in a session local, so
                  ;; the local-slot twin op indexes it. Refs #5602.
                  [list-slot : i64
                    (if (>= list-param 0)
                      -1
                      (match (embedded-stdlib-tlci-unwrap-expr
                        context
                        first-arg)
                        [(Var list-name)
                          (native-local-index
                            (native-intern-str context list-name))]
                        [_ -1]))]
                  [index-text : String
                    (native-data-index-text context second-arg)]
                  (if (or
                    (and (< list-param 0) (< list-slot 0))
                    (string.eq index-text ""))
                    -1
                    (begin
                      (native-template-push!
                        ops
                        ops-count
                        (cond
                          [(< list-param 0)
                            (tlci_core.tlci-host-callback-name
                              local-expr-list-nth)]
                          [type-item?
                            (tlci_core.tlci-host-callback-name
                              expr-list-type-nth)]
                          [else
                            (tlci_core.tlci-host-callback-name expr-list-nth)])
                        (string.int->string
                          (if (>= list-param 0)
                            list-param
                            list-slot))
                        index-text
                        (if (and (< list-param 0) type-item?)
                          "1"
                          "0"))
                      1)))]
              [else
                (native-fallback-opened (str_cat.str-cat "computed-call:" head))]))]
        [_ -1])]
    [_
      (native-fallback-opened
        (str_cat.str-cat
          "computed-node:"
          (native-expr-kind-name
            (embedded-stdlib-tlci-unwrap-expr context node))))]))

;: The generated spelling of an arithmetic ordinal usable in data position, or
;: "" for an operator that is not. Division and remainder are deliberately
;: absent: the interpreted path reports a comptime diagnostic on a zero divisor
;: and generated i64 code would trap instead. Refs #5617, #5701.
(define (native-arithmetic-spelling [ordinal : i64])
  (:cold) : String
  (cond [(= ordinal 0) "+"] [(= ordinal 1) "-"] [(= ordinal 2) "*"] [else ""]))

;: True for a `(cast e : T)` whose target is an integral scalar the data
;: representation is already exact for. Comptime `char` values travel as their
;: i64 code, so `(cast ch : i64)` is the identity on the generated text.
;: Refs #5701.
(define (native-data-cast-type? [ty : ast.AstType])
  (:cold) : bool
  (match ty
    [(or (I64) (Char)) true]
    [_ false]))

;: The generated i64 text of a canonical int literal, a compile-time data
;: local, their sums, differences and products, or an identity cast over one;
;: "" for anything else. Refs #5617, #5701.
(define (native-data-index-text
  [context : (& context TlciNativeSourceContext)]
  [node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Literal (Int value text))
      (if (or
        (= (string.string-length text) 0)
        (string.eq text (string.int->string value)))
        (string.int->string value)
        "")]
    [(Literal (Bool flag))
      (if flag
        "1"
        "0")]
    [(Var name) (native-data-local-text (native-intern-str context name))]
    [(Cast inner ty-id)
      (if (native-data-cast-type?
        (ast.ast-node-pool-context-type-get context.pools ty-id))
        (native-data-index-text context inner)
        "")]
    ;; `(+ i 1)` in an index or literal-builder position stays plain generated
    ;; i64 arithmetic over the data locals. Refs #5602.
    [(Binary op left-node right-node)
      (let
        [ordinal : i64 (native-binop-ordinal op)]
        [spelling : String (native-arithmetic-spelling ordinal)]
        [left : String (native-data-index-text context left-node)]
        [right : String (native-data-index-text context right-node)]
        ;; A generated source literal at the i32 boundary is inferred before
        ;; the surrounding callback ABI supplies its i64 context. Preserve
        ;; source interpretation's negative i64 AST by folding `(0 - N)` into
        ;; one signed token; decode-int uses this for i32::MIN. Refs #5606.
        [negative-literal : String
          (if (and (= ordinal 1) (string.eq left "0"))
            (match (embedded-stdlib-tlci-unwrap-expr context right-node)
              [(Literal (Int value _))
                (if (and (>= value 0) (not (string.eq right "")))
                  (string.int->string (- 0 value))
                  "")]
              [_ ""])
            "")]
        (if (not (string.eq negative-literal ""))
          negative-literal
          (if (or
            (string.eq spelling "")
            (string.eq left "")
            (string.eq right ""))
            ""
            (str_cat.str-cat "(" spelling " " left " " right ")"))))]
    [_ ""]))

;; One i64-valued comptime expression rendered for the generated entry: `open`
;; is the let/if chain any host probe needs (with `opens` let/if pairs to
;; close), and `text` is the value expression, or "" outside the subset.
;; Refs #5602.
(defstruct EmbeddedNativeDataValue
  (open String)
  (text String)
  (opens i64))

(define (native-data-value-none)
  (:cold) : EmbeddedNativeDataValue
  (EmbeddedNativeDataValue "" "" 0))

;; The open chain for a data-returning probe: bind it, then unwind the public
;; bad-request status on the negative malformed-request sentinel.
(define (native-data-probe-open
  [name : (& name str)]
  [op : String]
  [arg : String]
  [arg-b : String])
  (:cold) : String
  (str_cat.str-cat
    "  (let ["
    (string.copy name)
    " : i64 (comptime-host-"
    op
    " host session "
    arg
    " "
    arg-b
    " 0)]\n"
    "  (if (< "
    (string.copy name)
    " 0)\n  "
    (string.int->string tlci_core.tlci-host-callback-status-bad-request)
    "\n"))

;; One probe bound to a fresh temporary, as a data value.
(define (native-data-probe-value [op : String] [arg : String] [arg-b : String])
  (:cold) : EmbeddedNativeDataValue
  (let
    [name : String (native-temp-name!)]
    (EmbeddedNativeDataValue
      (native-data-probe-open (& name) op arg arg-b)
      name
      1)))

;; An op line whose callback and immediates are all constants, split into
;; the callback's ABI name and its three immediates as `run-ops` batch tokens.
(defenum EmbeddedNativeBatchOp
  (EmbeddedNativeBatchOpNone)
  (EmbeddedNativeBatchOpSome String String))

;; The end of the decimal integer at `index` of `line` (an optional `-` and
;; 1 to 18 digits), or -1.
(define (native-int-token-end [line : (& line str)] [index : i64])
  (:cold) : i64
  (let
    [cursor : i64
      (if (and
        (< index (string.string-length line))
        (= (string.string-ref line index) '-'))
        (+ index 1)
        index)]
    [digits-start : i64 cursor]
    (while (and
      (< cursor (string.string-length line))
      (>= (string.string-ref line cursor) '0')
      (<= (string.string-ref line cursor) '9'))
      (+= cursor 1))
    (if (or (= cursor digits-start) (> (- cursor digits-start) 18))
      -1
      cursor)))

;; The batch alphabet: bytes 48 to 111 in order, so `(+ 48 n)` is entry `n`.
(define native-batch-alphabet : String
  "0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmno")

;; The batch byte `48 + index`, for `index` in 0..63.
(define (embedded-native-batch-char [index : i64])
  (:cold) : String
  (string.substring native-batch-alphabet index 1))

;; `value` in the batch integer encoding that
;; `compiler-comptime-host-batch-int!` reads: a header byte, `@` + digit
;; count for a non-negative value or a backtick + digit count for a negative
;; one, then base-64 digits (48 + digit), most significant first.
(define (embedded-native-batch-int [value : i64])
  (:cold) : String
  (let
    [magnitude : i64
      (if (< value 0)
        (- 0 value)
        value)]
    [digits : String ""]
    [count : i64 0]
    (while (> magnitude 0)
      (set!
        digits
        (str_cat.str-cat
          (embedded-native-batch-char (bit-and magnitude 63))
          digits))
      (set! magnitude (shr magnitude 6))
      (+= count 1))
    (str_cat.str-cat
      (embedded-native-batch-char
        (+
          (if (< value 0)
            48
            16)
          count))
      digits)))

;; The value of the decimal integer `[start, end)` of `line`, which
;; `native-int-token-end` has checked.
(define (native-decimal-value [line : (& line str)] [start : i64] [end : i64])
  (:cold) : i64
  (let
    [negative : bool (= (string.string-ref line start) '-')]
    [value : i64 0]
    (for [index
      (iterator.range
        (if negative
          (+ start 1)
          start)
        end)]
      (set!
        value
        (+ (* value 10) (- (cast (string.string-ref line index) : i64) 48))))
    (if negative
      (- 0 value)
      value)))

;; The name-arg form `native-name-arg` renders around a literal.
(define native-name-arg-prefix : String
  "(cast (unsafe (ptr->int (string-data \"")
(define native-name-arg-suffix : String
  "\"))) : i64)")

;; Split an op line rendered by `native-op-call` into its callback
;; name and batch tokens: a decimal immediate becomes a batch integer, and a
;; name-arg literal becomes `#`, its byte length and its bytes with the escapes
;; undone, which is only accepted when the next immediate is that length --
;; the same pointer and length the native call passes. Any other shape (a
;; generated variable, a pointer without its length) is not batchable.
(define (embedded-native-batch-op [line : (& line str)])
  (:cold) : EmbeddedNativeBatchOp
  (let
    [call-prefix : String "(comptime-host-"]
    [session-infix : String " host session "]
    [length : i64 (string.string-length line)]
    [cursor : i64 (string.string-length call-prefix)]
    [name-start : i64 0]
    [name : String ""]
    [tokens : String ""]
    [pending-length : i64 -1]
    [arg : i64 0]
    [ok : bool (string.is-string-prefix-at line (& call-prefix) 0)]
    (set! name-start cursor)
    (while (and
      ok
      (< cursor length)
      (not (= (string.string-ref line cursor) ' ')))
      (+= cursor 1))
    (set! name (string.substring line name-start (- cursor name-start)))
    (if (and ok (string.is-string-prefix-at line (& session-infix) cursor))
      (+= cursor (string.string-length session-infix))
      (set! ok false))
    (while (and ok (< arg 3))
      (if (string.is-string-prefix-at line (& native-name-arg-prefix) cursor)
        (let
          [raw : String ""]
          [done : bool false]
          (+= cursor (string.string-length native-name-arg-prefix))
          (while (and ok (not done))
            (cond
              [(>= cursor length) (set! ok false)]
              [(= (string.string-ref line cursor) '"') (set! done true)]
              [(= (string.string-ref line cursor) '\\')
                (if (>= (+ cursor 1) length)
                  (set! ok false)
                  (let
                    [escaped : char (string.string-ref line (+ cursor 1))]
                    (set!
                      raw
                      (str_cat.str-cat
                        raw
                        (cond
                          [(= escaped 'n') "\n"]
                          [(= escaped 't') "\t"]
                          [(= escaped 'r') "\r"]
                          [else (string.substring line (+ cursor 1) 1)])))
                    (+= cursor 2)))]
              [else
                (set!
                  raw
                  (str_cat.str-cat raw (string.substring line cursor 1)))
                (+= cursor 1)]))
          (if (and
            ok
            (< arg 2)
            (< pending-length 0)
            (string.is-string-prefix-at line (& native-name-arg-suffix) cursor))
            (begin
              (+= cursor (string.string-length native-name-arg-suffix))
              (set! pending-length (string.string-length raw))
              (set!
                tokens
                (str_cat.str-cat
                  tokens
                  "#"
                  (embedded-native-batch-int pending-length)
                  raw)))
            (set! ok false)))
        (let
          [end : i64 (native-int-token-end line cursor)]
          (if (< end 0)
            (set! ok false)
            (let
              [value : i64 (native-decimal-value line cursor end)]
              (when
                (and (>= pending-length 0) (not (= value pending-length)))
                (set! ok false))
              (set! pending-length -1)
              (set!
                tokens
                (str_cat.str-cat tokens (embedded-native-batch-int value)))
              (set! cursor end)))))
      (+= arg 1)
      (cond
        [(not ok) unit]
        [(< arg 3)
          (if (and (< cursor length) (= (string.string-ref line cursor) ' '))
            (+= cursor 1)
            (set! ok false))]
        [(not
            (and
              (= cursor (- length 1))
              (= (string.string-ref line cursor) ')')))
          (set! ok false)]
        [else unit]))
    (if (and ok (> (string.string-length name) 0))
      (EmbeddedNativeBatchOpSome name tokens)
      (EmbeddedNativeBatchOpNone))))

;; The index of `name` among the first `count` batch names, or -1.
(define (native-batch-name-index
  [names : (& names (__tl_dyn-array String))]
  [count : i64]
  [name : (& name str)])
  (:cold) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index count))
      (when (string.eq (& (array-ref names index)) name) (set! found index))
      (+= index 1))
    found))

;; Render `count` op lines from `start` as the nested status chain: each op
;; opens one `let`/`if` pair that returns its status when it is not ok. A run
;; of two or more ops whose immediates are all constants becomes one
;; `run-ops` call over the run encoded as data (see the batch format in
;; `compiler_embedded_stdlib_tlci`); the host replays the same callbacks with
;; the same immediates in the same order, stopping at the first non-ok
;; status, so the chain's result is unchanged. The run's other pairs open
;; empty `begin`s, which keeps every caller's closing-paren count. Refs #8274.
(define (embedded-native-ops-open-text-range
  [ops : (& (__tl_dyn-array String))]
  [start : i64]
  [count : i64])
  (:cold) : String
  (let
    [out : String ""]
    [index : i64 start]
    [limit : i64 (+ start count)]
    [names : (__tl_dyn-array String)
      (__tl_make-array String tlci_core.tlci-run-ops-names-cap)]
    (while (< index limit)
      (let
        [name-count : i64 0]
        [records : String ""]
        [record-count : i64 0]
        [cursor : i64 index]
        [open : bool true]
        (while (and open (< cursor limit))
          (match (embedded-native-batch-op (& (array-ref ops cursor)))
            [(EmbeddedNativeBatchOpSome name tokens)
              (let
                [slot : i64
                  (native-batch-name-index (& names) name-count (& name))]
                (if (and
                  (< slot 0)
                  (>= name-count tlci_core.tlci-run-ops-names-cap))
                  (set! open false)
                  (let
                    [op : i64
                      (if (< slot 0)
                        (begin
                          (set! (array-ref names name-count) name)
                          (+= name-count 1)
                          (- name-count 1))
                        slot)]
                    (set!
                      records
                      (str_cat.str-cat
                        records
                        (embedded-native-batch-char op)
                        tokens))
                    (+= record-count 1)
                    (+= cursor 1))))]
            [(EmbeddedNativeBatchOpNone) (set! open false)]))
        (if (< record-count 2)
          (begin
            (set!
              out
              (str_cat.str-cat
                out
                (native-op-open-from-call index (& (array-ref ops index)))))
            (+= index 1))
          (let
            [batch : String (embedded-native-batch-int name-count)]
            (for [name-index (iterator.range 0 name-count)]
              (let
                [name (& (array-ref names name-index))]
                (set!
                  batch
                  (string.concat4-borrowed
                    batch
                    (embedded-native-batch-int
                      (tlci_core.tlci-host-callback-row-index name))
                    (embedded-native-batch-int (string.string-length name))
                    name))))
            (set!
              batch
              (str_cat.str-cat
                batch
                (embedded-native-batch-int record-count)
                records))
            (set!
              out
              (str_cat.str-cat
                out
                (native-op-open-from-call
                  index
                  (native-op-call
                    (tlci_core.tlci-host-callback-name run-ops)
                    (native-name-arg (embedded-native-escape-string (& batch)))
                    (string.int->string (string.string-length batch))
                    "0"))))
            (+= index 1)
            (while (< index cursor)
              (set! out (str_cat.str-cat out "  (begin (begin\n"))
              (+= index 1))))))
    out))

;; A data-returning reflection op first consumes a computed type stack value,
;; then returns its count directly. Keep both open chains visible to the
;; surrounding data expression so its caller closes them together. Refs #5626.
(define (native-stacked-data-probe-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [type-node : i64]
  [op : String]
  [arg : String])
  (:cold) : EmbeddedNativeDataValue
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    [type-opened : i64
      (native-computed-expr-ops
        context
        params
        type-node
        (&mut ops)
        (&mut ops-count))]
    (if (or
      (< type-opened 0)
      (>= type-opened native-ops-cap)
      (>= (array-ref ops-count 0) native-ops-cap))
      (native-data-value-none)
      (let
        [name : String (native-temp-name!)]
        (EmbeddedNativeDataValue
          (str_cat.str-cat
            (embedded-native-ops-open-text-range ops 0 (array-ref ops-count 0))
            (native-data-probe-open (& name) op arg "0"))
          name
          (+ type-opened 1))))))

;; A data-returning binary callback consumes two computed session values but
;; must not be emitted through the ordinary status-op chain: true is `1`, which
;; status chaining would mistake for an error. Open only the two operand chains,
;; then invoke the data callback once in probe position. Refs #5606.
(define (native-stacked-binary-data-probe-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [left-node : i64]
  [right-node : i64]
  [op : String])
  (:cold) : EmbeddedNativeDataValue
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    [left-opened : i64
      (native-computed-expr-ops
        context
        params
        left-node
        (&mut ops)
        (&mut ops-count))]
    (if (< left-opened 0)
      (native-data-value-none)
      (let
        [right-opened : i64
          (native-computed-expr-ops
            context
            params
            right-node
            (&mut ops)
            (&mut ops-count))]
        (if (or (< right-opened 0) (>= (array-ref ops-count 0) native-ops-cap))
          (native-data-value-none)
          (let
            [name : String (native-temp-name!)]
            (EmbeddedNativeDataValue
              (str_cat.str-cat
                (embedded-native-ops-open-text-range
                  ops
                  0
                  (array-ref ops-count 0))
                (native-data-probe-open (& name) op "0" "0"))
              name
              (+ left-opened right-opened 1))))))))

;; Literals, data locals, and arithmetic over them need no probe; an operand or
;; local expression-list length, and the comptime string-scanner reads over a
;; String session local, each hoist one. Arithmetic recurses so a probed
;; sub-value can appear inside a sum -- the scanner bodies write
;; `(- (cast (string.string-ref key i) : i64) 48)`. Refs #5602, #5701.
(define (native-data-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (let
    [plain : String (native-data-index-text context node)]
    (if (not (string.eq plain ""))
      (EmbeddedNativeDataValue "" plain 0)
      (match (embedded-stdlib-tlci-unwrap-expr context node)
        [(Var name-id) (native-data-value-none)]
        [(Cast inner ty-id)
          (if (native-data-cast-type?
            (ast.ast-node-pool-context-type-get context.pools ty-id))
            (native-data-value context params inner)
            (native-data-value-none))]
        [(If cond-node then-node else-node)
          (native-data-if-value context params cond-node then-node else-node)]
        [(Match match-box) (native-data-match-value context params match-box)]
        [(Binary op left-node right-node)
          (let
            [ordinal : i64 (native-binop-ordinal op)]
            [arithmetic : String (native-arithmetic-spelling ordinal)]
            (if (not (string.eq arithmetic ""))
              (native-data-binary-value
                context
                params
                arithmetic
                left-node
                right-node)
              (if (and (>= ordinal 5) (<= ordinal 10))
                (native-data-comparison-value
                  context
                  params
                  (native-comparison-spelling ordinal)
                  left-node
                  right-node)
                (native-data-value-none))))]
        [(Unary op inner-node)
          (if (= (native-unop-ordinal op) 1)
            (let
              [inner : EmbeddedNativeDataValue
                (native-data-value context params inner-node)]
              (if (string.eq inner.text "")
                (native-data-value-none)
                (EmbeddedNativeDataValue
                  inner.open
                  (str_cat.str-cat "(if (= " inner.text " 0) 1 0)")
                  inner.opens)))
            (native-data-value-none))]
        [_ (native-data-call-value context params node)]))))

;; A bool-valued session local is data only when it is used as a condition.
;; Treating every reference to such a local as scalar data can steal an Expr
;; initializer from the established session-value lowering path.
(define (native-condition-data-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Var name-id)
      (let
        [slot : i64 (native-local-index (native-intern-str context name-id))]
        (if (not
          (and
            (>= slot 0)
            (< slot (array-ref embedded-native-local-len 0))
            (array-ref native-local-bools slot)))
          (native-data-value context params node)
          (native-data-probe-value
            (tlci_core.tlci-host-callback-name local-bool-value)
            (string.int->string slot)
            "0")))]
    [_ (native-data-value context params node)]))

(define (native-data-binary-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [spelling : String]
  [left-node : i64]
  [right-node : i64])
  (:cold) : EmbeddedNativeDataValue
  (if (string.eq spelling "")
    (native-data-value-none)
    (let
      [left : EmbeddedNativeDataValue
        (native-data-value context params left-node)]
      [right : EmbeddedNativeDataValue
        (native-data-value context params right-node)]
      (if (or (string.eq left.text "") (string.eq right.text ""))
        (native-data-value-none)
        (EmbeddedNativeDataValue
          (str_cat.str-cat left.open right.open)
          (str_cat.str-cat "(" spelling " " left.text " " right.text ")")
          (+ left.opens right.opens))))))

(define (native-data-comparison-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [spelling : String]
  [left-node : i64]
  [right-node : i64])
  (:cold) : EmbeddedNativeDataValue
  (let
    [left : EmbeddedNativeDataValue
      (native-data-value context params left-node)]
    [right : EmbeddedNativeDataValue
      (native-data-value context params right-node)]
    (if (or (string.eq left.text "") (string.eq right.text ""))
      (native-data-value-none)
      (EmbeddedNativeDataValue
        (str_cat.str-cat left.open right.open)
        (str_cat.str-cat "(if (" spelling " " left.text " " right.text ") 1 0)")
        (+ left.opens right.opens)))))

;; Select the operand- or local-slot form of one unary Expr shape probe.
;; The argument must be a plain macro parameter or a session-local Expr.
;; Refs #5656.
(define (native-data-expr-probe-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [subject : i64]
  [operand-op : String]
  [local-op : String])
  (:cold) : EmbeddedNativeDataValue
  (let
    [param : i64 (native-var-param-index context params subject)]
    (if (>= param 0)
      (native-data-probe-value operand-op (string.int->string param) "0")
      (match (embedded-stdlib-tlci-unwrap-expr context subject)
        [(Var name)
          (let
            [slot : i64 (native-local-index (native-intern-str context name))]
            (if (< slot 0)
              (native-data-value-none)
              (native-data-probe-value local-op (string.int->string slot) "0")))]
        [_ (native-data-value-none)]))))

;; Recognize a unary Expr-inspector call and return its 1/0 data probe.
(define (native-data-expr-probe-call-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [qualified-name : String]
  [short-name : String]
  [operand-op : String]
  [local-op : String])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (if (and
            (= (ast.ast-expr-list-len (& args)) 1)
            (or
              (string.eq (native-intern-str context head-id) qualified-name)
              (string.eq (native-intern-str context head-id) short-name)))
            (native-data-expr-probe-value
              context
              params
              (ast.ast-expr-list-get (& args) 0 0)
              operand-op
              local-op)
            (native-data-value-none))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

;; Open a status expression that charges one unit of comptime fuel through the
;; host and yields its failure status, binding it to `name`; the caller appends
;; the guarded status expression and closes both forms with "))".
(define (native-fuel-guard-open [name : String])
  (:cold) : String
  (str_cat.str-cat
    "  (let ["
    (string.copy (& name))
    " : i64 (comptime-host-fuel-check host session 0 0 0)] (if (not (= "
    (string.copy (& name))
    " 0)) "
    name
    "\n"))

;; Render a data value as a status expression that stores its successful value
;; in `target`. Probe failures remain the public bad-request status instead of
;; becoming ordinary scalar data. Refs #5656.
(define (native-data-store-status-code
  [value : EmbeddedNativeDataValue]
  [target : (& target str)])
  (:cold) : String
  (str_cat.str-cat
    value.open
    "  (begin\n"
    "  (set! "
    (string.copy target)
    " "
    value.text
    ")\n"
    "  0)\n"
    (native-closing-parens (* 2 value.opens))))

;; A scalar `if` can itself initialize a data local. Its selected branch may
;; contain a host probe, so keep a separate status local and open a continuation
;; only after that status succeeds. Refs #5656.
(define (native-data-if-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [cond-node : i64]
  [then-node : i64]
  [else-node : i64])
  (:cold) : EmbeddedNativeDataValue
  (let
    [cond-value : EmbeddedNativeDataValue
      (native-condition-data-value context params cond-node)]
    [then-value : EmbeddedNativeDataValue
      (native-data-value context params then-node)]
    [else-value : EmbeddedNativeDataValue
      (native-data-value context params else-node)]
    (native-data-if-values cond-value then-value else-value)))

;; Combine three already-lowered scalar values without eagerly evaluating the
;; selected branch. Match lowering reuses this to preserve arm order while
;; sharing the same status propagation as an ordinary scalar `if`.
(define (native-data-if-values
  [cond-value : EmbeddedNativeDataValue]
  [then-value : EmbeddedNativeDataValue]
  [else-value : EmbeddedNativeDataValue])
  (:cold) : EmbeddedNativeDataValue
  (if (or
    (string.eq cond-value.text "")
    (string.eq then-value.text "")
    (string.eq else-value.text ""))
    (native-data-value-none)
    (let
      [result : String (native-temp-name!)]
      [status : String (native-temp-name!)]
      (EmbeddedNativeDataValue
        (str_cat.str-cat
          cond-value.open
          "  (let ["
          (string.copy (& result))
          " : i64 0]\n"
          "  (let ["
          (string.copy (& status))
          " : i64\n"
          "  (if (= "
          cond-value.text
          " 1)\n"
          (native-data-store-status-code then-value (& result))
          (native-data-store-status-code else-value (& result))
          ")]\n"
          "  (if (not (= "
          (string.copy (& status))
          " 0)) "
          status
          "\n"
          "  (begin\n")
        result
        (+ cond-value.opens 2)))))

;; Compare one computed String value with a literal match pattern. The
;; scrutinee is a macro operand or an already-bound session local, so reading it
;; for each ordered arm does not repeat user computation. `string-eq` is a data
;; callback: keep it outside the ordinary status chain because true is `1`.
(define (native-data-string-literal-eq-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [sid : i64])
  (:cold) : EmbeddedNativeDataValue
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    [scrutinee-opened : i64
      (native-computed-expr-ops
        context
        params
        scrutinee
        (&mut ops)
        (&mut ops-count))]
    (if (< scrutinee-opened 0)
      (native-data-value-none)
      (let
        [literal : String (native-intern-str context sid)]
        (native-push-op!
          (&mut ops)
          (&mut ops-count)
          string-value
          (native-name-arg (embedded-native-escape-string (& literal)))
          (string.int->string (string.string-length literal)))
        (if (>= (array-ref ops-count 0) native-ops-cap)
          (native-data-value-none)
          (let
            [result : String (native-temp-name!)]
            (EmbeddedNativeDataValue
              (str_cat.str-cat
                (embedded-native-ops-open-text-range
                  ops
                  0
                  (array-ref ops-count 0))
                (native-data-probe-open
                  (& result)
                  (tlci_core.tlci-host-callback-name string-eq)
                  "0"
                  "0"))
              result
              (+ scrutinee-opened 2))))))))

;; Lower an ordered String-literal/wildcard match whose bodies are scalar data
;; values. This is the compile-time shape used by stdlib.sort/vec and
;; stdlib.serialize/serialize to classify reflected type keys. Unsupported
;; patterns or bodies still fail closed to the registered fallback shell.
(define (native-data-string-match-arms-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64])
  (:cold) : EmbeddedNativeDataValue
  (if (>= index arms.len)
    (native-data-value-none)
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Literal (String sid))
            (native-data-if-values
              (native-data-string-literal-eq-value context params scrutinee sid)
              (native-data-value context params body-node)
              (native-data-string-match-arms-value
                context
                params
                scrutinee
                arms
                (+ index 1)))]
          [(Wildcard) (native-data-value context params body-node)]
          [_ (native-data-value-none)])])))

(define (native-data-string-match-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)])
  (:cold) : EmbeddedNativeDataValue
  ;; Restrict the scrutinee to an operand or session local. This preserves the
  ;; interpreted single-evaluation rule while still covering reflected
  ;; type-key/type-kind values bound by the surrounding let.
  (if (or
    (>= (native-var-param-index context params scrutinee) 0)
    (match (embedded-stdlib-tlci-unwrap-expr context scrutinee)
      [(Var name) (>= (native-local-index (native-intern-str context name)) 0)]
      [_ false]))
    (native-data-string-match-arms-value context params scrutinee arms 0)
    (native-data-value-none)))

;; The boolean Expr.Var match used by the scoped string concatenator is a pure
;; shape test. Lower it directly to the corresponding operand/local data probe
;; when it has exactly `[Var _ => true] [_ => false]`. Refs #5656.
(define (native-data-var-match-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)])
  (:cold) : EmbeddedNativeDataValue
  (if (not (= arms.len 2))
    (native-data-value-none)
    (match (& (array-ref arms.slots 0))
      [(Arm first-pattern first-body)
        (match (& (array-ref arms.slots 1))
          [(Arm second-pattern second-body)
            (match first-pattern
              [(Variant name-id args-box)
                (if (and
                  (string.eq (native-expr-variant-name context name-id) "Var")
                  (= args-box.len 1)
                  (match (ast.ast-pattern-list-get
                    args-box
                    0
                    (ast.ast-pattern-fallback))
                    [(Wildcard) true]
                    [_ false])
                  (match second-pattern
                    [(Wildcard) true]
                    [_ false])
                  (= (native-bool-literal-flag context first-body) 1)
                  (= (native-bool-literal-flag context second-body) 0))
                  (native-data-expr-probe-value
                    context
                    params
                    scrutinee
                    (tlci_core.tlci-host-callback-name operand-expr-var?)
                    (tlci_core.tlci-host-callback-name local-expr-var?))
                  (native-data-value-none))]
              [_ (native-data-value-none)])])]
      [_ (native-data-value-none)])))

(define (native-data-match-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [match-box : (Box ast.AstMatch)])
  (:cold) : EmbeddedNativeDataValue
  (match (deref match-box)
    [(Match scrutinee arms)
      (let
        [var-match : EmbeddedNativeDataValue
          (native-data-var-match-value context params scrutinee (& arms))]
        (if (string.eq var-match.text "")
          (native-data-string-match-value context params scrutinee (& arms))
          var-match))]
    [_ (native-data-value-none)]))

;; One reflection count over a type operand/session local, or no value.
(define (native-reflection-count-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            [argc : i64 (ast.ast-expr-list-len (& args))]
            [op : String
              (cond
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.struct-field-count")
                      (string.eq head "struct-field-count")))
                  (tlci_core.tlci-host-callback-name struct-field-count)]
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.enum-variant-count")
                      (string.eq head "enum-variant-count")))
                  (tlci_core.tlci-host-callback-name enum-variant-count)]
                [(and
                    (= argc 2)
                    (or
                      (string.eq head "comptime.enum-variant-payload-count")
                      (string.eq head "enum-variant-payload-count")))
                  (tlci_core.tlci-host-callback-name enum-variant-payload-count)]
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.tuple-element-count")
                      (string.eq head "tuple-element-count")))
                  (tlci_core.tlci-host-callback-name tuple-element-count)]
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.array-length")
                      (string.eq head "array-length")))
                  (tlci_core.tlci-host-callback-name array-length)]
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.function-param-count")
                      (string.eq head "function-param-count")))
                  (tlci_core.tlci-host-callback-name function-param-count)]
                [(and
                    (= argc 1)
                    (or
                      (string.eq head "comptime.type-cleanup-owning?")
                      (string.eq head "type-cleanup-owning?")))
                  (tlci_core.tlci-host-callback-name type-cleanup-owning?)]
                [else ""])]
            (if (= (string.string-length op) 0)
              (native-data-value-none)
              (let
                [index-text : String
                  (if (= argc 2)
                    (native-data-index-text
                      context
                      (ast.ast-expr-list-get (& args) 1 0))
                    "0")]
                (if (string.eq index-text "")
                  (native-data-value-none)
                  (native-stacked-data-probe-value
                    context
                    params
                    (ast.ast-expr-list-get (& args) 0 0)
                    op
                    index-text)))))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

;; The probe-backed data calls: expression-list lengths, reflection counts, and
;; comptime string reads over a String session local. Refs #5602, #5626, #5701.
(define (native-expr-binding-clause-list-length-param
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (if (and
            (= (ast.ast-expr-list-len (& args)) 1)
            (or
              (string.eq
                (native-intern-str context head-id)
                "comptime.expr-binding-clause-list-length")
              (string.eq
                (native-intern-str context head-id)
                "expr-binding-clause-list-length")))
            (native-var-param-index
              context
              params
              (ast.ast-expr-list-get (& args) 0 0))
            -1)]
        [_ -1])]
    [_ -1]))

(define (native-binding-clause-has-type-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (if (and
            (= (ast.ast-expr-list-len (& args)) 1)
            (or
              (string.eq
                (native-intern-str context head-id)
                "comptime.expr-binding-clause-has-type?")
              (string.eq
                (native-intern-str context head-id)
                "expr-binding-clause-has-type?")))
            (match (embedded-stdlib-tlci-unwrap-expr
              context
              (ast.ast-expr-list-get (& args) 0 0))
              [(Var name-id)
                (let
                  [slot : i64
                    (native-local-index (native-intern-str context name-id))]
                  (if (< slot 0)
                    (native-data-value-none)
                    (native-data-probe-value
                      (tlci_core.tlci-host-callback-name
                        expr-binding-clause-has-type?)
                      (string.int->string slot)
                      "0")))]
              [_ (native-data-value-none)])
            (native-data-value-none))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

(define (native-data-string-eq-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            (if (and
              (= (ast.ast-expr-list-len (& args)) 2)
              (or
                (string.eq head "comptime.string-eq")
                (string.eq head "string-eq")
                (string.eq head "string=?")
                (string.eq head "string.eq")))
              (native-stacked-binary-data-probe-value
                context
                params
                (ast.ast-expr-list-get (& args) 0 0)
                (ast.ast-expr-list-get (& args) 1 0)
                (tlci_core.tlci-host-callback-name string-eq))
              (native-data-value-none)))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

(define (native-data-module-value-exists-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            (if (and
              (= (ast.ast-expr-list-len (& args)) 2)
              (or
                (string.eq head "comptime.module-value?")
                (string.eq head "module-value?")))
              (native-stacked-binary-data-probe-value
                context
                params
                (ast.ast-expr-list-get (& args) 0 0)
                (ast.ast-expr-list-get (& args) 1 0)
                (tlci_core.tlci-host-callback-name module-value?))
              (native-data-value-none)))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

(define (native-data-function-shared-borrow-returns-string-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            (if (and
              (= (ast.ast-expr-list-len (& args)) 2)
              (or
                (string.eq
                  head
                  "comptime.function-shared-borrow-returns-string?")
                (string.eq head "function-shared-borrow-returns-string?")))
              (native-stacked-binary-data-probe-value
                context
                params
                (ast.ast-expr-list-get (& args) 0 0)
                (ast.ast-expr-list-get (& args) 1 0)
                (tlci_core.tlci-host-callback-name
                  function-shared-borrow-returns-string?))
              (native-data-value-none)))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

(define (native-data-call-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (let
    [expr-string : EmbeddedNativeDataValue
      (native-data-expr-probe-call-value
        context
        params
        node
        "comptime.expr-string?"
        "expr-string?"
        (tlci_core.tlci-host-callback-name operand-expr-string?)
        (tlci_core.tlci-host-callback-name local-expr-string?))]
    (if (not (string.eq expr-string.text ""))
      expr-string
      (let
        [string-eq : EmbeddedNativeDataValue
          (native-data-string-eq-value context params node)]
        (if (not (string.eq string-eq.text ""))
          string-eq
          (let
            [signature-match : EmbeddedNativeDataValue
              (native-data-function-shared-borrow-returns-string-value
                context
                params
                node)]
            (if (not (string.eq signature-match.text ""))
              signature-match
              (let
                [module-value : EmbeddedNativeDataValue
                  (native-data-module-value-exists-value context params node)]
                (if (not (string.eq module-value.text ""))
                  module-value
                  (let
                    [has-type : EmbeddedNativeDataValue
                      (native-binding-clause-has-type-value context params node)]
                    (if (not (string.eq has-type.text ""))
                      has-type
                      (let
                        [binding-operand : i64
                          (native-expr-binding-clause-list-length-param
                            context
                            params
                            node)]
                        (if (>= binding-operand 0)
                          (native-data-probe-value
                            (tlci_core.tlci-host-callback-name
                              expr-binding-clause-list-length)
                            (string.int->string binding-operand)
                            "0")
                          (let
                            [operand : i64
                              (native-expr-list-length-param
                                context
                                params
                                node)]
                            (if (>= operand 0)
                              (native-data-probe-value
                                (tlci_core.tlci-host-callback-name
                                  expr-list-length)
                                (string.int->string operand)
                                "0")
                              (let
                                [slot : i64
                                  (native-expr-list-length-local
                                    context
                                    params
                                    node)]
                                (if (>= slot 0)
                                  (native-data-probe-value
                                    (tlci_core.tlci-host-callback-name
                                      local-expr-list-length)
                                    (string.int->string slot)
                                    "0")
                                  (let
                                    [reflection : EmbeddedNativeDataValue
                                      (native-reflection-count-value
                                        context
                                        params
                                        node)]
                                    (if (string.eq reflection.text "")
                                      (native-string-scan-value
                                        context
                                        params
                                        node)
                                      reflection)))))))))))))))))))

;; `(string.string-length <String local>)` and
;; `(string.string-ref <String local> <data>)`: the stdlib string functions the
;; comptime scanners call, evaluated by the host against the bound local rather
;; than emitted as runtime code. The index is itself a data value, so a probed
;; sub-expression can index the string. Refs #5701.
(define (native-string-scan-value
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : EmbeddedNativeDataValue
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            [argc : i64 (ast.ast-expr-list-len (& args))]
            [slot : i64
              (if (= argc 0)
                -1
                (native-string-local-slot
                  context
                  params
                  (ast.ast-expr-list-get (& args) 0 0)))]
            (cond
              [(< slot 0) (native-data-value-none)]
              [(and
                  (or
                    (native-stdlib-string-call? head "string-length")
                    (string.eq head "__tl_string_length"))
                  (= argc 1))
                (native-data-probe-value
                  (tlci_core.tlci-host-callback-name local-string-length)
                  (string.int->string slot)
                  "0")]
              [(and
                  (or
                    (native-stdlib-string-call? head "string-ref")
                    (native-stdlib-string-call? head "char-at")
                    (string.eq head "__tl_string_ref"))
                  (= argc 2))
                (let
                  [index : EmbeddedNativeDataValue
                    (native-data-value
                      context
                      params
                      (ast.ast-expr-list-get (& args) 1 0))]
                  (if (string.eq index.text "")
                    (native-data-value-none)
                    (let
                      [probe : EmbeddedNativeDataValue
                        (native-data-probe-value
                          (tlci_core.tlci-host-callback-name local-string-ref)
                          (string.int->string slot)
                          index.text)]
                      (EmbeddedNativeDataValue
                        (str_cat.str-cat index.open probe.open)
                        probe.text
                        (+ index.opens 1)))))]
              [else (native-data-value-none)]))]
        [_ (native-data-value-none)])]
    [_ (native-data-value-none)]))

;: The session-local slot a `String`-valued name is bound to, or -1 when the
;: node is not a plain name, names a macro parameter, or names nothing bound.
;: Refs #5701.
(define (native-string-local-slot
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Var name)
      (if (>= (embedded-stdlib-tlci-param-index context params name) 0)
        -1
        (native-local-index (native-intern-str context name)))]
    [_ -1]))

;: A `stdlib.string` helper call spelled the way the module-qualified imports
;: reach the producer. This mirrors `ctfe-stdlib-string-helper-name?`, which is
;: what decides the same call under interpretation: a module separator is
;: required, so a local function named `string-length` is never mistaken for
;: the stdlib one. The exact `__tl_string_*` intrinsic spellings admitted by
;: the caller above are reserved compiler builtins and therefore cannot be a
;: shadowed local function. Refs #5701, #7141.
(define (native-stdlib-string-call? [head : (& head str)] [base : (& str)])
  (:cold) : bool
  (or
    (string.eq head (string.concat3-borrowed "string." base ""))
    (string.eq head (string.concat3-borrowed "string/" base ""))
    (string.eq head (string.concat3-borrowed "stdlib.string." base ""))
    (string.eq head (string.concat3-borrowed "stdlib.string/" base ""))
    (string.eq head (string.concat3-borrowed "stdlib/string." base ""))
    (string.eq head (string.concat3-borrowed "stdlib/string/" base ""))
    (string.eq head (string.concat3-borrowed "stdlib/string.tl." base ""))
    (string.eq head (string.concat3-borrowed "stdlib/string.tl/" base ""))))

;: The session-local slot of a `(comptime.expr-list-length <local>)` call, or
;: -1 for anything else. Refs #5602.
(define (native-expr-list-length-local
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call length-func length-args)
      (match (embedded-stdlib-tlci-unwrap-expr context length-func)
        [(Var length-head)
          (if (and
            (or
              (string.eq
                (native-intern-str context length-head)
                "comptime.expr-list-length")
              (string.eq
                (native-intern-str context length-head)
                "expr-list-length"))
            (= (ast.ast-expr-list-len (& length-args)) 1)
            (<
              (native-var-param-index
                context
                params
                (ast.ast-expr-list-get (& length-args) 0 0))
              0))
            (match (embedded-stdlib-tlci-unwrap-expr
              context
              (ast.ast-expr-list-get (& length-args) 0 0))
              [(Var list-name)
                (native-local-index (native-intern-str context list-name))]
              [_ -1])
            -1)]
        [_ -1])]
    [_ -1]))

;; Compile `(if (<cmp> <i64> <i64>) then else)` where each side is a literal,
;; a compile-time data local, arithmetic over them, or an operand/local
;; expression-list length. Returns "" outside that shape. Refs #5602.
(define (native-data-if-body
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(If cond-node then-node else-node)
      (match (embedded-stdlib-tlci-unwrap-expr context cond-node)
        [(Binary op left-node right-node)
          (let
            [ordinal : i64 (native-binop-ordinal op)]
            [left : EmbeddedNativeDataValue
              (native-data-value context params left-node)]
            [right : EmbeddedNativeDataValue
              (native-data-value context params right-node)]
            (if (or
              (< ordinal 5)
              (> ordinal 10)
              (string.eq left.text "")
              (string.eq right.text ""))
              ""
              (let
                [then-code : String (native-body-code context params then-node)]
                [else-code : String (native-body-code context params else-node)]
                (if (or (string.eq then-code "") (string.eq else-code ""))
                  ""
                  (str_cat.str-cat
                    left.open
                    right.open
                    "  (if ("
                    (native-comparison-spelling ordinal)
                    " "
                    left.text
                    " "
                    right.text
                    ")\n"
                    then-code
                    else-code
                    ")\n"
                    (native-closing-parens (* 2 (+ left.opens right.opens))))))))]
        [_ ""])]
    [_ ""]))

;; Two computed expressions then one binary host op over their session values.
(define (native-computed-binary-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [left-node : i64]
  [right-node : i64]
  [op : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (native-op-sequence
    (native-computed-expr-ops context params left-node ops ops-count)
    (native-computed-expr-ops context params right-node ops ops-count)
    (begin
      (native-template-push! ops ops-count op "0" "0" "0")
      1)))

(define (native-computed-ternary-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [first-node : i64]
  [second-node : i64]
  [third-node : i64]
  [op : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (native-op-sequence
    (native-computed-expr-ops context params first-node ops ops-count)
    (native-computed-expr-ops context params second-node ops ops-count)
    (native-computed-expr-ops context params third-node ops ops-count)
    (begin
      (native-template-push! ops ops-count op "0" "0" "0")
      1)))

(define (native-computed-call-args-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [args : (& args ast.AstExprList)]
  [index : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (>= index (ast.ast-expr-list-len args))
    0
    (let
      [opened : i64
        (native-computed-expr-ops
          context
          params
          (ast.ast-expr-list-get args index 0)
          ops
          ops-count)]
      (if (< opened 0)
        -1
        (let
          [rest-opened : i64
            (native-computed-call-args-ops
              context
              params
              args
              (+ index 1)
              ops
              ops-count)]
          (if (< rest-opened 0)
            -1
            (+ opened rest-opened)))))))

(define (native-computed-for-owned-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [args : (& args ast.AstExprList)]
  [expected-count : i64]
  [mode : i64]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (if (not (= (ast.ast-expr-list-len args) expected-count))
    -1
    (let
      [opened : i64
        (native-computed-call-args-ops context params args 0 ops ops-count)]
      (if (< opened 0)
        -1
        (begin
          (native-push-op!
            ops
            ops-count
            expr-for-owned
            (string.int->string mode))
          (+ opened 1))))))

(define (native-computed-resource-scope-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [args : (& args ast.AstExprList)]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [move-aware : String
      (native-data-index-text context (ast.ast-expr-list-get args 4 0))]
    [name-opened : i64
      (native-computed-expr-ops
        context
        params
        (ast.ast-expr-list-get args 0 0)
        ops
        ops-count)]
    (if (or (string.eq move-aware "") (< name-opened 0))
      -1
      (let
        [init-opened : i64
          (native-computed-expr-ops
            context
            params
            (ast.ast-expr-list-get args 1 0)
            ops
            ops-count)]
        (if (< init-opened 0)
          -1
          (let
            [cleanup-opened : i64
              (native-computed-expr-ops
                context
                params
                (ast.ast-expr-list-get args 2 0)
                ops
                ops-count)]
            (if (< cleanup-opened 0)
              -1
              (let
                [body-opened : i64
                  (native-computed-expr-ops
                    context
                    params
                    (ast.ast-expr-list-get args 3 0)
                    ops
                    ops-count)]
                (if (< body-opened 0)
                  -1
                  (begin
                    (native-push-op!
                      ops
                      ops-count
                      expr-resource-scope
                      move-aware)
                    (+ name-opened init-opened cleanup-opened body-opened 1)))))))))))

;; Compile one stack-valued argument followed by an i64 literal/data-local
;; immediate. Used by dense computed pattern binding construction. Refs #5626.
(define (native-computed-data-arg-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [value-node : i64]
  [data-node : i64]
  [op : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [data-text : String (native-data-index-text context data-node)]
    (if (string.eq data-text "")
      -1
      (native-computed-type-query-ops
        context
        params
        value-node
        op
        data-text
        ops
        ops-count))))

;; `(type-key T)` / `(type-kind T)` over any computed type value. Direct
;; operands, projected expression types, and let-bound session values all use
;; the same stack-value protocol; the query replaces that value with its
;; reflected String result. Refs #5606.
(define (native-computed-type-query-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arg-node : i64]
  [op : String]
  [arg-a : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [opened : i64
      (native-computed-expr-ops context params arg-node ops ops-count)]
    (if (< opened 0)
      -1
      (begin
        (native-template-push! ops ops-count op arg-a "0" "0")
        (+ opened 1)))))

;; Compile a reflection query with two literal/data-local indexes. The type
;; value stays on the session stack while both indexes travel in the callback
;; operation's immediate arguments. Refs #5626.
(define (native-computed-double-indexed-type-query-ops
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [type-node : i64]
  [first-index-node : i64]
  [second-index-node : i64]
  [op : String]
  [ops : (&mut ops (__tl_dyn-array String))]
  [ops-count : (&mut ops-count (__tl_dyn-array i64))])
  (:cold) : i64
  (let
    [first-index-text : String
      (native-data-index-text context first-index-node)]
    [second-index-text : String
      (native-data-index-text context second-index-node)]
    (if (or (string.eq first-index-text "") (string.eq second-index-text ""))
      -1
      (let
        [type-opened : i64
          (native-computed-expr-ops context params type-node ops ops-count)]
        (if (< type-opened 0)
          -1
          (begin
            (native-template-push!
              ops
              ops-count
              op
              first-index-text
              second-index-text
              "0")
            (+ type-opened 1)))))))

;; The `(comptime-host-local-set host session N 0 0)` local-set final text
;; for one binding slot.
(define (native-local-set-final [slot : i64])
  (:cold) : String
  (str_cat.str-cat
    "  (comptime-host-local-set host session "
    (string.int->string slot)
    " 0 0)\n"))

;; Compile one computed expression to a balanced code string evaluating to a
;; host status, ending with the `final` operation over the produced session
;; value. Quasiquoted fragments reuse the general template walker.
;; Returns "" outside the supported subset.
(define (native-computed-binary-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [left-node : i64]
  [right-node : i64]
  [op : String]
  [final : (& final str)])
  (:cold) : String
  (let
    [op-final : String
      (native-arm-block-with-final
        (native-single-op-ops op "0" "0" "0")
        1
        1
        final)]
    [right-code : String
      (native-computed-expr-code context params right-node op-final)]
    (if (string.eq right-code "")
      ""
      (native-computed-expr-code context params left-node right-code))))

(define (native-computed-expr-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [final : (& final str)])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(If cond-node then-node else-node)
      (native-computed-if-code
        context
        params
        cond-node
        then-node
        else-node
        final)]
    [(Begin exprs) (native-computed-begin-code context params (& exprs) final)]
    [(Match match-box)
      (native-computed-match-code context params match-box final)]
    ;; A let nested in a computed position preserves the enclosing expression's
    ;; continuation while giving its body access to the new locals. Refs #5603,
    ;; #6552.
    [(Let _) (native-computed-let-code context params node final)]
    ;; A mutation can be the selected value of an if/match even though its
    ;; language result is unit. Preserve any diagnostic status from evaluating
    ;; the assignment, then continue with the caller's unit continuation.
    ;; Refs #6644.
    [(Set _ _)
      (let
        [statement : String
          (native-computed-statement-code context params node)]
        (if (string.eq statement "")
          ""
          (native-status-sequence-code statement final)))]
    [(Call func args)
      (match (embedded-stdlib-tlci-unwrap-expr context func)
        [(Var head-id)
          (let
            [head : String (native-intern-str context head-id)]
            [argc : i64 (ast.ast-expr-list-len (& args))]
            (cond
              ;; A computed branch feeding `expr-var` must retain the outer
              ;; builder continuation. The linear op walker cannot flatten
              ;; lazy control flow into its eager stack protocol.
              [(and
                  (or
                    (string.eq head "comptime.expr-var")
                    (string.eq head "expr-var"))
                  (= argc 1)
                  (match (embedded-stdlib-tlci-unwrap-expr
                    context
                    (ast.ast-expr-list-get (& args) 0 0))
                    [(or (If _ _ _) (Match _)) true]
                    [(Call inner-func inner-args)
                      (match (embedded-stdlib-tlci-unwrap-expr
                        context
                        inner-func)
                        [(Var inner-head-id)
                          (and
                            (or
                              (string.eq
                                (native-intern-str context inner-head-id)
                                "comptime.string-append")
                              (string.eq
                                (native-intern-str context inner-head-id)
                                "string-append"))
                            (= (ast.ast-expr-list-len (& inner-args)) 2)
                            (or
                              (match (embedded-stdlib-tlci-unwrap-expr
                                context
                                (ast.ast-expr-list-get (& inner-args) 0 0))
                                [(or (If _ _ _) (Match _)) true]
                                [_ false])
                              (match (embedded-stdlib-tlci-unwrap-expr
                                context
                                (ast.ast-expr-list-get (& inner-args) 1 0))
                                [(or (If _ _ _) (Match _)) true]
                                [_ false])))]
                        [_ false])]
                    [_ false]))
                (native-computed-expr-code
                  context
                  params
                  (ast.ast-expr-list-get (& args) 0 0)
                  (native-arm-block-with-final
                    (native-single-op-ops
                      (tlci_core.tlci-host-callback-name expr-var-from-value)
                      "0"
                      "0"
                      "0")
                    1
                    1
                    final))]
              [(and
                  (or
                    (string.eq head "comptime.string-append")
                    (string.eq head "string-append"))
                  (= argc 2)
                  (or
                    (match (embedded-stdlib-tlci-unwrap-expr
                      context
                      (ast.ast-expr-list-get (& args) 0 0))
                      [(or (If _ _ _) (Match _)) true]
                      [_ false])
                    (match (embedded-stdlib-tlci-unwrap-expr
                      context
                      (ast.ast-expr-list-get (& args) 1 0))
                      [(or (If _ _ _) (Match _)) true]
                      [_ false])))
                (native-computed-binary-code
                  context
                  params
                  (ast.ast-expr-list-get (& args) 0 0)
                  (ast.ast-expr-list-get (& args) 1 0)
                  (tlci_core.tlci-host-callback-name string-append)
                  final)]
              ;; A control-flow value used as the tail of `expr-list-cons`
              ;; needs the caller's continuation: evaluate the head first,
              ;; lower the match/if tail, combine the two stack values, then
              ;; run the outer final. Refs #6552.
              [(and
                  (or
                    (string.eq head "comptime.expr-list-cons")
                    (string.eq head "expr-list-cons"))
                  (= argc 2)
                  (match (embedded-stdlib-tlci-unwrap-expr
                    context
                    (ast.ast-expr-list-get (& args) 1 0))
                    [(or (Match _) (If _ _ _)) true]
                    [_ false]))
                (native-computed-binary-code
                  context
                  params
                  (ast.ast-expr-list-get (& args) 0 0)
                  (ast.ast-expr-list-get (& args) 1 0)
                  (tlci_core.tlci-host-callback-name expr-list-cons)
                  final)]
              ;; `(comptime.expr-int data)`: reflection counts, local data, and
              ;; arithmetic over either flow into the literal builder without
              ;; forcing the value through the session stack. Refs #5701,
              ;; #5606.
              [(and
                  (or
                    (string.eq head "comptime.expr-int")
                    (string.eq head "expr-int"))
                  (= argc 1))
                (let
                  [data : EmbeddedNativeDataValue
                    (native-data-value
                      context
                      params
                      (ast.ast-expr-list-get (& args) 0 0))]
                  (if (string.eq data.text "")
                    (native-computed-expr-code-linear context params node final)
                    (string.concat4-borrowed
                      data.open
                      (string.concat3-borrowed
                        "  (let [q0 : i64 (comptime-host-expr-int-from-data host session "
                        data.text
                        " 0 0)] (if (not (= q0 0)) q0\n")
                      final
                      (str_cat.str-cat
                        "))\n"
                        (native-closing-parens (* 2 data.opens))))))]
              ;; `(comptime.comptime-error msg)` / `(comptime.error msg)`:
              ;; the message flows to the session diagnostic with the
              ;; diagnostic status, ignoring `final`.
              [(and
                  (or
                    (string.eq head "comptime.comptime-error")
                    (string.eq head "comptime.error")
                    (string.eq head "comptime-error"))
                  (= argc 1))
                (let
                  [ops : (__tl_dyn-array String)
                    (__tl_make-array String native-ops-cap)]
                  [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
                  [opened : i64
                    (native-computed-expr-ops
                      context
                      params
                      (ast.ast-expr-list-get (& args) 0 0)
                      (&mut ops)
                      (&mut ops-count))]
                  (if (or
                    (< opened 0)
                    (>= (array-ref ops-count 0) native-ops-cap))
                    ""
                    (native-arm-block-with-final
                      ops
                      (array-ref ops-count 0)
                      opened
                      "  (comptime-host-diagnostic-from-value host session 0 0 0)\n")))]
              [else
                (native-computed-expr-code-linear context params node final)]))]
        [_ (native-computed-expr-code-linear context params node final)])]
    [_ (native-computed-expr-code-linear context params node final)]))

;; The linear chain fallback for computed-expr-code.
(define (native-computed-expr-code-linear
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [final : (& final str)])
  (:cold) : String
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    [opened : i64
      (if (match (embedded-stdlib-tlci-unwrap-expr context node)
        [(Quasiquote _) true]
        [_ false])
        (native-body-ops context params node (&mut ops) (&mut ops-count))
        (native-computed-expr-ops
          context
          params
          node
          (&mut ops)
          (&mut ops-count)))]
    (if (or (< opened 0) (>= (array-ref ops-count 0) native-ops-cap))
      ""
      (native-arm-block-with-final ops (array-ref ops-count 0) opened final))))

;; Sequence two generated i64 status expressions without discarding an earlier
;; diagnostic/bad-request status.
(define (native-status-sequence-code [head : String] [rest : (& rest str)])
  (:cold) : String
  (let
    [status : String (native-temp-name!)]
    [binding : String (string.concat3-borrowed "  (let [" status " : i64\n")]
    [guard : String
      (string.concat5-borrowed "] (if (not (= " status " 0)) " status "\n")]
    (string.concat5-borrowed binding head guard rest "))\n")))

;; Failure paths below return `$tlci-unsupported`. `$` is excluded by
;; lex.is-symbol-char, so this bare token cannot be a source symbol or valid
;; generated code. SPEC 2.3 does not recognize a `\x01` control-byte escape.
;;
;; Compile the statement prefix of a computed `(begin ...)`; every prefix item
;; is an i64 status expression, and the final item is compiled separately with
;; the caller's result operation.
(define (native-computed-begin-statements-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [last : i64])
  (:cold) : String
  (if (>= index last)
    "  0\n"
    (let
      [head : String
        (native-computed-statement-code
          context
          params
          (ast.ast-expr-list-get exprs index 0))]
      (if (string.eq head "")
        "$tlci-unsupported"
        (let
          [rest : String
            (native-computed-begin-statements-code
              context
              params
              exprs
              (+ index 1)
              last)]
          (if (string.eq rest "$tlci-unsupported")
            "$tlci-unsupported"
            (native-status-sequence-code head rest)))))))

(define (native-computed-begin-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [exprs : (& exprs ast.AstExprList)]
  [final : (& final str)])
  (:cold) : String
  (let
    [count : i64 (ast.ast-expr-list-len exprs)]
    (if (= count 0)
      ""
      (let
        [prefix : String
          (native-computed-begin-statements-code
            context
            params
            exprs
            0
            (- count 1))]
        [tail : String
          (native-computed-expr-code
            context
            params
            (ast.ast-expr-list-get exprs (- count 1) 0)
            final)]
        (if (or (string.eq prefix "$tlci-unsupported") (string.eq tail ""))
          ""
          (native-status-sequence-code prefix tail))))))

;; A statement-position expression in a computed begin. The scoped string
;; concatenator needs unit, mutation of an i64-backed bool local, and if over a
;; scalar/probe condition. Refs #5656.
(define (native-computed-statement-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : String
  (native-full-walked-note!
    (str_cat.str-cat
      "statement-node:"
      (native-expr-kind-name (embedded-stdlib-tlci-unwrap-expr context node))))
  (native-computed-statement-code-inner context params node))

(define (native-computed-statement-code-inner
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Literal (Unit)) "  0\n"]
    [(Begin exprs)
      (native-computed-statement-list-code context params (& exprs) 0)]
    [(Let _) (native-let-statement-code context params node)]
    [(While cond-node body-node)
      (let
        [condition : EmbeddedNativeDataValue
          (native-condition-data-value context params cond-node)]
        [body-code : String
          (native-computed-statement-list-code context params (& body-node) 0)]
        (if (string.eq condition.text "")
          (native-fallback-code "statement-while:condition")
          (if (string.eq body-code "")
            (native-fallback-code "statement-while:body")
            (let
              [status : String (native-temp-name!)]
              [guard : String (native-temp-name!)]
              [fuel : String (native-temp-name!)]
              ;; Reevaluate the entire condition, including its probes and
              ;; temporaries, after each successful iteration.
              (str_cat.str-cat
                (string.concat5-borrowed
                  "  (let ["
                  (& status)
                  " : i64 0]\n  (while (if (= "
                  (& status)
                  " 0)\n")
                (string.concat5-borrowed
                  "  (let ["
                  (& guard)
                  " : i64 0]\n  (set! "
                  (& status)
                  "\n")
                ;; Charge one unit of comptime fuel per iteration, as the
                ;; entry does per call, so a loop that never ends stops with
                ;; the fuel diagnostic instead of hanging the compiler (#11045).
                (native-fuel-guard-open (string.copy (& fuel)))
                (native-data-store-status-code
                  condition
                  (string.copy (& guard)))
                (string.concat3-borrowed ")))\n  (if (= " (& status) " 0) (= ")
                guard
                (string.concat3-borrowed
                  " 1) false))\n  false)\n  (set! "
                  (& status)
                  "\n")
                body-code
                "))\n"
                status
                ")\n")))))]
    [(Set name-id value-node)
      (let
        [target : String
          (native-data-local-text (native-intern-str context name-id))]
        (if (not (string.eq target ""))
          (let
            [value : EmbeddedNativeDataValue
              (native-data-value context params value-node)]
            (if (string.eq value.text "")
              ""
              (str_cat.str-cat
                value.open
                "  (begin\n  (set! "
                target
                " "
                value.text
                ")\n  0)\n"
                (native-closing-parens (* 2 value.opens)))))
          (let
            [slot : i64
              (native-local-index (native-intern-str context name-id))]
            (if (< slot 0)
              ""
              (native-computed-expr-code
                context
                params
                value-node
                (native-local-set-final slot))))))]
    [(If cond-node then-node else-node)
      (let
        [condition : EmbeddedNativeDataValue
          (native-condition-data-value context params cond-node)]
        [then-code : String
          (native-computed-statement-code context params then-node)]
        [else-code : String
          (native-computed-statement-code context params else-node)]
        ;; Preserve the first precise blocker reason in normal lowering.
        ;; lint-allow: nested-if-ladder
        (if (string.eq condition.text "")
          (native-fallback-code "statement-if:condition")
          (if (string.eq then-code "")
            (native-fallback-code "statement-if:then")
            (if (string.eq else-code "")
              (native-fallback-code "statement-if:else")
              (str_cat.str-cat
                condition.open
                "  (if (= "
                condition.text
                " 1)\n"
                then-code
                else-code
                ")\n"
                (native-closing-parens (* 2 condition.opens)))))))]
    ;; Statement-position matches use the same status continuation as calls:
    ;; mutations and diagnostics in the selected arm are preserved, while an
    ;; ordinary unit result is discarded. Format-plan validation exercises
    ;; this shape inside compile-time loops. Refs #6644.
    [(Match _)
      (let
        [code : String (native-computed-expr-code context params node "  0\n")]
        (if (string.eq code "")
          (native-fallback-code "statement-match:lowering")
          code))]
    ;; Diagnostic calls ignore this final and retain their interpreted status.
    [(Call _ _) (native-computed-expr-code context params node "  0\n")]
    [_
      (native-fallback-code
        (str_cat.str-cat
          "statement-node:"
          (native-expr-kind-name
            (embedded-stdlib-tlci-unwrap-expr context node))))]))

;; Each statement returns a host status. The final status is already the
;; sequence result, including any callback failure.
(define (native-computed-statement-list-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [exprs : (& exprs ast.AstExprList)]
  [index : i64])
  (:cold) : String
  (if (>= index (ast.ast-expr-list-len exprs))
    "  0\n"
    (let
      [head : String
        (native-computed-statement-code
          context
          params
          (ast.ast-expr-list-get exprs index 0))]
      (if (string.eq head "")
        (native-fallback-code
          (str_cat.str-cat
            "statement-list:item-"
            (string.int->string index)
            ":"
            (native-expr-kind-name
              (embedded-stdlib-tlci-unwrap-expr
                context
                (ast.ast-expr-list-get exprs index 0)))))
        (if (= (+ index 1) (ast.ast-expr-list-len exprs))
          head
          (let
            [rest : String
              (native-computed-statement-list-code
                context
                params
                exprs
                (+ index 1))]
            (if (string.eq rest "")
              ""
              (native-status-sequence-code head rest))))))))

(define (native-let-statement-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Let let-box)
      (match (deref let-box)
        [(Let bindings body)
          (let
            [saved : i64 (array-ref embedded-native-local-len 0)]
            [data-saved : i64 (array-ref native-data-local-len 0)]
            [opens : (__tl_dyn-array i64) (__tl_make-array 0)]
            [open-code : String
              (native-let-bindings-open
                context
                params
                (& bindings)
                0
                (&mut opens))]
            (if (string.eq open-code "$tlci-unsupported")
              (begin
                (native-fallback-reason-note! "statement-let:bindings")
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                (if embedded-native-full-blocker-diagnostic-active
                  "  0\n"
                  ""))
              (let
                [body-code : String
                  (native-computed-statement-code context params body)]
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                (if (string.eq body-code "")
                  (native-fallback-code "statement-let:body")
                  (str_cat.str-cat
                    open-code
                    body-code
                    (native-closing-parens (array-ref opens 0)))))))])]
    [_ ""]))

;; Scalar conditions (including mutable data locals and local Expr probes) use
;; the same continuation shape as specialized length/string guards.
(define (native-computed-data-if-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [cond-node : i64]
  [then-code : String]
  [else-code : String])
  (:cold) : String
  (let
    [condition : EmbeddedNativeDataValue
      (native-condition-data-value context params cond-node)]
    (if (string.eq condition.text "")
      ""
      (str_cat.str-cat
        condition.open
        "  (if (= "
        condition.text
        " 1)\n"
        then-code
        else-code
        ")\n"
        (native-closing-parens (* 2 condition.opens))))))

;: The type-operand index of `(comptime.expr-int (array-length T))` given the
;: builder's argument list, or -1 when the argument is any other shape.
;: Refs #5701.
;; A one-entry ops array for a single host op.
(define (native-single-op-ops
  [op : String]
  [arg-a : String]
  [arg-b : String]
  [arg-c : String])
  (:cold) : (__tl_dyn-array String)
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    (native-template-push! (&mut ops) (&mut ops-count) op arg-a arg-b arg-c)
    ops))

;; `(if (string.eq A B) then else)` or `(if (cmp (expr-list-length p) lit)
;; then else)` with computed branches sharing one `final` operation.
(define (native-computed-if-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [cond-node : i64]
  [then-node : i64]
  [else-node : i64]
  [final : (& final str)])
  (:cold) : String
  (let
    [then-code : String
      (native-computed-expr-code context params then-node final)]
    (if (string.eq then-code "")
      ""
      (let
        [else-code : String
          (native-computed-expr-code context params else-node final)]
        (if (string.eq else-code "")
          ""
          (match (native-length-probe context params cond-node)
            [(LengthProbe param ordinal literal)
              (str_cat.str-cat
                "  (let [t0 : i64 (comptime-host-expr-list-length host session "
                (string.int->string param)
                " 0 0)]\n"
                "  (if (< t0 0)\n  "
                (string.int->string
                  tlci_core.tlci-host-callback-status-bad-request)
                "\n  (if ("
                (native-comparison-spelling ordinal)
                " t0 "
                (string.int->string literal)
                ")\n"
                then-code
                else-code
                ")))\n")]
            [(NoLengthProbe)
              (match (embedded-stdlib-tlci-unwrap-expr context cond-node)
                [(Call cond-func cond-args)
                  (match (embedded-stdlib-tlci-unwrap-expr context cond-func)
                    [(Var cond-head)
                      (let
                        [cond-name : String
                          (native-intern-str context cond-head)]
                        (cond
                          [(and
                              (or
                                (string.eq cond-name "comptime.array-dynamic?")
                                (string.eq cond-name "array-dynamic?"))
                              (= (ast.ast-expr-list-len (& cond-args)) 1))
                            (let
                              [ops : (__tl_dyn-array String)
                                (__tl_make-array String native-ops-cap)]
                              [ops-count : (__tl_dyn-array i64)
                                (__tl_make-array 0)]
                              [opened : i64
                                (native-computed-expr-ops
                                  context
                                  params
                                  (ast.ast-expr-list-get (& cond-args) 0 0)
                                  (&mut ops)
                                  (&mut ops-count))]
                              (if (or
                                (< opened 0)
                                (>= (array-ref ops-count 0) native-ops-cap))
                                ""
                                (native-arm-block-with-final
                                  ops
                                  (array-ref ops-count 0)
                                  opened
                                  (str_cat.str-cat
                                    "  (let [t0 : i64 (comptime-host-array-dynamic? host session 0 0 0)] (if (< t0 0)\n  "
                                    (string.int->string
                                      tlci_core.tlci-host-callback-status-bad-request)
                                    "\n  (if (= t0 1)\n"
                                    then-code
                                    else-code
                                    ")))\n"))))]
                          [else
                            (native-computed-data-if-code
                              context
                              params
                              cond-node
                              then-code
                              else-code)]))]
                    [_
                      (native-computed-data-if-code
                        context
                        params
                        cond-node
                        then-code
                        else-code)])]
                [_
                  (native-computed-data-if-code
                    context
                    params
                    cond-node
                    then-code
                    else-code)])]))))))

;; A computed value-position match first recognizes the narrow Expr.Var
;; destructuring shape used to validate generated-name operands. The bound name
;; is staged in a session local, so the arm may return it through the caller's
;; `final`; the wildcard arm retains the interpreted diagnostic path. Refs
;; #5606.
(define (native-computed-var-match-arm-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [param : i64]
  [pat-args : (& pat-args ast.AstPatternList)]
  [body-node : i64]
  [final : (& final str)])
  (:cold) : String
  (let
    [saved : i64 (array-ref embedded-native-local-len 0)]
    [slot : i64
      (match (ast.ast-pattern-list-get pat-args 0 (ast.ast-pattern-fallback))
        [(Binding bind-id) (native-binder-push! context bind-id)]
        [(Wildcard) -2]
        [_ -1])]
    [arm-code : String
      (if (= slot -1)
        ""
        (native-computed-expr-code context params body-node final))]
    (set! (array-ref embedded-native-local-len 0) saved)
    (let
      [rest-code : String
        (native-computed-var-match-arms-code
          context
          params
          arms
          (+ index 1)
          param
          final)]
      (if (or (string.eq arm-code "") (string.eq rest-code ""))
        ""
        (let
          [probe : String (native-temp-name!)]
          (str_cat.str-cat
            "  (let ["
            (string.copy (& probe))
            " : i64 (comptime-host-operand-expr-var? host session "
            (string.int->string param)
            " 0 0)]\n"
            "  (if (< "
            (string.copy (& probe))
            " 0)\n  "
            (string.int->string tlci_core.tlci-host-callback-status-bad-request)
            "\n  (if (= "
            probe
            " 1)\n"
            (if (>= slot 0)
              (str_cat.str-cat
                "  (let [s"
                (string.int->string slot)
                " : i64\n"
                (native-arm-block-with-final
                  (native-single-op-ops
                    (tlci_core.tlci-host-callback-name operand-expr-var-name)
                    (string.int->string param)
                    "0"
                    "0")
                  1
                  1
                  (native-local-set-final slot))
                "] (if (not (= s"
                (string.int->string slot)
                " 0)) s"
                (string.int->string slot)
                "\n")
              "")
            arm-code
            (if (>= slot 0)
              "))\n"
              "")
            rest-code
            ")))\n"))))))

(define (native-computed-var-match-arms-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [param : i64]
  [final : (& final str)])
  (:cold) : String
  (if (>= index arms.len)
    "  0\n"
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Variant name-id args-box)
            (if (and
              (string.eq (native-expr-variant-name context name-id) "Var")
              (= args-box.len 1))
              (native-computed-var-match-arm-code
                context
                params
                arms
                index
                param
                args-box
                body-node
                final)
              "")]
          [(Wildcard)
            (native-computed-expr-code context params body-node final)]
          [_ ""])])))

;; The Expr.Var scrutinee may itself be computed (for example an element read
;; from a variadic ExprList). Preserve its historical generated names while
;; routing the two-arm `[Expr.Var name => ...] [_ => ...]` form through the
;; shared single-payload match generator.
(define (native-computed-local-var-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [final : (& final str)])
  (:cold) : String
  (native-computed-local-payload-match-code
    context
    params
    scrutinee
    arms
    "Var"
    (tlci_core.tlci-host-callback-name local-expr-var?)
    (tlci_core.tlci-host-callback-name local-expr-var-name)
    "__tlci_var_match"
    "vm"
    "vb"
    final))

;; Stage a computed Expr and destructure one single-payload variant from a
;; two-arm `[Variant payload => ...] [_ => ...]` match. The probe is data-valued;
;; the payload operation pushes the preserved CTFE value into the binding slot.
(define (native-computed-local-payload-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [variant : String]
  [probe-op : String]
  [payload-op : String]
  [local-name : String]
  [scrutinee-status-prefix : String]
  [binding-status-prefix : String]
  [final : (& final str)])
  (:cold) : String
  (if (not (= arms.len 2))
    ""
    (match (& (array-ref arms.slots 0))
      [(Arm first-pattern first-body)
        (match (& (array-ref arms.slots 1))
          [(Arm second-pattern second-body)
            (match first-pattern
              [(Variant name-id args-box)
                (if (or
                  (not
                    (string.eq
                      (native-expr-variant-name context name-id)
                      variant))
                  (not (= args-box.len 1))
                  (not
                    (match second-pattern
                      [(Wildcard) true]
                      [_ false])))
                  ""
                  (match (ast.ast-pattern-list-get
                    args-box
                    0
                    (ast.ast-pattern-fallback))
                    [(Binding bind-id)
                      (let
                        [saved : i64 (array-ref embedded-native-local-len 0)]
                        [scrut-slot : i64 (native-local-push! local-name)]
                        [arm-saved : i64
                          (array-ref embedded-native-local-len 0)]
                        [bind-slot : i64
                          (native-local-push!
                            (native-intern-str context bind-id))]
                        [then-code : String
                          (if (or (< scrut-slot 0) (< bind-slot 0))
                            ""
                            (native-computed-expr-code
                              context
                              params
                              first-body
                              final))]
                        [_restore-arm : unit
                          (set!
                            (array-ref embedded-native-local-len 0)
                            arm-saved)]
                        [else-code : String
                          (if (< scrut-slot 0)
                            ""
                            (native-computed-expr-code
                              context
                              params
                              second-body
                              final))]
                        [scrut-code : String
                          (if (< scrut-slot 0)
                            ""
                            (native-computed-expr-code
                              context
                              params
                              scrutinee
                              (native-local-set-final scrut-slot)))]
                        [_restore : unit
                          (set! (array-ref embedded-native-local-len 0) saved)]
                        (if (or
                          (string.eq scrut-code "")
                          (string.eq then-code "")
                          (string.eq else-code ""))
                          ""
                          (let
                            [probe : String (native-temp-name!)]
                            (str_cat.str-cat
                              "  (let ["
                              (string.copy (& scrutinee-status-prefix))
                              (string.int->string scrut-slot)
                              " : i64\n"
                              scrut-code
                              "] (if (not (= "
                              (string.copy (& scrutinee-status-prefix))
                              (string.int->string scrut-slot)
                              " 0)) "
                              scrutinee-status-prefix
                              (string.int->string scrut-slot)
                              "\n  (let ["
                              (string.copy (& probe))
                              " : i64 (comptime-host-"
                              probe-op
                              " host session "
                              (string.int->string scrut-slot)
                              " 0 0)]\n  (if (< "
                              (string.copy (& probe))
                              " 0)\n  "
                              (string.int->string
                                tlci_core.tlci-host-callback-status-bad-request)
                              "\n  (if (= "
                              probe
                              " 1)\n"
                              "  (let ["
                              (string.copy (& binding-status-prefix))
                              (string.int->string bind-slot)
                              " : i64\n"
                              (native-arm-block-with-final
                                (native-single-op-ops
                                  payload-op
                                  (string.int->string scrut-slot)
                                  "0"
                                  "0")
                                1
                                1
                                (native-local-set-final bind-slot))
                              "] (if (not (= "
                              (string.copy (& binding-status-prefix))
                              (string.int->string bind-slot)
                              " 0)) "
                              binding-status-prefix
                              (string.int->string bind-slot)
                              "\n"
                              then-code
                              "))\n"
                              else-code
                              ")))))\n"))))]
                    [_ ""]))]
              [_ ""])])])))

;; Stage a computed Expr and destructure a two-arm `Expr.Int`/wildcard match.
;; Unlike Expr.Begin/Expr.Var payloads, the integer binds as generated i64 data
;; so arithmetic and list indexing in the selected arm retain their normal
;; native lowering. Refs #6644.
(define (native-computed-local-int-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [final : (& final str)])
  (:cold) : String
  (if (not (= arms.len 2))
    ""
    (match (& (array-ref arms.slots 0))
      [(Arm first-pattern first-body)
        (match (& (array-ref arms.slots 1))
          [(Arm second-pattern second-body)
            (match first-pattern
              [(Variant name-id args-box)
                (if (or
                  (not
                    (string.eq (native-expr-variant-name context name-id) "Int"))
                  (not (= args-box.len 1))
                  (not
                    (match second-pattern
                      [(Wildcard) true]
                      [_ false])))
                  ""
                  (let
                    [saved : i64 (array-ref embedded-native-local-len 0)]
                    [scrut-slot : i64 (native-local-push! "__tlci_int_match")]
                    [data-saved : i64 (array-ref native-data-local-len 0)]
                    [probe : String (native-temp-name!)]
                    [value : String (native-temp-name!)]
                    [bound : bool
                      (match (ast.ast-pattern-list-get
                        args-box
                        0
                        (ast.ast-pattern-fallback))
                        [(Wildcard) true]
                        [(Binding bind-id)
                          (native-data-local-push!
                            (native-intern-str context bind-id)
                            (owned_view.compiler-owned-shared-view value))]
                        [_ false])]
                    [then-code : String
                      (if (or (< scrut-slot 0) (not bound))
                        ""
                        (native-computed-expr-code
                          context
                          params
                          first-body
                          final))]
                    [_restore-data : unit
                      (set! (array-ref native-data-local-len 0) data-saved)]
                    [else-code : String
                      (if (< scrut-slot 0)
                        ""
                        (native-computed-expr-code
                          context
                          params
                          second-body
                          final))]
                    [scrut-code : String
                      (if (< scrut-slot 0)
                        ""
                        (native-computed-expr-code
                          context
                          params
                          scrutinee
                          (native-local-set-final scrut-slot)))]
                    [_restore : unit
                      (set! (array-ref embedded-native-local-len 0) saved)]
                    (if (or
                      (string.eq scrut-code "")
                      (string.eq then-code "")
                      (string.eq else-code ""))
                      ""
                      (str_cat.str-cat
                        "  (let [im"
                        (string.int->string scrut-slot)
                        " : i64\n"
                        scrut-code
                        "] (if (not (= im"
                        (string.int->string scrut-slot)
                        " 0)) im"
                        (string.int->string scrut-slot)
                        "\n  (let ["
                        (string.copy (& probe))
                        " : i64 (comptime-host-local-expr-int? host session "
                        (string.int->string scrut-slot)
                        " 0 0)]\n  (if (< "
                        (string.copy (& probe))
                        " 0)\n  "
                        (string.int->string
                          tlci_core.tlci-host-callback-status-bad-request)
                        "\n  (if (= "
                        probe
                        " 1)\n  (let ["
                        value
                        " : i64 (comptime-host-local-expr-int-value host session "
                        (string.int->string scrut-slot)
                        " 0 0)]\n"
                        then-code
                        ")\n"
                        else-code
                        ")))))\n"))))]
              [_ ""])])])))

;; Match an i64-valued compile-time expression against integer literal arms.
;; Each selected body keeps the enclosing continuation, including diagnostic
;; arms; a wildcard is the terminal default.
(define (native-computed-int-match-arms-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [value : (& value str)]
  [final : (& final str)])
  (:cold) : String
  (if (>= index arms.len)
    "  0\n"
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Literal (Int literal _))
            (let
              [arm-code : String
                (native-computed-expr-code context params body-node final)]
              [rest-code : String
                (native-computed-int-match-arms-code
                  context
                  params
                  arms
                  (+ index 1)
                  value
                  final)]
              (if (or (string.eq arm-code "") (string.eq rest-code ""))
                ""
                (str_cat.str-cat
                  "  (if (= "
                  (string.copy value)
                  " "
                  (string.int->string literal)
                  ")\n"
                  arm-code
                  rest-code
                  ")\n")))]
          [(Wildcard)
            (native-computed-expr-code context params body-node final)]
          [_ ""])])))

(define (native-computed-int-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [final : (& final str)])
  (:cold) : String
  (let
    [value : EmbeddedNativeDataValue
      (native-data-value context params scrutinee)]
    [arms-code : String
      (if (string.eq value.text "")
        ""
        (native-computed-int-match-arms-code
          context
          params
          arms
          0
          value.text
          final))]
    (if (string.eq arms-code "")
      ""
      (str_cat.str-cat
        value.open
        arms-code
        (native-closing-parens (* 2 value.opens))))))

;; A computed `(match scrutinee ["literal" arm] ... [_ else])` over a String
;; scrutinee: the scrutinee is computed into a fresh session slot, then each
;; literal arm compares with raw local-get/string-value/string-eq chains.
(define (native-computed-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [match-box : (Box ast.AstMatch)]
  [final : (& final str)])
  (:cold) : String
  (match (__tl-box-place match-box)
    [(Match scrutinee arms)
      (let
        [param : i64 (native-var-param-index context params scrutinee)]
        [value-text : String
          (if (< param 0)
            (native-computed-local-var-match-code
              context
              params
              scrutinee
              (& arms)
              final)
            (native-computed-var-match-arms-code
              context
              params
              (& arms)
              0
              param
              final))]
        (if (not (string.eq value-text ""))
          value-text
          (let
            [payload-text : String
              (native-computed-local-payload-match-code
                context
                params
                scrutinee
                (& arms)
                "Begin"
                (tlci_core.tlci-host-callback-name local-expr-begin?)
                (tlci_core.tlci-host-callback-name local-expr-begin-items)
                "__tlci_payload_match"
                "pm"
                "pb"
                final)]
            (if (not (string.eq payload-text ""))
              payload-text
              (let
                [local-int-text : String
                  (native-computed-local-int-match-code
                    context
                    params
                    scrutinee
                    (& arms)
                    final)]
                (if (not (string.eq local-int-text ""))
                  local-int-text
                  (let
                    [int-text : String
                      (native-computed-int-match-code
                        context
                        params
                        scrutinee
                        (& arms)
                        final)]
                    (if (not (string.eq int-text ""))
                      int-text
                      (native-computed-string-match-code
                        context
                        params
                        scrutinee
                        (& arms)
                        final)))))))))]))

(define (native-computed-string-match-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [final : (& final str)])
  (:cold) : String
  (let
    [saved : i64 (array-ref embedded-native-local-len 0)]
    [slot : i64 (native-local-push! "__tlci_match")]
    [text : String
      (if (< slot 0)
        ""
        (let
          [scrut-code : String
            (native-computed-expr-code
              context
              params
              scrutinee
              (native-local-set-final slot))]
          (if (string.eq scrut-code "")
            ""
            (let
              [arms-code : String
                (native-computed-match-arms-code
                  context
                  params
                  arms
                  0
                  slot
                  final)]
              (if (string.eq arms-code "")
                ""
                (str_cat.str-cat
                  "  (let [m"
                  (string.int->string slot)
                  " : i64\n"
                  scrut-code
                  "] (if (not (= m"
                  (string.int->string slot)
                  " 0)) m"
                  (string.int->string slot)
                  "\n"
                  arms-code
                  "))\n"))))))]
    (set! (array-ref embedded-native-local-len 0) saved)
    text))

(define (native-computed-match-arms-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [slot : i64]
  [final : (& final str)])
  (:cold) : String
  (if (>= index arms.len)
    "  0\n"
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Literal (String sid))
            (let
              [lit : String (native-intern-str context sid)]
              [blockers-before : i64 native-full-blocker-events]
              [arm-code : String
                (native-computed-expr-code context params body-node final)]
              [rest-code : String
                (native-computed-match-arms-code
                  context
                  params
                  arms
                  (+ index 1)
                  slot
                  final)]
              (if (string.eq arm-code "")
                (begin
                  (when
                    (native-fallback-unreported-since? blockers-before)
                    (native-fallback-reason-note!
                      (str_cat.str-cat
                        "computed-match-arm:"
                        (string.int->string index)
                        ":body-shape:"
                        (native-expr-kind-name
                          (embedded-stdlib-tlci-unwrap-expr context body-node)))))
                  "")
                (if (string.eq rest-code "")
                  ""
                  (str_cat.str-cat
                    "  (let [t"
                    (string.int->string index)
                    " : i64 (comptime-host-local-get host session "
                    (string.int->string slot)
                    " 0 0)] (if (not (= t"
                    (string.int->string index)
                    " 0)) t"
                    (string.int->string index)
                    "\n  (let [u"
                    (string.int->string index)
                    " : i64 (comptime-host-string-value host session "
                    (native-name-arg (embedded-native-escape-string (& lit)))
                    " "
                    (string.int->string (string.string-length lit))
                    " 0)] (if (not (= u"
                    (string.int->string index)
                    " 0)) u"
                    (string.int->string index)
                    "\n  (let [c"
                    (string.int->string index)
                    " : i64 (comptime-host-string-eq host session 0 0 0)] (if (< c"
                    (string.int->string index)
                    " 0)\n  "
                    (string.int->string
                      tlci_core.tlci-host-callback-status-bad-request)
                    "\n  (if (= c"
                    (string.int->string index)
                    " 1)\n"
                    arm-code
                    rest-code
                    ")))))))\n"))))]
          [(Wildcard)
            (let
              [blockers-before : i64 native-full-blocker-events]
              [arm-code : String
                (native-computed-expr-code context params body-node final)]
              (if (string.eq arm-code "")
                (begin
                  (when
                    (native-fallback-unreported-since? blockers-before)
                    (native-fallback-reason-note!
                      (str_cat.str-cat
                        "computed-match-arm:"
                        (string.int->string index)
                        ":body-shape:"
                        (native-expr-kind-name
                          (embedded-stdlib-tlci-unwrap-expr context body-node)))))
                  "")
                arm-code))]
          [_ ""])])))

;; Compile a let used in value position while preserving the caller's final
;; continuation. The binding protocol is shared with body-level lets, but the
;; final body expression must feed its enclosing match/call instead of
;; committing the macro result directly. Refs #6552.
(define (native-computed-let-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64]
  [final : (& final str)])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Let let-box)
      (match (deref let-box)
        [(Let bindings body)
          (let
            [saved : i64 (array-ref embedded-native-local-len 0)]
            [data-saved : i64 (array-ref native-data-local-len 0)]
            [opens : (__tl_dyn-array i64) (__tl_make-array 0)]
            [open-code : String
              (native-let-bindings-open
                context
                params
                (& bindings)
                0
                (&mut opens))]
            (if (string.eq open-code "$tlci-unsupported")
              (begin
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                "")
              (let
                [body-code : String
                  (native-computed-expr-code context params body final)]
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                (if (string.eq body-code "")
                  ""
                  (str_cat.str-cat
                    open-code
                    body-code
                    (native-closing-parens (array-ref opens 0)))))))]
        [_ ""])]
    [_ ""]))

;; Compile a let-rooted body: each binding's init becomes either a compile-time
;; data local (a scalar the host answers as data) or a session slot holding a
;; comptime value, then the body compiles with the new locals visible. let*
;; scoping: binding inits see only earlier locals, and both local tables are
;; restored afterwards. Refs #5603, #5701.
(define (native-let-body-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(Let let-box)
      (match (deref let-box)
        [(Let bindings body)
          (let
            [saved : i64 (array-ref embedded-native-local-len 0)]
            [data-saved : i64 (array-ref native-data-local-len 0)]
            [opens : (__tl_dyn-array i64) (__tl_make-array 0)]
            [open-code : String
              (native-let-bindings-open
                context
                params
                (& bindings)
                0
                (&mut opens))]
            (if (string.eq open-code "$tlci-unsupported")
              (begin
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                "")
              (let
                [body-code : String (native-body-code context params body)]
                (set! (array-ref embedded-native-local-len 0) saved)
                (set! (array-ref native-data-local-len 0) data-saved)
                (if (string.eq body-code "")
                  ""
                  (str_cat.str-cat
                    open-code
                    body-code
                    (native-closing-parens (array-ref opens 0)))))))]
        [_ ""])]
    [_ ""]))

;; The open chain for one or more bindings, or `$tlci-unsupported` on failure
;; (an invalid source token, as documented above). `opens` accumulates
;; the closing parens the chain owes, which is per binding neither fixed nor
;; the same across the two binding kinds: a session binding always opens a
;; let/if pair, a probed data binding opens one pair per probe, and a data
;; binding that folds to plain arithmetic over names already in scope opens
;; nothing at all.
(define (native-let-bindings-open
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [bindings : (& bindings ast.AstLetBindingList)]
  [index : i64]
  [opens : (&mut opens (__tl_dyn-array i64))])
  (:cold) : String
  (if (>= index bindings.len)
    ""
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (let
          [blockers-before : i64 native-full-blocker-events]
          [binding-code : String
            (native-let-binding-open context params name maybe-ty init opens)]
          (if (string.eq binding-code "$tlci-unsupported")
            (begin
              (when
                (native-fallback-unreported-since? blockers-before)
                (native-fallback-reason-note!
                  (str_cat.str-cat
                    "let-binding:"
                    (native-intern-str context name)
                    ":unsupported-init")))
              (if embedded-native-full-blocker-diagnostic-active
                (native-let-bindings-open
                  context
                  params
                  bindings
                  (+ index 1)
                  opens)
                "$tlci-unsupported"))
            (let
              [rest : String
                (native-let-bindings-open
                  context
                  params
                  bindings
                  (+ index 1)
                  opens)]
              (if (string.eq rest "$tlci-unsupported")
                "$tlci-unsupported"
                (str_cat.str-cat binding-code rest)))))])))

;; One binding: an i64-valued init joins the compile-time data table. Materialize
;; every such binding as a generated local: interpreted let evaluates the init
;; once, and statement-position `set!` may update any scalar binding (not just a
;; literal bool). Session values use host local slots below.
;; Anything else is computed into a session slot. A name that would shadow a
;; binding in the *other* table keeps the fallback shell: the two tables are
;; searched independently, so the shadowed spelling would resolve to the data
;; local in index position and to the stale session slot in template position.
;; Refs #5603, #5701, #5656.
(define (native-let-binding-open
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [name : i64]
  [maybe-ty : ast.AstMaybeType]
  [init : i64]
  [opens : (&mut opens (__tl_dyn-array i64))])
  (:cold) : String
  (let
    [data : EmbeddedNativeDataValue (native-data-value context params init)]
    (if (not (string.eq data.text ""))
      (let
        [generated : String (native-temp-name!)]
        (if (and
          (< (native-local-index (native-intern-str context name)) 0)
          (native-data-local-push!
            (native-intern-str context name)
            (owned_view.compiler-owned-shared-view generated)))
          (begin
            (set!
              (array-ref opens 0)
              (+ (array-ref opens 0) (* 2 data.opens) 1))
            (str_cat.str-cat
              data.open
              "  (let ["
              generated
              " : i64 "
              data.text
              "]\n"))
          "$tlci-unsupported"))
      (if (not
        (string.eq (native-data-local-text (native-intern-str context name)) ""))
        "$tlci-unsupported"
        (native-let-session-binding-open
          context
          params
          name
          maybe-ty
          init
          opens)))))

(define (native-let-session-binding-open
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [name : i64]
  [maybe-ty : ast.AstMaybeType]
  [init : i64]
  [opens : (&mut opens (__tl_dyn-array i64))])
  (:cold) : String
  (let
    [boolean? : bool
      (match maybe-ty
        [(Some (Bool)) true]
        [_ false])]
    ;; Resolve the initializer in the enclosing scope. A nested initializer
    ;; can reuse this slot until its result is ready to store here.
    [slot : i64 (array-ref embedded-native-local-len 0)]
    [init-code : String
      (native-computed-expr-code
        context
        params
        init
        (native-local-set-final slot))]
    (if (or
      (string.eq init-code "")
      (< (native-local-push-kind! (native-intern-str context name) boolean?) 0))
      "$tlci-unsupported"
      (begin
        (set! (array-ref opens 0) (+ (array-ref opens 0) 2))
        (str_cat.str-cat
          "  (let [s"
          (string.int->string slot)
          " : i64\n"
          init-code
          "] (if (not (= s"
          (string.int->string slot)
          " 0)) s"
          (string.int->string slot)
          "\n")))))

(define (native-closing-parens [count : i64])
  (:cold) : String
  (if (<= count 0)
    ""
    (str_cat.str-cat ")" (native-closing-parens (- count 1)))))

;; Desugar `(match (type-kind T) ["kind" template] ...)` into nested
;; type-kind-eq queries with a complete arm block per match; an unmatched
;; scrutinee falls back to the interpreter by returning ok with no result.
;; Returns "" when the body is outside the supported shape.
(define (native-match-arms
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [probe-op : (& probe-op str)]
  [type-index : i64]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64])
  (:cold) : String
  ;; Falling off the end of the arm chain is itself an interpreted-arm site: it
  ;; is reached at run time whenever no arm's probe matched, which only happens
  ;; for a dispatch with no wildcard default. Mark it so the coverage report
  ;; counts it; a dispatch that does end in a wildcard never reaches here.
  (if (>= index arms.len)
    (native-interpreted-arm-code)
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Literal (String sid))
            (let
              [kind : String (native-intern-str context sid)]
              [arm-code : String (native-body-code context params body-node)]
              [rest : String
                (native-match-arms
                  context
                  params
                  probe-op
                  type-index
                  arms
                  (+ index 1))]
              (if (string.eq rest "")
                ""
                (str_cat.str-cat
                  "  (let [t"
                  (string.int->string index)
                  " : i64 (comptime-host-"
                  (string.copy probe-op)
                  " host session "
                  (string.int->string type-index)
                  " "
                  (native-name-arg (& kind))
                  " "
                  (string.int->string (string.string-length kind))
                  ")]\n"
                  "  (if (< t"
                  (string.int->string index)
                  " 0)\n"
                  "  "
                  (string.int->string
                    tlci_core.tlci-host-callback-status-bad-request)
                  "\n"
                  "  (if (= t"
                  (string.int->string index)
                  " 1)\n"
                  (if (string.eq arm-code "")
                    (native-interpreted-arm-code)
                    arm-code)
                  "\n"
                  rest
                  ")))\n")))]
          ;; A wildcard arm ends the chain: nothing after it is reachable, so
          ;; its body compiles as the final alternative instead of handing the
          ;; scrutinee back to the interpreter (`stdlib.eq/inline-eq` raises a
          ;; comptime-error there; `stdlib.hash/hash` generates its module for
          ;; every type except `unit`). Refs #5658.
          [(Wildcard)
            (let
              [arm-code : String (native-body-code context params body-node)]
              (if (string.eq arm-code "")
                (native-interpreted-arm-code)
                arm-code))]
          [_ (native-interpreted-arm-code)])])))

;; One recognized string-dispatch scrutinee: the data probe op and the operand
;; index it reads. Refs #5604.
(defenum EmbeddedNativeScrutineeProbe
  (ScrutineeProbe String i64)
  (NoScrutineeProbe))

;; Recognize the three string-valued scrutinee shapes the stdlib dispatches
;; on: `(type-kind T)` over a type operand, `(type-kind (comptime.expr-type
;; e))` over an Expr operand's produced type, and `(type-key T)`. Each maps to
;; a probe with the same 1/0-as-data contract, so the arm chain is identical.
(define (native-scrutinee-probe
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [scrutinee : i64])
  (:cold) : EmbeddedNativeScrutineeProbe
  (match (embedded-stdlib-tlci-unwrap-expr context scrutinee)
    [(Call head-id args)
      (match (embedded-stdlib-tlci-unwrap-expr context head-id)
        [(Var head-name)
          (let
            [head : String (native-intern-str context head-name)]
            [kind? : bool
              (or
                (string.eq head "type-kind")
                (string.eq head "comptime.type-kind"))]
            [key? : bool
              (or
                (string.eq head "type-key")
                (string.eq head "comptime.type-key"))]
            (if (or
              (not (or kind? key?))
              (not (= (ast.ast-expr-list-len (& args)) 1)))
              (NoScrutineeProbe)
              (let
                [arg-node : i64 (ast.ast-expr-list-get (& args) 0 0)]
                [direct : i64 (native-var-param-index context params arg-node)]
                (if (>= direct 0)
                  (ScrutineeProbe
                    (if kind?
                      (tlci_core.tlci-host-callback-name operand-type-kind-eq)
                      (tlci_core.tlci-host-callback-name operand-type-key-eq))
                    direct)
                  ;; `(type-kind (comptime.expr-type e))` is the only nested
                  ;; operand form in the dispatch set; `type-key` never wraps
                  ;; one.
                  (if key?
                    (NoScrutineeProbe)
                    (let
                      [expr-index : i64
                        (native-expr-type-param-index context params arg-node)]
                      (if (< expr-index 0)
                        (NoScrutineeProbe)
                        (ScrutineeProbe
                          (tlci_core.tlci-host-callback-name
                            operand-expr-type-kind-eq)
                          expr-index))))))))]
        [_ (NoScrutineeProbe)])]
    [_ (NoScrutineeProbe)]))

;; The operand index behind `(comptime.expr-type <param>)`, or -1.
(define (native-expr-type-param-index
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call head-id args)
      (match (embedded-stdlib-tlci-unwrap-expr context head-id)
        [(Var head-name)
          (if (and
            (or
              (string.eq
                (native-intern-str context head-name)
                "comptime.expr-type")
              (string.eq (native-intern-str context head-name) "expr-type"))
            (= (ast.ast-expr-list-len (& args)) 1))
            (native-var-param-index
              context
              params
              (ast.ast-expr-list-get (& args) 0 0))
            -1)]
        [_ -1])]
    [_ -1]))

(define (native-match-body
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (match (native-scrutinee-probe context params scrutinee)
            [(ScrutineeProbe probe-op operand-index)
              (native-match-arms
                context
                params
                probe-op
                operand-index
                (& arms)
                0)]
            [_ ""])])]
    [_ ""]))

;; One extracted `(cmp (comptime.expr-list-length p) lit)` condition: the
;; variadic-operand index, the comparison AstBinOp ordinal (Eq..Ge only), and
;; the canonical literal bound.
(defenum EmbeddedNativeLengthProbe
  (LengthProbe i64 i64 i64)
  (NoLengthProbe))

;: The variadic-operand index of a `(comptime.expr-list-length p)` call; -1 for
;: any other expression. Refs #5617.
(define (native-expr-list-length-param
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [node : i64])
  (:cold) : i64
  (match (embedded-stdlib-tlci-unwrap-expr context node)
    [(Call length-func length-args)
      (match (embedded-stdlib-tlci-unwrap-expr context length-func)
        [(Var length-head)
          (if (and
            (or
              (string.eq
                (native-intern-str context length-head)
                "comptime.expr-list-length")
              (string.eq
                (native-intern-str context length-head)
                "expr-list-length"))
            (= (ast.ast-expr-list-len (& length-args)) 1))
            (native-var-param-index
              context
              params
              (ast.ast-expr-list-get (& length-args) 0 0))
            -1)]
        [_ -1])]
    [_ -1]))

;; Extract `(cmp (comptime.expr-list-length p) lit)` with the length call on
;; the left and a canonical int literal on the right. Anything else is not a
;; length probe.
(define (native-length-probe
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [cond-node : i64])
  (:cold) : EmbeddedNativeLengthProbe
  (match (embedded-stdlib-tlci-unwrap-expr context cond-node)
    [(Binary op left-node right-node)
      (let
        [ordinal : i64 (native-binop-ordinal op)]
        [param : i64 (native-expr-list-length-param context params left-node)]
        (if (or (< ordinal 5) (> ordinal 10) (< param 0))
          (NoLengthProbe)
          (match (embedded-stdlib-tlci-unwrap-expr context right-node)
            [(Literal (Int value text))
              (if (or
                (= (string.string-length text) 0)
                (string.eq text (string.int->string value)))
                (LengthProbe param ordinal value)
                (NoLengthProbe))]
            [_ (NoLengthProbe)])))]
    [_ (NoLengthProbe)]))

;; Compile `(match (comptime.expr-list-length p) [<int> body] ... [n body])`:
;; the operand count is probed once into a fresh i64 temporary, each integer
;; arm compares against it, and a trailing binder or wildcard arm is the
;; default. A binder also binds the count as a compile-time data local so the
;; arm can rebuild it with `(comptime.expr-int n)`. Returns "" outside that
;; shape. Refs #5617.
(define (native-int-match-body
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (let
            [param : i64
              (native-expr-list-length-param context params scrutinee)]
            (if (< param 0)
              ""
              (let
                [name : String (native-temp-name!)]
                [arms-code : String
                  (native-int-match-arms context params (& arms) 0 (& name))]
                (if (string.eq arms-code "")
                  ""
                  (str_cat.str-cat
                    "  (let ["
                    (string.copy (& name))
                    " : i64 (comptime-host-expr-list-length host session "
                    (string.int->string param)
                    " 0 0)]\n"
                    "  (if (< "
                    name
                    " 0)\n  "
                    (string.int->string
                      tlci_core.tlci-host-callback-status-bad-request)
                    "\n"
                    arms-code
                    "))\n")))))])]
    [_ ""]))

;; Compile `(match <operand> [(comptime.Expr.Call callee args) body] ... [_ body])`:
;; the operand's expression shape is probed as data, and a matching arm binds
;; the callee expression and the argument list into session local slots, the
;; same two values the interpreted `comptime.Expr.Call` pattern binds. Returns
;; "" outside that shape. Refs #5602.
(define (native-value-match-body
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (match (embedded-stdlib-tlci-unwrap-expr context body-node)
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (let
            [param : i64 (native-var-param-index context params scrutinee)]
            (if (< param 0)
              ""
              (native-value-match-arms context params (& arms) 0 param)))])]
    [_ ""]))

;: The `comptime.Expr.<name>` variant a pattern names, or "" for anything else.
(define (native-expr-variant-name
  [context : (& context TlciNativeSourceContext)]
  [name-id : i64])
  (:cold) : String
  (let
    [name : String (native-intern-str context name-id)]
    (cond
      [(string.eq name "comptime.Expr.Call") "Call"]
      [(string.eq name "Expr.Call") "Call"]
      [(string.eq name "comptime.Expr.Int") "Int"]
      [(string.eq name "Expr.Int") "Int"]
      [(string.eq name "comptime.Expr.Var") "Var"]
      [(string.eq name "Expr.Var") "Var"]
      [(string.eq name "comptime.Expr.Begin") "Begin"]
      [(string.eq name "Expr.Begin") "Begin"]
      [else ""])))

;; One `(comptime.Expr.Int i)` arm: the operand's shape is probed as data, and
;; the matching arm reads the literal's value into a fresh i64 temporary bound
;; as a compile-time data local for the arm body. Refs #5602.
(define (native-int-value-arm-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [pat-args : (& pat-args ast.AstPatternList)]
  [body-node : i64]
  [param : i64]
  [rest : String])
  (:cold) : String
  (let
    [probe : String (native-temp-name!)]
    [value : String (native-temp-name!)]
    [saved : i64 (array-ref native-data-local-len 0)]
    [bound : bool
      (match (ast.ast-pattern-list-get pat-args 0 (ast.ast-pattern-fallback))
        [(Wildcard) true]
        [(Binding bind-id)
          (native-data-local-push!
            (native-intern-str context bind-id)
            (owned_view.compiler-owned-shared-view value))]
        [_ false])]
    [arm-code : String
      (if bound
        (native-body-code context params body-node)
        "")]
    (set! (array-ref native-data-local-len 0) saved)
    (if (or (string.eq arm-code "") (string.eq rest ""))
      ""
      (str_cat.str-cat
        "  (let ["
        (string.copy (& probe))
        " : i64 (comptime-host-operand-expr-int? host session "
        (string.int->string param)
        " 0 0)]\n"
        "  (if (< "
        (string.copy (& probe))
        " 0)\n  "
        (string.int->string tlci_core.tlci-host-callback-status-bad-request)
        "\n  (if (= "
        probe
        " 1)\n"
        "  (let ["
        value
        " : i64 (comptime-host-operand-expr-int-value host session "
        (string.int->string param)
        " 0 0)]\n"
        arm-code
        ")\n"
        rest
        ")))\n"))))

;; One `[(comptime.Expr.Var t) body]` arm: the operand's identifier shape is
;; probed as data, and the matching arm binds the identifier's spelling into a
;; session slot as a comptime String, so the body can append to it. Unlike the
;; `Expr.Int` arm this binds a *session* local rather than a generated i64
;; variable, because the payload is a String value the existing string-append
;; and expr-var op chains already consume. Refs #5700.
(define (native-var-value-arm-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [pat-args : (& pat-args ast.AstPatternList)]
  [body-node : i64]
  [param : i64]
  [rest : String])
  (:cold) : String
  (let
    [probe : String (native-temp-name!)]
    [saved : i64 (array-ref embedded-native-local-len 0)]
    [slot : i64
      (match (ast.ast-pattern-list-get pat-args 0 (ast.ast-pattern-fallback))
        [(Binding bind-id) (native-binder-push! context bind-id)]
        [(Wildcard) -2]
        [_ -1])]
    [arm-code : String
      (if (= slot -1)
        ""
        (native-body-code context params body-node))]
    (set! (array-ref embedded-native-local-len 0) saved)
    (if (or (string.eq arm-code "") (string.eq rest ""))
      ""
      (str_cat.str-cat
        "  (let ["
        (string.copy (& probe))
        " : i64 (comptime-host-operand-expr-var? host session "
        (string.int->string param)
        " 0 0)]
"
        "  (if (< "
        (string.copy (& probe))
        " 0)
  "
        (string.int->string tlci_core.tlci-host-callback-status-bad-request)
        "
  (if (= "
        probe
        " 1)
"
        (if (>= slot 0)
          (str_cat.str-cat
            "  (let [s"
            (string.int->string slot)
            " : i64
"
            (native-arm-block-with-final
              (native-single-op-ops
                (tlci_core.tlci-host-callback-name operand-expr-var-name)
                (string.int->string param)
                "0"
                "0")
              1
              1
              (native-local-set-final slot))
            "] (if (not (= s"
            (string.int->string slot)
            " 0)) s"
            (string.int->string slot)
            "
")
          "")
        arm-code
        (if (>= slot 0)
          (native-closing-parens 2)
          "")
        "
"
        rest
        ")))
"))))

(define (native-value-match-arms
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [param : i64])
  (:cold) : String
  (if (>= index arms.len)
    "  0
"
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Variant name-id args-box)
            (native-value-match-variant-arm
              context
              params
              arms
              index
              param
              (native-expr-variant-name context name-id)
              args-box
              body-node)]
          [(Wildcard) (native-body-code context params body-node)]
          [_ ""])])))

;; One variant-pattern arm of an operand value match. Split out of
;; `native-value-match-arms` so the three destructuring shapes form a
;; flat guard ladder rather than a nested if chain.
(define (native-value-match-variant-arm
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [param : i64]
  [variant : String]
  [pat-args : (& pat-args ast.AstPatternList)]
  [body-node : i64])
  (:cold) : String
  (cond
    [(and (string.eq variant "Var") (= pat-args.len 1))
      (native-var-value-arm-code
        context
        params
        pat-args
        body-node
        param
        (native-value-match-arms context params arms (+ index 1) param))]
    [(and (string.eq variant "Int") (= pat-args.len 1))
      (native-int-value-arm-code
        context
        params
        pat-args
        body-node
        param
        (native-value-match-arms context params arms (+ index 1) param))]
    [(and (string.eq variant "Call") (= pat-args.len 2))
      (native-call-value-arm-code
        context
        params
        arms
        index
        param
        pat-args
        body-node)]
    [else ""]))

;; The `(comptime.Expr.Call callee args)` arm: probe the operand's shape, bind
;; both payloads into session slots, then chain the remaining arms.
(define (native-call-value-arm-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [param : i64]
  [pat-args : (& pat-args ast.AstPatternList)]
  [body-node : i64])
  (:cold) : String
  (let
    [name : String (native-temp-name!)]
    [saved : i64 (array-ref embedded-native-local-len 0)]
    [bind-code : String
      (embedded-native-value-match-bind context pat-args 0 param)]
    [arm-code : String
      (if (string.eq bind-code "$tlci-unsupported")
        ""
        (native-body-code context params body-node))]
    [bound : i64 (native-pattern-binder-count pat-args 0)]
    (set! (array-ref embedded-native-local-len 0) saved)
    (let
      [rest : String
        (native-value-match-arms context params arms (+ index 1) param)]
      (if (or (string.eq arm-code "") (string.eq rest ""))
        ""
        (str_cat.str-cat
          "  (let ["
          (string.copy (& name))
          " : i64 (comptime-host-operand-expr-call? host session "
          (string.int->string param)
          " 0 0)]
"
          "  (if (< "
          (string.copy (& name))
          " 0)
  "
          (string.int->string tlci_core.tlci-host-callback-status-bad-request)
          "
  (if (= "
          name
          " 1)
"
          bind-code
          arm-code
          (native-closing-parens (* 2 bound))
          "
"
          rest
          ")))
")))))

(define (native-pattern-binder-count
  [pat-args : (& pat-args ast.AstPatternList)]
  [index : i64])
  (:cold) : i64
  (if (>= index pat-args.len)
    0
    (+
      (match (ast.ast-pattern-list-get
        pat-args
        index
        (ast.ast-pattern-fallback))
        [(Binding _) 1]
        [_ 0])
      (native-pattern-binder-count pat-args (+ index 1)))))

;; Emit the `(let [sN : i64 <accessor>] (if (not (= sN 0)) sN` opens that bind
;; one arm's payload patterns to session local slots: a binder takes the value,
;; a wildcard consumes nothing. Returns `$tlci-unsupported` on any unsupported
;; piece.
(define (embedded-native-value-match-bind
  [context : (& context TlciNativeSourceContext)]
  [pat-args : (& pat-args ast.AstPatternList)]
  [index : i64]
  [param : i64])
  (:cold) : String
  (if (>= index pat-args.len)
    ""
    (let
      [op : String
        (if (= index 0)
          (tlci_core.tlci-host-callback-name operand-expr-call-callee)
          (tlci_core.tlci-host-callback-name operand-expr-call-args))]
      [head : String
        (match (ast.ast-pattern-list-get
          pat-args
          index
          (ast.ast-pattern-fallback))
          [(Wildcard) ""]
          [(Binding bind-id)
            (let
              [slot : i64 (native-binder-push! context bind-id)]
              (if (< slot 0)
                "$tlci-unsupported"
                (str_cat.str-cat
                  "  (let [s"
                  (string.int->string slot)
                  " : i64\n"
                  (native-arm-block-with-final
                    (native-single-op-ops op (string.int->string param) "0" "0")
                    1
                    1
                    (native-local-set-final slot))
                  "] (if (not (= s"
                  (string.int->string slot)
                  " 0)) s"
                  (string.int->string slot)
                  "\n")))]
          [_ "$tlci-unsupported"])]
      (if (string.eq head "$tlci-unsupported")
        "$tlci-unsupported"
        (let
          [rest : String
            (embedded-native-value-match-bind
              context
              pat-args
              (+ index 1)
              param)]
          (if (string.eq rest "$tlci-unsupported")
            "$tlci-unsupported"
            (str_cat.str-cat head rest)))))))

(define (native-int-match-arms
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [arms : (& arms ast.AstMatchArmList)]
  [index : i64]
  [name : (& name str)])
  (:cold) : String
  (if (>= index arms.len)
    "  0\n"
    (match (& (array-ref arms.slots index))
      [(Arm pattern body-node)
        (match pattern
          [(Literal (Int value text))
            (if (and
              (> (string.string-length text) 0)
              (not (string.eq text (string.int->string value))))
              ""
              (let
                [arm-code : String (native-body-code context params body-node)]
                [rest : String
                  (native-int-match-arms context params arms (+ index 1) name)]
                (if (or (string.eq arm-code "") (string.eq rest ""))
                  ""
                  (str_cat.str-cat
                    "  (if (= "
                    (string.copy name)
                    " "
                    (string.int->string value)
                    ")\n"
                    arm-code
                    rest
                    ")\n"))))]
          [(Wildcard) (native-body-code context params body-node)]
          [(or (Binding binder) (Var binder (No)))
            (native-int-match-default context params body-node binder name)]
          [_ ""])])))

;; The default arm of a computed integer match: the binder names the probed
;; count for the arm body, and the binding is dropped again afterwards.
(define (native-int-match-default
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64]
  [binder : i64]
  [name : (& name str)])
  (:cold) : String
  (let
    [saved : i64 (array-ref native-data-local-len 0)]
    [bound : bool
      (native-data-local-push!
        (native-intern-str context binder)
        (string.copy name))]
    [code : String
      (if bound
        (native-body-code context params body-node)
        "")]
    (set! (array-ref native-data-local-len 0) saved)
    code))

;; Compile a linear op-chain body (template, fold, or plain builder) into a
;; complete arm block; returns "" when the body is outside the supported
;; subset or would overflow the per-entry op budget (a dropped op can never
;; be emitted silently).
(define (native-linear-body-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (let
    [ops : (__tl_dyn-array String) (__tl_make-array String native-ops-cap)]
    [ops-count : (__tl_dyn-array i64) (__tl_make-array 0)]
    [opened : i64
      (native-body-ops context params body-node (&mut ops) (&mut ops-count))]
    (if (or (< opened 0) (>= (array-ref ops-count 0) native-ops-cap))
      ""
      (native-arm-block ops (array-ref ops-count 0) opened))))

;; Unified native body compiler: a type-kind match, a computed list-length
;; if, or a linear template/fold/plain body. Returns "" when the body stays
;; an interpreted-fallback shell.
;; Last-resort reason: when every body compiler declines and none of them
;; recorded why, name the body's own shape so the report says something more
;; useful than "unreported". The body-level compilers (let/match/if) each have
;; several give-up points; this catches all of them at one place. Refs #5596.
(define (native-body-code
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (let
    [blockers-before : i64 native-full-blocker-events]
    [text : String (native-body-code-inner context params body-node)]
    (native-full-walked-note!
      (str_cat.str-cat
        "body-shape:"
        (native-expr-kind-name
          (embedded-stdlib-tlci-unwrap-expr context body-node))))
    (when
      (and
        (= (string.string-length text) 0)
        (native-fallback-unreported-since? blockers-before))
      (native-fallback-reason-note!
        (str_cat.str-cat
          "body-shape:"
          (native-expr-kind-name
            (embedded-stdlib-tlci-unwrap-expr context body-node)))))
    text))

(define (native-body-code-inner
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : String
  (let
    [let-blockers-before : i64 native-full-blocker-events]
    [let-text : String (native-let-body-code context params body-node)]
    (if (not (string.eq let-text ""))
      let-text
      (if (and
        embedded-native-full-blocker-diagnostic-active
        (> native-full-blocker-events let-blockers-before))
        "  0\n"
        (let
          [match-blockers-before : i64 native-full-blocker-events]
          [match-text : String (native-match-body context params body-node)]
          (if (not (string.eq match-text ""))
            match-text
            (if (and
              embedded-native-full-blocker-diagnostic-active
              (> native-full-blocker-events match-blockers-before))
              "  0\n"
              (let
                [int-match-blockers-before : i64 native-full-blocker-events]
                [int-match-text : String
                  (native-int-match-body context params body-node)]
                (if (not (string.eq int-match-text ""))
                  int-match-text
                  (if (and
                    embedded-native-full-blocker-diagnostic-active
                    (> native-full-blocker-events int-match-blockers-before))
                    "  0\n"
                    (let
                      [value-match-blockers-before : i64
                        native-full-blocker-events]
                      [value-match-text : String
                        (native-value-match-body context params body-node)]
                      (if (not (string.eq value-match-text ""))
                        value-match-text
                        (if (and
                          embedded-native-full-blocker-diagnostic-active
                          (>
                            native-full-blocker-events
                            value-match-blockers-before))
                          "  0\n"
                          (let
                            [data-if-blockers-before : i64
                              native-full-blocker-events]
                            [data-if-text : String
                              (native-data-if-body context params body-node)]
                            (if (not (string.eq data-if-text ""))
                              data-if-text
                              (if (and
                                embedded-native-full-blocker-diagnostic-active
                                (>
                                  native-full-blocker-events
                                  data-if-blockers-before))
                                "  0\n"
                                (let
                                  [linear-blockers-before : i64
                                    native-full-blocker-events]
                                  [linear-text : String
                                    (native-linear-body-code
                                      context
                                      params
                                      body-node)]
                                  (if (not (string.eq linear-text ""))
                                    linear-text
                                    (if (and
                                      embedded-native-full-blocker-diagnostic-active
                                      (>
                                        native-full-blocker-events
                                        linear-blockers-before))
                                      "  0\n"
                                      ;; Computed string matches and string-eq
                                      ;; ifs at body level (the module-generator
                                      ;; dispatch shapes) share the commit final
                                      ;; with template bodies. Refs #5603.
                                      (native-computed-expr-code
                                        context
                                        params
                                        body-node
                                        "  (comptime-host-commit-result host session 0 0 0)\n"))))))))))))))))))))

(define (native-full-report-append!
  [identity : (& identity str)]
  [status : String]
  [capability : String])
  (:cold) : unit
  (set!
    (array-ref embedded-stdlib-tlci-native-report-full-reasons 0)
    (str_cat.str-cat
      (string.copy
        (& (array-ref embedded-stdlib-tlci-native-report-full-reasons 0)))
      (string.copy identity)
      "\t"
      status
      "\t"
      capability
      "\n")))

;; Revisit the shell, then union in the emitting pass's scalar reason. The union
;; makes the full report a strict superset of the stable default even if a
;; recovery placeholder takes a slightly different diagnostic-only branch.
(define (native-full-blocker-diagnose!
  [context : (& context TlciNativeSourceContext)]
  [params : (& params ast.AstMacroParamList)]
  [body-node : i64])
  (:cold) : unit
  (let
    [first-reason : String
      (string.copy (& (array-ref native-fallback-reason 0)))]
    (native-locals-reset!)
    (native-full-blocker-reset!)
    (set! embedded-native-full-blocker-diagnostic-active true)
    (let
      [_ignored : String (native-body-code context params body-node)]
      (when
        (> (string.string-length first-reason) 0)
        (native-fallback-reason-note! first-reason))
      (set! embedded-native-full-blocker-diagnostic-active false))))

(define (native-full-blocker-render! [identity : String])
  (:cold) : unit
  (if (= native-full-blocker-len 0)
    (native-full-report-append! (& identity) "blocked" "unreported")
    (for [blocker-index (iterator.range 0 native-full-blocker-len)]
      (native-full-report-append!
        (& identity)
        "blocked"
        (string.copy (& (array-ref native-full-blockers blocker-index))))))
  (when
    native-full-blocker-overflow
    (native-full-report-append!
      (& identity)
      "blocked"
      "diagnostic-capacity-exceeded"))
  (for [walked-index (iterator.range 0 native-full-walked-len)]
    (let
      [capability : String
        (string.copy (& (array-ref native-full-walked walked-index)))]
      (when
        (not
          (native-full-string-set-contains?
            (& native-full-blockers)
            native-full-blocker-len
            capability))
        (native-full-report-append! (& identity) "walked" capability))))
  (when
    native-full-walked-overflow
    (native-full-report-append!
      identity
      "walked"
      "diagnostic-capacity-exceeded")))

;; The extern text of every host callback the generated entries may call, one
;; declaration per `tlci_core.tlci-host-callback-table` row, assembled once at
;; compile time.
(defmacro (native-host-extern-text [rows : Expr ...]) : String
  (let
    [prefix-length : i64
      (string.string-length "compiler-comptime-host-callback-")]
    [count : i64 (expr-list-length rows)]
    [index : i64 0]
    [text : String ""]
    (while (< index count)
      (match (expr-list-nth rows index)
        [(comptime.Expr.Var row)
          (let
            [name : String
              (comptime.string-slice
                row
                prefix-length
                (- (string.string-length row) prefix-length))]
            (set!
              text
              (comptime.string-append
                text
                (comptime.string-append
                  (comptime.string-append "(extern comptime-host-" name)
                  (comptime.string-append
                    (comptime.string-append
                      " (:symbol \"_tl_comptime_host_"
                      name)
                    "\") : (CFunc non-null (-> i64 i64 i64 i64 i64 i64)))\n")))))]
        [_ (comptime-error "native-host-extern-text: rows must be bare names")])
      (set! index (+ index 1)))
    (comptime.expr-string text)))

(define (embedded-native-host-externs)
  (:cold) : String
  (tlci_core.tlci-host-callback-table native-host-extern-text))

;; Full source for the native package: the host extern plus one entry function
;; per identity in catalog order. Append fragments without copying completed
;; entries; their temporary strings share the capture scratch lifetime.
(define (embedded-native-source
  [context : (& context TlciNativeSourceContext)]
  [names : (& names (__tl_dyn-array String))]
  [captures : (& captures TlciNativeMacroCaptures)])
  (:cold) : String
  (let
    [out : source_buf.ByteBufBuilder (source_buf.byte-buf-builder-new)]
    [count : i64 (array-length names)]
    [native-count : i64 0]
    [partial-count : i64 0]
    [interpreted-arms : i64 0]
    [_reasons-reset : unit
      (set! (array-ref embedded-stdlib-tlci-native-report-reasons 0) "")]
    [_full-reasons-reset : unit
      (set! (array-ref embedded-stdlib-tlci-native-report-full-reasons 0) "")]
    (source_buf.byte-buf-builder-append-string
      (&mut out)
      "(module tlci-entries)\n")
    (source_buf.byte-buf-builder-append-string
      (&mut out)
      (embedded-native-host-externs))
    (for [index (iterator.range 0 count)]
      (let
        [slot : i64
          (tlci-native-macro-capture-slot captures (& (array-ref names index)))]
        [body-text : String
          (if (>= slot 0)
            (begin
              (native-locals-reset!)
              (set! (array-ref native-fallback-reason 0) "")
              (native-body-code
                context
                (& (__tl-project-field (array-ref captures.slots slot) params))
                (__tl-project-field (array-ref captures.slots slot) body)))
            "")]
        (source_buf.byte-buf-builder-append-string
          (&mut out)
          (str_cat.str-cat
            "(define (macro-entry-"
            (string.int->string index)
            " [image-ctx : i64] [host : i64] [session : i64]"
            " [operands : i64] [count : i64] [result : i64])\n"
            "  (:export-symbol \"tlci_macro_entry_"
            (string.int->string index)
            "\") : i64\n"))
        (if (string.eq body-text "")
          (begin
            (set!
              (array-ref embedded-stdlib-tlci-native-report-reasons 0)
              (str_cat.str-cat
                (string.copy
                  (& (array-ref embedded-stdlib-tlci-native-report-reasons 0)))
                (string.copy (& (array-ref names index)))
                "\t"
                (if (=
                  (string.string-length
                    (& (array-ref native-fallback-reason 0)))
                  0)
                  "unreported"
                  (string.copy (& (array-ref native-fallback-reason 0))))
                "\n"))
            (when
              embedded-native-full-blocker-report-enabled
              (if (>= slot 0)
                (native-full-blocker-diagnose!
                  context
                  (&
                    (__tl-project-field (array-ref captures.slots slot) params))
                  (__tl-project-field (array-ref captures.slots slot) body))
                (native-full-blocker-reset!))
              (native-full-blocker-render!
                (string.copy (& (array-ref names index)))))
            (source_buf.byte-buf-builder-append-string
              (&mut out)
              (str_cat.str-cat
                "  (if (= count -"
                (string.int->string (+ index 2))
                ") 1 0))\n")))
          (let
            [arm-sites : i64
              (embedded-native-count-occurrences
                body-text
                (string.copy (& native-interpreted-arm-marker)))]
            (+= native-count 1)
            (+= interpreted-arms arm-sites)
            (when (> arm-sites 0) (+= partial-count 1))
            (source_buf.byte-buf-builder-append-string
              (&mut out)
              (native-fuel-guard-open "q99"))
            (source_buf.byte-buf-builder-append-string (&mut out) body-text)
            (source_buf.byte-buf-builder-append-string (&mut out) ")))\n")))))
    (set! (array-ref embedded-stdlib-tlci-native-report-count 0) native-count)
    (set!
      (array-ref embedded-stdlib-tlci-native-report-partial-count 0)
      partial-count)
    (set!
      (array-ref embedded-stdlib-tlci-native-report-interpreted-arms 0)
      interpreted-arms)
    (source_buf.byte-buf-builder-finish-string (& out))))

(define (embedded-native-entry-offsets
  [assembly : (& compiler_tlci_native_image.CompilerTlciNativeAssembly)]
  [layout : (& compiler_tlci_native_image.CompilerTlciNativeLayout)]
  [count : i64])
  (:cold) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    [ok : bool true]
    (while (and ok (< index count))
      (let
        [offset : i64
          (compiler_tlci_native_image.compiler-tlci-native-entry-offset
            assembly
            layout
            (& (str_cat.str-cat "tlci_macro_entry_" (string.int->string index))))]
        (if (< offset 0)
          (set! ok false)
          (begin
            (set! (array-ref out index) offset)
            (+= index 1)))))
    (if ok
      out
      (__tl_make-array i64 0))))

;; Compile the generated transformer program and assemble the native package
;; image. Identities without captured sources become interpreted-fallback
;; shells, so a caller with no captures gets a pure registration image.
(define (embedded-native-emit-package
  [context : (& context TlciNativeSourceContext)]
  [metadata-text : String]
  [build-hash : String]
  [windows-target : bool]
  [rodata : (__tl_dyn-array u8)]
  [names : (__tl_dyn-array String)]
  [captures : (& captures TlciNativeMacroCaptures)])
  (:cold) : ResultProducerBytes
  (let
    [source : String (embedded-native-source context (& names) captures)]
    (embedded-native-emit-package-source
      metadata-text
      build-hash
      windows-target
      rodata
      names
      source)))

;; Opt 1 propagates constants and drops temporary copies in the generated
;; host calls, reducing the bytes expanded and hashed on the native route.
(define (native-lower-source
  [source : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : compiler_lower.ResultCompilerLower
  (let
    [request
      (compiler_lower.compiler-lower-request
        (compiler_backend.compiler-backend-lower-mode-for-target
          target
          (Scalar)))]
    (set! request.in-session true)
    ;; The core macro prelude is sufficient. The executable prelude supplies
    ;; runtime source that would otherwise be compiled into the image.
    (match (compiler_lower.lower-compiler-source-with-request
      "<source>"
      source
      (& request))
      [(Ok program spans lower-state)
        (compiler_lower.compiler-lower-arena-state-release-scratch!
          (& (compiler_lower.compiler-lower-state-arenas lower-state)))
        (match (compiler_optimize.optimize-program-with-spans-and-level
          (& program)
          spans
          1)
          [(Program optimized optimized-spans)
            (compiler_lower.compiler-lower-arena-state-release-ir!
              (& (compiler_lower.compiler-lower-state-arenas lower-state)))
            (Ok optimized optimized-spans lower-state)])]
      [(Err diag) (Err diag)])))

;; Additive lowering and final-dialect emission share the caller's compiler
;; session. No process startup or runtime is emitted for a transformer image.
(define (embedded-native-compile-source
  [source : String]
  [windows-target : bool])
  (:cold) : compiler_tlci_native_image.ResultCompilerTlciNativeAssembly
  (let
    [target : be_state.CompilerBackendTarget
      (if windows-target
        (Windows)
        (Linux))]
    (match (native-lower-source source target)
      [(ResultCompilerLower.Err diag)
        (Err
          (str_cat.str-cat
            "generated source rejected: "
            (compiler_diagnostic.compiler-diagnostic-render (deref diag))))]
      [(ResultCompilerLower.Ok program spans _lower-state)
        (let
          [backend-state
            (be_state.compiler-backend-state-new
              (ci.intern-compat-state-capture-active))]
          [emitted
            (compiler_backend.compiler-backend-emit-program-target-with-mode-final-buffer-with-type-segment-bases-and-crt-and-profile-state-backend-state
              backend-state
              (ast.ast-node-pool-reader-type-segment-bases)
              program
              target
              (Scalar)
              spans
              false
              false
              (profile_state.compiler-profile-state-new))]
          (compiler_backend.compiler-backend-state-release-final-arenas!
            backend-state)
          (match emitted
            [(Err diag)
              (Err
                (str_cat.str-cat
                  "assembly emission failed: "
                  (compiler_diagnostic.compiler-diagnostic-render (deref diag))))]
            [(Ok text)
              (let
                [source (text_buf.render text)]
                (compiler_tlci_native_image.compiler-tlci-native-assemble
                  (& source)
                  windows-target))]))])))

;; The source string is the complete transformer input. Callers may capture it
;; while source AST pools are live and compile it after those pools are retired.
(define (embedded-native-emit-package-source
  [metadata-text : String]
  [build-hash : String]
  [windows-target : bool]
  [rodata : (__tl_dyn-array u8)]
  [names : (__tl_dyn-array String)]
  [source : String])
  (:cold) : ResultProducerBytes
  (let
    [assembly (try (embedded-native-compile-source source windows-target))]
    [layout
      (try
        (compiler_tlci_native_image.compiler-tlci-native-layout-image
          (&mut assembly.image)
          (&mut assembly.values)))]
    [count (array-length names)]
    [entry-offsets
      (embedded-native-entry-offsets (& assembly) (& layout) count)]
    (unless
      (= (array-length entry-offsets) count)
      (return (Err "entry count does not match catalog")))
    (let
      [imports
        (try
          (compiler_tlci_native_image.compiler-tlci-native-emit-imports
            (& layout)))]
      (Ok
        (try
          (compiler_tlci_native_image.compiler-tlci-native-package
            metadata-text
            build-hash
            (if windows-target
              tlci_core.tlci-host-platform-x86-64-windows
              tlci_core.tlci-host-platform-x86-64-linux)
            rodata
            layout.bytes
            imports
            layout.fixup-offsets
            layout.fixup-count
            names
            entry-offsets
            count))))))