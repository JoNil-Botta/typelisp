;; compiler_diagnostic.tl - Shared selfhost compiler diagnostic payloads.
(import user_config_core as user_config)
(import cli_event_core as events)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.arena)
(import token)
(import compiler_ast_types as ast)
(import stdlib.string)
(import stdlib.text_buf)
(import compiler_owned_view as owned_view)
(import source_text_core as source_text)

(defmacro (compiler-diagnostic-place-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defenum CompilerDiagnosticLevel
  (CompilerDiagnosticError)
  (CompilerDiagnosticWarning)
  (CompilerDiagnosticNote))

(defenum CompilerDiagnosticMaybeString
  (CompilerDiagnosticNoString)
  (CompilerDiagnosticSomeString String))

(defstruct CompilerDiagnosticSpan
  (path String)
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64))

(defstruct CompilerDiagnosticLabel
  (span CompilerDiagnosticSpan)
  (label CompilerDiagnosticMaybeString)
  (macro-name CompilerDiagnosticMaybeString))

(defstruct CompilerDiagnosticLabelList
  (slots (__tl_dyn-array CompilerDiagnosticLabel))
  (len i64))

(defstruct CompilerDiagnosticNoteList
  (slots (__tl_dyn-array String))
  (len i64))

(defenum CompilerDiagnosticApplicability
  (CompilerDiagnosticMachineApplicable)
  (CompilerDiagnosticMaybeIncorrect)
  (CompilerDiagnosticHasPlaceholders)
  (CompilerDiagnosticUnspecified))

(defstruct CompilerDiagnosticTextEdit
  ;; An empty path inherits the diagnostic's primary path. Source positions are
  ;; 1-based UTF-8 byte line/columns, matching lexer and LSP coordinates.
  (span CompilerDiagnosticSpan)
  (replacement String))

(defstruct CompilerDiagnosticTextEditSeq
  (slots (__tl_dyn-array CompilerDiagnosticTextEdit))
  (len i64))

(defstruct CompilerDiagnosticFix
  (title String)
  (applicability CompilerDiagnosticApplicability)
  (edits CompilerDiagnosticTextEditSeq))

(defstruct CompilerDiagnosticFixSeq
  (slots (__tl_dyn-array CompilerDiagnosticFix))
  (len i64))

(defstruct CompilerDiagnostic
  (message String)
  (level CompilerDiagnosticLevel)
  (code CompilerDiagnosticMaybeString)
  (category CompilerDiagnosticMaybeString)
  (primary CompilerDiagnosticSpan)
  (help CompilerDiagnosticMaybeString)
  (secondary CompilerDiagnosticLabelList)
  (notes CompilerDiagnosticNoteList)
  (fixes CompilerDiagnosticFixSeq))

(define (compiler-diagnostic-box-shared-view [value : (Box CompilerDiagnostic)]) : CompilerDiagnostic
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr CompilerDiagnostic))))))

(defstruct CompilerDiagnosticList
  (slots (__tl_dyn-array CompilerDiagnostic))
  (len i64))

;; Successful compiler work may discover diagnostics that do not invalidate
;; its artifact. Keep those values separate from fatal result payloads and tag
;; their producing phase so transport tests and later policy layers never have
;; to infer provenance from message text.
(defenum CompilerAdvisoryPhase
  (Semantic)
  (Lowering)
  (Optimization)
  (RegisterAllocation)
  (Backend))

(defstruct CompilerAdvisory
  (phase CompilerAdvisoryPhase)
  (diagnostic CompilerDiagnostic))

(defstruct CompilerAdvisoryList
  (slots (__tl_dyn-array CompilerAdvisory))
  (len i64))

;; The stable cell lives with its compiler job. Advisory payloads live in a
;; separate, lazily created arena: producers may append while frontend/lower
;; scratch arenas are current, and a job reset can release every retained
;; string/span in one operation without growing the driver's lifetime arena.
(defstruct CompilerAdvisorySinkData
  (payload-arena i64)
  (advisories CompilerAdvisoryList)
  (generation i64))

(defstruct CompilerAdvisorySink
  (address i64))

(define (compiler-advisory-list-with-capacity [capacity : i64]) : CompilerAdvisoryList
  (CompilerAdvisoryList (__tl_make-array CompilerAdvisory capacity) 0))

(define (compiler-advisory-list-empty) : CompilerAdvisoryList
  (compiler-advisory-list-with-capacity 0))

(define (compiler-advisory-list-count
  [advisories : (& advisories CompilerAdvisoryList)]) : i64
  advisories.len)

(define (compiler-advisory-list-get
  [advisories : (& advisories CompilerAdvisoryList)]
  [index : i64]) : CompilerAdvisory
  (compiler-advisory-copy-ref (& (array-ref advisories.slots index))))

(define (compiler-advisory-phase [advisory : (& advisory CompilerAdvisory)]) : CompilerAdvisoryPhase
  (match advisory.phase
    [(Semantic) (Semantic)]
    [(Lowering) (Lowering)]
    [(Optimization) (Optimization)]
    [(RegisterAllocation) (RegisterAllocation)]
    [(Backend) (Backend)]))

(define (compiler-advisory-diagnostic
  [advisory : (& advisory CompilerAdvisory)]) : CompilerDiagnostic
  (compiler-diagnostic-copy-ref (& advisory.diagnostic)))

(define (compiler-advisory-copy-ref [advisory : (& advisory CompilerAdvisory)]) : CompilerAdvisory
  (CompilerAdvisory
    (compiler-advisory-phase advisory)
    (compiler-diagnostic-copy-ref (& advisory.diagnostic))))

(define (compiler-advisory-sink-new) : CompilerAdvisorySink
  (let
    [cell : (__tl_dyn-array CompilerAdvisorySinkData)
      (__tl_make-array CompilerAdvisorySinkData 1)]
    (set!
      (array-ref cell 0)
      (CompilerAdvisorySinkData 0 (compiler-advisory-list-empty) 0))
    (CompilerAdvisorySink
      (cast
        (unsafe
          (ptr->int
            (ptr-cast (__tl_array-data cell) : (Ptr CompilerAdvisorySinkData))))
        : i64))))

(define (compiler-advisory-sink-view [sink : CompilerAdvisorySink]) : (Ptr
    CompilerAdvisorySinkData)
  (unsafe
    (int->ptr (cast sink.address : u64) : (Ptr CompilerAdvisorySinkData))))

(define (compiler-advisory-sink-data-set!
  [sink : CompilerAdvisorySink]
  [data : CompilerAdvisorySinkData]) : unit
  (unsafe
    (ptr-write!
      (int->ptr (cast sink.address : u64) : (MutPtr CompilerAdvisorySinkData))
      data)))

(define (compiler-advisory-sink-snapshot [sink : CompilerAdvisorySink]) : CompilerAdvisoryList
  (unsafe
    (deref (compiler-advisory-sink-view sink)).advisories))

(define (compiler-advisory-sink-reset! [sink : CompilerAdvisorySink]) : unit
  (let
    [data : (Ptr CompilerAdvisorySinkData) (compiler-advisory-sink-view sink)]
    (unsafe
      (if (= (deref data).payload-arena 0)
        unit
        (arena.tl_arena_destroy (deref data).payload-arena))
      (compiler-advisory-sink-data-set!
        sink
        (CompilerAdvisorySinkData
          0
          (compiler-advisory-list-empty)
          (+ (deref data).generation 1))))))

(define (compiler-diagnostic-list-box-shared-view
  [value : (Box CompilerDiagnosticList)]) : CompilerDiagnosticList
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr CompilerDiagnosticList))))))

(define (compiler-diagnostic-list-with-capacity [capacity : i64]) : CompilerDiagnosticList
  (CompilerDiagnosticList (__tl_make-array CompilerDiagnostic capacity) 0))

(define (compiler-diagnostic-list-empty) : CompilerDiagnosticList
  (compiler-diagnostic-list-with-capacity 0))

(define (compiler-diagnostic-list-single [diag : CompilerDiagnostic]) : CompilerDiagnosticList
  (let
    [diagnostics : CompilerDiagnosticList
      (compiler-diagnostic-list-with-capacity 1)]
    (set! (array-ref diagnostics.slots 0) diag)
    (set! diagnostics.len 1)
    diagnostics))

(define (compiler-diagnostic-list-box-single [diag : (Box CompilerDiagnostic)]) : (Box
    CompilerDiagnosticList)
  (box (compiler-diagnostic-list-single (deref diag))))

(define (compiler-diagnostic-list-count
  [diagnostics : (& diagnostics CompilerDiagnosticList)]) : i64
  diagnostics.len)

(define (compiler-diagnostic-list-get
  [diagnostics : (& diagnostics CompilerDiagnosticList)]
  [index : i64]) : CompilerDiagnostic
  (owned_view.compiler-owned-element-view diagnostics.slots index))

(define (compiler-diagnostic-list-ref
  [diagnostics : (& diagnostics CompilerDiagnosticList)]
  [index : i64]) : (& diagnostics CompilerDiagnostic)
  (& (array-ref diagnostics.slots index)))

(define (compiler-diagnostic-list-copy-range!
  [dst : (&mut dst (__tl_dyn-array CompilerDiagnostic))]
  [src : (& src (__tl_dyn-array CompilerDiagnostic))]
  [count : i64]) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (compiler-diagnostic-list-grow!
  [diagnostics : (&mut diagnostics CompilerDiagnosticList)]) : unit
  (let
    [count : i64 diagnostics.len]
    [old-capacity : i64 (array-length diagnostics.slots)]
    [new-capacity : i64
      (if (< old-capacity 1)
        4
        (* old-capacity 2))]
    [new-slots : (__tl_dyn-array CompilerDiagnostic)
      (__tl_make-array CompilerDiagnostic new-capacity)]
    (compiler-diagnostic-list-copy-range!
      (&mut new-slots)
      (& diagnostics.slots)
      count)
    (set! diagnostics.slots new-slots)))

(define (compiler-diagnostic-list-push!
  [diagnostics : (&mut diagnostics CompilerDiagnosticList)]
  [diag : CompilerDiagnostic]) : unit
  (if (< diagnostics.len (array-length diagnostics.slots))
    unit
    (compiler-diagnostic-list-grow! diagnostics))
  (let
    [index : i64 diagnostics.len]
    (set! (array-ref diagnostics.slots index) diag)
    (set! diagnostics.len (+ index 1))))

(define (compiler-diagnostic-list-insert!
  [diagnostics : (&mut diagnostics CompilerDiagnosticList)]
  [index : i64]
  [diag : CompilerDiagnostic]) : unit
  (let
    [count : i64 diagnostics.len]
    (if (< count (array-length diagnostics.slots))
      unit
      (compiler-diagnostic-list-grow! diagnostics))
    (let
      [cursor : i64 count]
      ;; Each slot's handle moves one place up; the vacated slot is
      ;; overwritten by the insertion.
      (while (> cursor index)
        (set!
          (array-ref diagnostics.slots cursor)
          (owned_view.compiler-owned-element-view
            diagnostics.slots
            (- cursor 1)))
        (-= cursor 1))
      (set! (array-ref diagnostics.slots index) diag)
      (set! diagnostics.len (+ count 1)))))

(define (compiler-diagnostic-list-first
  [diagnostics : (& diagnostics CompilerDiagnosticList)]) : CompilerDiagnostic
  (if (> diagnostics.len 0)
    (compiler-diagnostic-copy-ref (& (array-ref diagnostics.slots 0)))
    (compiler-diagnostic-at-start "" "compiler: internal empty diagnostic list")))

(define (compiler-diagnostic-span-path [span : (& span CompilerDiagnosticSpan)]) : String
  (string.copy (& span.path)))

(define (compiler-diagnostic-span-start-line
  [span : (& span CompilerDiagnosticSpan)]) : i64
  span.start-line)

(define (compiler-diagnostic-span-start-col
  [span : (& span CompilerDiagnosticSpan)]) : i64
  span.start-col)

(define (compiler-diagnostic-span-end-line
  [span : (& span CompilerDiagnosticSpan)]) : i64
  span.end-line)

(define (compiler-diagnostic-span-end-col
  [span : (& span CompilerDiagnosticSpan)]) : i64
  span.end-col)

(define (compiler-diagnostic-path [diag : (& diag CompilerDiagnostic)]) : String
  (compiler-diagnostic-span-path (& diag.primary)))

(define (compiler-diagnostic-line [diag : (& diag CompilerDiagnostic)]) : i64
  (compiler-diagnostic-span-start-line (& diag.primary)))

(define (compiler-diagnostic-col [diag : (& diag CompilerDiagnostic)]) : i64
  (compiler-diagnostic-span-start-col (& diag.primary)))

(define (compiler-diagnostic-message [diag : (& diag CompilerDiagnostic)]) : String
  (string.copy (& diag.message)))

(define (compiler-diagnostic-message-ref [diag : (& diag CompilerDiagnostic)]) : (&
    diag
    str)
  (& diag.message))

(define (compiler-diagnostic-end-line [diag : (& diag CompilerDiagnostic)]) : i64
  (compiler-diagnostic-span-end-line (& diag.primary)))

(define (compiler-diagnostic-end-col [diag : (& diag CompilerDiagnostic)]) : i64
  (compiler-diagnostic-span-end-col (& diag.primary)))

(define (compiler-diagnostic-level [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticLevel
  (match diag.level
    [(CompilerDiagnosticError) CompilerDiagnosticError]
    [(CompilerDiagnosticWarning) CompilerDiagnosticWarning]
    [(CompilerDiagnosticNote) CompilerDiagnosticNote]))

(define (compiler-diagnostic-code [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticMaybeString
  (compiler-diagnostic-copy-maybe-string-ref (& diag.code)))

(define (compiler-diagnostic-code-parse) : String
  "E0100")

;; Per-kind parse codes (#7135), append-only like the typecheck codes below.
;; `E0100` stays the code for a parse error whose kind has not been
;; classified. Every parse code is `E01..`.
(define (compiler-diagnostic-code-parse-unbalanced-delimiter) : String
  "E0101")

(define (compiler-diagnostic-code-parse-malformed-token) : String
  "E0102")

(define (compiler-diagnostic-code-parse-malformed-form) : String
  "E0103")

(define (compiler-diagnostic-code-parse-invalid-pattern) : String
  "E0104")

(define (compiler-diagnostic-code-parse-unknown-keyword) : String
  "E0105")

(define (compiler-diagnostic-code-parse-duplicate-metadata) : String
  "E0106")

(define (compiler-diagnostic-code-parse-removed-syntax) : String
  "E0107")

(define (compiler-diagnostic-code-load-source-read) : String
  "E0301")

(define (compiler-diagnostic-code-load-include-read) : String
  "E0302")

(define (compiler-diagnostic-code-load-import-resolution) : String
  "E0303")

(define (compiler-diagnostic-code-load-selected-item) : String
  "E0304")

(define (compiler-diagnostic-code-load-ambiguous-import) : String
  "E0305")

(define (compiler-diagnostic-code-load-duplicate-module) : String
  "E0307")

(defenum CompilerLoadKind
  (SourceRead)
  (IncludeRead)
  (ImportResolution)
  (SelectedItem)
  (AmbiguousImport)
  (ModuleIdentity)
  (DuplicateModule))

;; Only a loader-owned failure enters this conversion. Forwarded parser and
;; typechecker diagnostics keep their original code, category and provenance.
(define (compiler-diagnostic-load
  [kind : CompilerLoadKind]
  [diag : CompilerDiagnostic]) : CompilerDiagnostic
  (let
    [code : String
      (match kind
        [(SourceRead) (compiler-diagnostic-code-load-source-read)]
        [(IncludeRead) (compiler-diagnostic-code-load-include-read)]
        [(ImportResolution) (compiler-diagnostic-code-load-import-resolution)]
        [(SelectedItem) (compiler-diagnostic-code-load-selected-item)]
        [(AmbiguousImport) (compiler-diagnostic-code-load-ambiguous-import)]
        ;; Explicit loader-API expectations are resolution constraints, not
        ;; a separate source-language rejection of module identity overrides.
        [(ModuleIdentity) (compiler-diagnostic-code-load-import-resolution)]
        [(DuplicateModule) (compiler-diagnostic-code-load-duplicate-module)])]
    (compiler-diagnostic-with-category
      (& (compiler-diagnostic-with-code (& diag) code))
      "load")))

;; One kind per published parse code, append-only like the codes.
;; `UnclassifiedParse` is `E0100`. A parser raise site tags its message with
;; its kind (`compiler-diagnostic-parse-tagged`); a lexer or reader error
;; carries a `token.SourceErrorKind` instead, because its text also reaches
;; tools that print it raw.
(defenum CompilerParseKind
  (UnclassifiedParse)
  (UnbalancedDelimiter)
  (MalformedToken)
  (MalformedForm)
  (InvalidPattern)
  (UnknownKeyword)
  (DuplicateMetadata)
  (RemovedSyntax))

(define (compiler-diagnostic-code-for-parse-kind [kind : CompilerParseKind]) : String
  (match kind
    [(UnclassifiedParse) (compiler-diagnostic-code-parse)]
    [(UnbalancedDelimiter)
      (compiler-diagnostic-code-parse-unbalanced-delimiter)]
    [(MalformedToken) (compiler-diagnostic-code-parse-malformed-token)]
    [(MalformedForm) (compiler-diagnostic-code-parse-malformed-form)]
    [(InvalidPattern) (compiler-diagnostic-code-parse-invalid-pattern)]
    [(UnknownKeyword) (compiler-diagnostic-code-parse-unknown-keyword)]
    [(DuplicateMetadata) (compiler-diagnostic-code-parse-duplicate-metadata)]
    [(RemovedSyntax) (compiler-diagnostic-code-parse-removed-syntax)]))

(define (compiler-diagnostic-parse-kind-of-source-error
  [kind : token.SourceErrorKind]) : CompilerParseKind
  (match kind
    [(TokenError) MalformedToken]
    [(DelimiterError) UnbalancedDelimiter]))

;; Whether `code` is a parse code.
(define (compiler-diagnostic-parse-code? [code : (& code str)]) : bool
  (and
    (= (string.string-length code) 5)
    (string.is-string-prefix-at code "E01" 0)))

(define (compiler-diagnostic-code-typecheck) : String
  "E0200")

;; Per-kind typecheck codes (refs #5668). `E0200` stays as the code for a
;; typecheck error whose kind has not been classified yet, so nothing that
;; already renders loses a code.
;;
;; These are append-only. Once a code is published a user's bug report quoting
;; it has to keep meaning the same thing, so a number is never renumbered and a
;; retired number is never reused -- add the next free one instead.
;;
;; A typecheck error travels as `ResultTcType.Err <String>`, so its raise site
;; tags the message with a `CompilerTypecheckKind` (see
;; `compiler-diagnostic-typecheck-tagged`) and the code follows that kind, never
;; the wording. A message without a kind gets `E0200`.
(define (compiler-diagnostic-code-typecheck-unbound-name) : String
  "E0201")

(define (compiler-diagnostic-code-typecheck-arity-mismatch) : String
  "E0202")

(define (compiler-diagnostic-code-typecheck-non-exhaustive-match) : String
  "E0203")

(define (compiler-diagnostic-code-typecheck-unknown-struct-field) : String
  "E0204")

(define (compiler-diagnostic-code-typecheck-region-escape) : String
  "E0205")

(define (compiler-diagnostic-code-typecheck-type-mismatch) : String
  "E0206")

(define (compiler-diagnostic-code-typecheck-borrow-violation) : String
  "E0207")

(define (compiler-diagnostic-code-typecheck-move-violation) : String
  "E0208")

(define (compiler-diagnostic-code-typecheck-unsafe-context) : String
  "E0209")

(define (compiler-diagnostic-code-typecheck-lifetime-mismatch) : String
  "E0210")

(define (compiler-diagnostic-code-typecheck-resource-ownership) : String
  "E0211")

(define (compiler-diagnostic-code-typecheck-arena-ownership) : String
  "E0212")

(define (compiler-diagnostic-code-typecheck-pattern) : String
  "E0213")

(define (compiler-diagnostic-code-typecheck-spmd) : String
  "E0214")

(define (compiler-diagnostic-code-typecheck-place) : String
  "E0215")

(define (compiler-diagnostic-code-typecheck-control-flow) : String
  "E0216")

(define (compiler-diagnostic-code-typecheck-thread-safety) : String
  "E0217")

(define (compiler-diagnostic-code-typecheck-comptime-constraint) : String
  "E0218")

(define (compiler-diagnostic-code-typecheck-unsafe-callable-effect) : String
  "E0219")

(define (compiler-diagnostic-code-typecheck-foreign-global-write) : String
  "E0220")

(define (compiler-diagnostic-code-typecheck-global-borrow-call) : String
  "E0222")

(define (compiler-diagnostic-code-typecheck-opaque-representation) : String
  "E0221")

;; One kind per published typecheck code, append-only like the codes.
;; `Unclassified` is `E0200`: an internal or not yet named kind.
(defenum CompilerTypecheckKind
  (Unclassified)
  (UnboundName)
  (ArityMismatch)
  (NonExhaustiveMatch)
  (UnknownStructField)
  (RegionEscape)
  (TypeMismatch)
  (BorrowViolation)
  (MoveViolation)
  (UnsafeContext)
  (LifetimeMismatch)
  (ResourceOwnership)
  (ArenaOwnership)
  (Pattern)
  (Spmd)
  (Place)
  (ControlFlow)
  (ThreadSafety)
  (ComptimeConstraint)
  (UnsafeCallableEffect)
  (ForeignGlobalWrite)
  (OpaqueRepresentation)
  (GlobalBorrowCall))

(define (compiler-diagnostic-code-for-typecheck-kind
  [kind : CompilerTypecheckKind]) : String
  (match kind
    [(Unclassified) (compiler-diagnostic-code-typecheck)]
    [(UnboundName) (compiler-diagnostic-code-typecheck-unbound-name)]
    [(ArityMismatch) (compiler-diagnostic-code-typecheck-arity-mismatch)]
    [(NonExhaustiveMatch)
      (compiler-diagnostic-code-typecheck-non-exhaustive-match)]
    [(UnknownStructField)
      (compiler-diagnostic-code-typecheck-unknown-struct-field)]
    [(RegionEscape) (compiler-diagnostic-code-typecheck-region-escape)]
    [(TypeMismatch) (compiler-diagnostic-code-typecheck-type-mismatch)]
    [(BorrowViolation) (compiler-diagnostic-code-typecheck-borrow-violation)]
    [(MoveViolation) (compiler-diagnostic-code-typecheck-move-violation)]
    [(UnsafeContext) (compiler-diagnostic-code-typecheck-unsafe-context)]
    [(LifetimeMismatch) (compiler-diagnostic-code-typecheck-lifetime-mismatch)]
    [(ResourceOwnership)
      (compiler-diagnostic-code-typecheck-resource-ownership)]
    [(ArenaOwnership) (compiler-diagnostic-code-typecheck-arena-ownership)]
    [(Pattern) (compiler-diagnostic-code-typecheck-pattern)]
    [(Spmd) (compiler-diagnostic-code-typecheck-spmd)]
    [(Place) (compiler-diagnostic-code-typecheck-place)]
    [(ControlFlow) (compiler-diagnostic-code-typecheck-control-flow)]
    [(ThreadSafety) (compiler-diagnostic-code-typecheck-thread-safety)]
    [(ComptimeConstraint)
      (compiler-diagnostic-code-typecheck-comptime-constraint)]
    [(UnsafeCallableEffect)
      (compiler-diagnostic-code-typecheck-unsafe-callable-effect)]
    [(ForeignGlobalWrite)
      (compiler-diagnostic-code-typecheck-foreign-global-write)]
    [(OpaqueRepresentation)
      (compiler-diagnostic-code-typecheck-opaque-representation)]
    [(GlobalBorrowCall) (compiler-diagnostic-code-typecheck-global-borrow-call)]))

;; The kind tag sits in front of the message text: `__tl_tc_kind:<code>:`.
;; It holds no `|`, so it survives inside the typechecker's `|`-delimited
;; located, rich and macro-framed transports, which all keep the message text
;; at the front of their message field. `compiler-diagnostic-new` removes it
;; and records its code, so a tag never reaches rendered text.
(define (compiler-diagnostic-typecheck-tag-prefix) : String
  "__tl_tc_kind:")

;; Prefix, five-character code, `:`.
(define (compiler-diagnostic-typecheck-tag-length) : i64
  19)

;; These causes belong to macro expansion and evaluation, independently of
;; the wording chosen by a transformer or the source/native execution route.
(defenum CompilerMacroKind
  (MacroNamespace)
  (MacroUse)
  (MacroOutput)
  (MacroDepth)
  (ComptimeAuthorError)
  (ComptimeEvaluation)
  (ComptimeFuel))

(define (compiler-diagnostic-code-for-macro-kind [kind : CompilerMacroKind]) : String
  (match kind
    [(MacroNamespace) "E0501"]
    [(MacroUse) "E0502"]
    [(MacroOutput) "E0503"]
    [(MacroDepth) "E0504"]
    [(ComptimeAuthorError) "E0505"]
    [(ComptimeEvaluation) "E0506"]
    [(ComptimeFuel) "E0507"]))

(define (compiler-diagnostic-macro-tagged
  [kind : CompilerMacroKind]
  [message : String]) : String
  (str_cat.str-cat
    (compiler-diagnostic-typecheck-tag-prefix)
    (compiler-diagnostic-code-for-macro-kind kind)
    ":"
    message))

;; A forwarded diagnostic keeps its producing subsystem even when it crosses
;; the typechecker's String transports during macro expansion.
(define (compiler-diagnostic-code-category [code : (& str)]) : String
  (cond
    [(compiler-diagnostic-parse-code? code) "parse"]
    [(string.is-string-prefix-at code "E02" 0) "typecheck"]
    [(string.is-string-prefix-at code "E03" 0) "load"]
    [(string.is-string-prefix-at code "E04" 0) "package"]
    [(or
        (string.eq code "E0501")
        (string.eq code "E0502")
        (string.eq code "E0503")
        (string.eq code "E0504"))
      "macro"]
    [(or
        (string.eq code "E0505")
        (string.eq code "E0506")
        (string.eq code "E0507"))
      "comptime"]
    [else
      ;; Tool, driver, emission and link codes carry their category in their
      ;; command registry row.
      (for [index
        (iterator.range 41 (compiler-diagnostic-command-registry-end))]
        (let
          [entry (compiler-diagnostic-command-registry-entry index)]
          (when (string.eq code (& entry.code)) (return entry.category))))
      "typecheck"]))

(define (compiler-diagnostic-source-read-failure?
  [diag : (& CompilerDiagnostic)]) : bool
  (let
    [code (compiler-diagnostic-code-or-empty diag)]
    (or
      (string.eq (& code) (compiler-diagnostic-code-load-source-read))
      (string.eq (& code) "E0410")
      (string.eq (& code) "E0401"))))

(define (compiler-diagnostic-load-failure? [diag : (& diag CompilerDiagnostic)]) : bool
  (match (compiler-diagnostic-category diag)
    [(CompilerDiagnosticSomeString category)
      (or (string.eq category "parse") (string.eq category "load"))]
    [CompilerDiagnosticNoString false]))

;; `message` tagged with `kind`.
;; The tag for `kind`, as a literal: tagging a message is then one
;; concatenation, and a raise site that builds its message with `str-cat`
;; passes the tag as the first piece of that same concatenation.
(define (compiler-diagnostic-typecheck-tag [kind : CompilerTypecheckKind]) : String
  (match kind
    [(Unclassified) "__tl_tc_kind:E0200:"]
    [(UnboundName) "__tl_tc_kind:E0201:"]
    [(ArityMismatch) "__tl_tc_kind:E0202:"]
    [(NonExhaustiveMatch) "__tl_tc_kind:E0203:"]
    [(UnknownStructField) "__tl_tc_kind:E0204:"]
    [(RegionEscape) "__tl_tc_kind:E0205:"]
    [(TypeMismatch) "__tl_tc_kind:E0206:"]
    [(BorrowViolation) "__tl_tc_kind:E0207:"]
    [(MoveViolation) "__tl_tc_kind:E0208:"]
    [(UnsafeContext) "__tl_tc_kind:E0209:"]
    [(LifetimeMismatch) "__tl_tc_kind:E0210:"]
    [(ResourceOwnership) "__tl_tc_kind:E0211:"]
    [(ArenaOwnership) "__tl_tc_kind:E0212:"]
    [(Pattern) "__tl_tc_kind:E0213:"]
    [(Spmd) "__tl_tc_kind:E0214:"]
    [(Place) "__tl_tc_kind:E0215:"]
    [(ControlFlow) "__tl_tc_kind:E0216:"]
    [(ThreadSafety) "__tl_tc_kind:E0217:"]
    [(ComptimeConstraint) "__tl_tc_kind:E0218:"]
    [(UnsafeCallableEffect) "__tl_tc_kind:E0219:"]
    [(ForeignGlobalWrite) "__tl_tc_kind:E0220:"]
    [(OpaqueRepresentation) "__tl_tc_kind:E0221:"]
    [(GlobalBorrowCall) "__tl_tc_kind:E0222:"]))

;; `message` tagged with `kind`.
(define (compiler-diagnostic-typecheck-tagged
  [kind : CompilerTypecheckKind]
  [message : String]) : String
  (str_cat.str-cat (compiler-diagnostic-typecheck-tag kind) message))

;; A parse kind tag uses the same transport as a typecheck kind tag, so the
;; diagnostic constructor treats both alike.
(define (compiler-diagnostic-parse-tag [kind : CompilerParseKind]) : String
  (match kind
    [(UnclassifiedParse) "__tl_tc_kind:E0100:"]
    [(UnbalancedDelimiter) "__tl_tc_kind:E0101:"]
    [(MalformedToken) "__tl_tc_kind:E0102:"]
    [(MalformedForm) "__tl_tc_kind:E0103:"]
    [(InvalidPattern) "__tl_tc_kind:E0104:"]
    [(UnknownKeyword) "__tl_tc_kind:E0105:"]
    [(DuplicateMetadata) "__tl_tc_kind:E0106:"]
    [(RemovedSyntax) "__tl_tc_kind:E0107:"]))

;; `message` tagged with `kind`.
(define (compiler-diagnostic-parse-tagged
  [kind : CompilerParseKind]
  [message : String]) : String
  (str_cat.str-cat (compiler-diagnostic-parse-tag kind) message))

;; Tests run on every diagnostic built, so they read the message in place.
(define (compiler-diagnostic-typecheck-tagged? [message : (& message str)]) : bool
  (and
    (>=
      (string.string-length message)
      (compiler-diagnostic-typecheck-tag-length))
    (string.is-string-prefix-at
      message
      (compiler-diagnostic-typecheck-tag-prefix)
      0)
    (=
      (cast
        (string.string-ref
          message
          (- (compiler-diagnostic-typecheck-tag-length) 1))
        : i64)
      58)))

;; The code a tagged message carries: the registry's own code string when the
;; tag names a typecheck code (registry row = code number + 1), else a copy of
;; the five tag characters.
(define (compiler-diagnostic-typecheck-tag-code [message : (& message str)]) : String
  (let
    [start : i64
      (string.string-length (compiler-diagnostic-typecheck-tag-prefix))]
    [tens : i64 (- (cast (string.string-ref message (+ start 3)) : i64) 48)]
    [ones : i64 (- (cast (string.string-ref message (+ start 4)) : i64) 48)]
    [code : String
      (if (and (>= tens 0) (<= tens 2) (>= ones 0) (<= ones 9))
        (compiler-diagnostic-code-registry-code (+ (+ (* tens 10) ones) 1))
        "")]
    (if (and
      (= (string.string-length code) 5)
      (string.is-string-prefix-at message code start))
      code
      (string.substring message start 5))))

;; The message of `diag` as typecheck error text. Parse, load and macro codes
;; also survive a trip back through a `ResultTcType.Err` string.
(define (compiler-diagnostic-typecheck-error-text
  [diag : (& diag CompilerDiagnostic)]) : String
  (match (compiler-diagnostic-code diag)
    [(CompilerDiagnosticSomeString code)
      (if (= (string.string-length (& code)) 5)
        (str_cat.str-cat
          (compiler-diagnostic-typecheck-tag-prefix)
          code
          ":"
          (compiler-diagnostic-message diag))
        (compiler-diagnostic-message diag))]
    [CompilerDiagnosticNoString (compiler-diagnostic-message diag)]))

;; A message without its kind tag. Anything that shows or compares raw
;; typecheck error text uses this.
(define (compiler-diagnostic-untagged-message [message : String]) : String
  (if (compiler-diagnostic-typecheck-tagged? (& message))
    (string.substring
      (& message)
      (compiler-diagnostic-typecheck-tag-length)
      (-
        (string.string-length (& message))
        (compiler-diagnostic-typecheck-tag-length)))
    message))

(defenum CompilerToolKind
  (ToolUsage)
  (ToolDiscovery)
  (ToolRead)
  (ToolWrite)
  (FmtParse)
  (FmtCheck)
  (LintAnalysis)
  (DocExample)
  (TestHarness)
  (TestFailure))

(defstruct CompilerCommandDiagnosticCode
  (code String)
  (category String)
  (title String)
  (owner String))

(defenum CompilerPackageKind
  (ManifestRead)
  (ManifestSyntax)
  (ManifestValidation)
  (DependencyPolicy)
  (DependencyGraph)
  (LockFormat)
  (LockMismatch)
  (LockPublication)
  (CacheAdmission)
  (CacheIntegrity))

(define (compiler-diagnostic-package-code [kind : CompilerPackageKind])
  (:cold) : CompilerCommandDiagnosticCode
  (match kind
    [(ManifestRead)
      (CompilerCommandDiagnosticCode
        "E0401"
        "package"
        "cannot read package manifest"
        "manifest loader")]
    [(ManifestSyntax)
      (CompilerCommandDiagnosticCode
        "E0402"
        "package"
        "malformed package manifest"
        "manifest loader")]
    [(ManifestValidation)
      (CompilerCommandDiagnosticCode
        "E0403"
        "package"
        "invalid package manifest"
        "manifest loader")]
    [(DependencyPolicy)
      (CompilerCommandDiagnosticCode
        "E0404"
        "package"
        "package dependency violates policy"
        "package dependency graph")]
    [(DependencyGraph)
      (CompilerCommandDiagnosticCode
        "E0405"
        "package"
        "invalid package dependency graph"
        "package dependency graph")]
    [(LockFormat)
      (CompilerCommandDiagnosticCode
        "E0406"
        "package"
        "invalid package lockfile"
        "package lock")]
    [(LockMismatch)
      (CompilerCommandDiagnosticCode
        "E0407"
        "package"
        "package lock does not match manifest"
        "package lock")]
    [(LockPublication)
      (CompilerCommandDiagnosticCode
        "E0408"
        "package"
        "package lock transaction failed"
        "package lock")]
    [(CacheAdmission)
      (CompilerCommandDiagnosticCode
        "E0409"
        "package"
        "cannot admit package cache entry"
        "package cache")]
    [(CacheIntegrity)
      (CompilerCommandDiagnosticCode
        "E0410"
        "package"
        "package cache integrity failure"
        "package cache")]))

(define (compiler-diagnostic-package
  [kind : CompilerPackageKind]
  [diag : CompilerDiagnostic])
  (:cold) : CompilerDiagnostic
  (let
    [entry : CompilerCommandDiagnosticCode
      (compiler-diagnostic-package-code kind)]
    (compiler-diagnostic-with-category
      (& (compiler-diagnostic-with-code (& diag) entry.code))
      entry.category)))

(define (compiler-diagnostic-package-at-start
  [kind : CompilerPackageKind]
  [path : String]
  [message : String])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-package kind (compiler-diagnostic-at-start path message)))

(define (compiler-diagnostic-tool-code [kind : CompilerToolKind]) : CompilerCommandDiagnosticCode
  (match kind
    [(ToolUsage)
      (CompilerCommandDiagnosticCode
        "E0601"
        "tool"
        "invalid tool options"
        "command options")]
    [(ToolDiscovery)
      (CompilerCommandDiagnosticCode
        "E0602"
        "tool"
        "tool source discovery failed"
        "package source tools")]
    [(ToolRead)
      (CompilerCommandDiagnosticCode
        "E0603"
        "tool"
        "tool input read failed"
        "tool input")]
    [(ToolWrite)
      (CompilerCommandDiagnosticCode
        "E0604"
        "tool"
        "tool output write failed"
        "tool output")]
    [(FmtParse)
      (CompilerCommandDiagnosticCode
        "E0605"
        "formatter"
        "formatter could not read source syntax"
        "formatter")]
    [(FmtCheck)
      (CompilerCommandDiagnosticCode
        "E0606"
        "formatter"
        "source requires formatting"
        "formatter")]
    [(LintAnalysis)
      (CompilerCommandDiagnosticCode
        "E0607"
        "lint"
        "lint analysis failed"
        "lint driver")]
    [(DocExample)
      (CompilerCommandDiagnosticCode
        "E0608"
        "doc"
        "documentation example failed"
        "documentation tools")]
    [(TestHarness)
      (CompilerCommandDiagnosticCode
        "E0609"
        "test"
        "test harness failed"
        "test driver")]
    [(TestFailure)
      (CompilerCommandDiagnosticCode
        "E0610"
        "test"
        "inline test failed"
        "test driver")]))

(define (compiler-diagnostic-tool
  [kind : CompilerToolKind]
  [diag : CompilerDiagnostic]) : CompilerDiagnostic
  (let
    [entry : CompilerCommandDiagnosticCode (compiler-diagnostic-tool-code kind)]
    (compiler-diagnostic-with-category
      (& (compiler-diagnostic-with-code (& diag) entry.code))
      entry.category)))

;; Use the registry code on command-owned messages that have no source span.
(define (compiler-diagnostic-tool-message
  [kind : CompilerToolKind]
  [message : (& str)])
  (:cold) : String
  (let
    [entry : CompilerCommandDiagnosticCode (compiler-diagnostic-tool-code kind)]
    (string.concat4-borrowed "error[" (& entry.code) "]: " message)))

;; The flat source renderer serves existing machine consumers. Human-facing
;; tool errors wrap its output so the original code survives the conversion.
(define (compiler-diagnostic-render-tool-source [diag : (& CompilerDiagnostic)])
  (:cold) : String
  (match (compiler-diagnostic-code diag)
    [(CompilerDiagnosticSomeString code)
      (str_cat.str-cat "error[" code "]: " (compiler-diagnostic-render diag))]
    [CompilerDiagnosticNoString
      (str_cat.str-cat "error: " (compiler-diagnostic-render diag))]))

(defenum CompilerEmissionKind
  (SpecializationArgument)
  (RuntimeSubstitution)
  (GeneratedIdentity)
  (ReferenceShape)
  (VectorShape)
  (NativeSymbol)
  (PrivateArguments)
  (SyscallTarget)
  (SharedThread)
  (MissingEntry)
  (ObjectAssembly)
  (PicExternal)
  (PackageCallable)
  (CAggregateAbi))

(define (compiler-diagnostic-emission-code [kind : CompilerEmissionKind]) : CompilerCommandDiagnosticCode
  (match kind
    [(SpecializationArgument)
      (CompilerCommandDiagnosticCode
        "E0701"
        "specialization"
        "invalid specialization argument"
        "specializer")]
    [(RuntimeSubstitution)
      (CompilerCommandDiagnosticCode
        "E0702"
        "specialization"
        "compile-time value used as runtime storage"
        "specializer")]
    [(GeneratedIdentity)
      (CompilerCommandDiagnosticCode
        "E0703"
        "specialization"
        "invalid generated declaration identity"
        "generated declaration normalization")]
    [(ReferenceShape)
      (CompilerCommandDiagnosticCode
        "E0710"
        "lowering"
        "unsupported reference representation"
        "reference lowering")]
    [(CAggregateAbi)
      (CompilerCommandDiagnosticCode
        "E0713"
        "lowering"
        "unsupported C aggregate ABI"
        "C ABI lowering")]
    [(VectorShape)
      (CompilerCommandDiagnosticCode
        "E0711"
        "lowering"
        "unsupported SIMD lowering"
        "SPMD lowering")]
    [(NativeSymbol)
      (CompilerCommandDiagnosticCode
        "E0720"
        "backend"
        "invalid native symbol"
        "native symbol validation")]
    [(PrivateArguments)
      (CompilerCommandDiagnosticCode
        "E0721"
        "backend"
        "private SIMD calling convention limit"
        "AVX-512 calling convention")]
    [(SyscallTarget)
      (CompilerCommandDiagnosticCode
        "E0722"
        "backend"
        "raw syscall requires Linux"
        "target instruction emission")]
    [(SharedThread)
      (CompilerCommandDiagnosticCode
        "E0723"
        "backend"
        "raw thread creation in a shared object"
        "Linux shared-object code model")]
    [(MissingEntry)
      (CompilerCommandDiagnosticCode
        "E0724"
        "backend"
        "executable requires main"
        "program emission")]
    [(PackageCallable)
      (CompilerCommandDiagnosticCode
        "E0712"
        "lowering"
        "invalid package SIMD specialization"
        "package callable lowering")]
    [(PicExternal)
      (CompilerCommandDiagnosticCode
        "E0725"
        "backend"
        "external symbol in relocatable PIC output"
        "PIC fixup planning")]
    [(ObjectAssembly)
      (CompilerCommandDiagnosticCode
        "E0730"
        "object"
        "assembly rejected by object encoder"
        "ELF and COFF assembly")]))

(define (compiler-diagnostic-emission
  [kind : CompilerEmissionKind]
  [diag : CompilerDiagnostic])
  (:cold) : CompilerDiagnostic
  (let
    [entry (compiler-diagnostic-emission-code kind)]
    (compiler-diagnostic-with-category
      (& (compiler-diagnostic-with-code (& diag) entry.code))
      entry.category)))

(define (compiler-diagnostic-internal-at-start [message : String])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-with-help
    (&
      (compiler-diagnostic-with-category
        (& (compiler-diagnostic-at-start "" message))
        "internal"))
    "Report this compiler invariant failure with the source, compiler version and target."))

(define (compiler-diagnostic-object-assembly
  [path : String]
  [target : String]
  [reason : String])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-with-note
    (compiler-diagnostic-emission
      (ObjectAssembly)
      (compiler-diagnostic-at-start
        path
        (str_cat.str-cat target " assembler rejected input")))
    reason))

(defenum CompilerLinkKind
  (LinkUndefinedSymbol)
  (LinkDuplicateSymbol)
  (LinkOutputWrite)
  (LinkHostFailed)
  (LinkHostUnavailable))

(define (compiler-diagnostic-link-code [kind : CompilerLinkKind]) : CompilerCommandDiagnosticCode
  (match kind
    [(LinkUndefinedSymbol)
      (CompilerCommandDiagnosticCode
        "E0801"
        "link"
        "undefined native symbol"
        "static ELF symbol resolution")]
    [(LinkDuplicateSymbol)
      (CompilerCommandDiagnosticCode
        "E0802"
        "link"
        "duplicate native symbol"
        "static ELF and PE symbol resolution")]
    [(LinkOutputWrite)
      (CompilerCommandDiagnosticCode
        "E0803"
        "link"
        "linked output write failed"
        "linked image publication")]
    [(LinkHostFailed)
      (CompilerCommandDiagnosticCode
        "E0804"
        "link"
        "host linker failed"
        "host linker invocation")]
    [(LinkHostUnavailable)
      (CompilerCommandDiagnosticCode
        "E0805"
        "link"
        "host linker could not be started"
        "host linker invocation")]))

;; A link failure has no source location. Host tool output and other
;; unstable text go in `detail`, never `message`.
(define (compiler-diagnostic-link
  [kind : CompilerLinkKind]
  [message : (& str)]
  [detail : (& str)])
  (:cold) : String
  (let
    [entry : CompilerCommandDiagnosticCode (compiler-diagnostic-link-code kind)]
    (str_cat.str-cat
      "error["
      entry.code
      "]: "
      (string.copy message)
      (if (string.eq detail "")
        ""
        (str_cat.str-cat "\nnote: " (string.copy detail))))))

(define (compiler-diagnostic-command-registry-entry [index : i64]) : CompilerCommandDiagnosticCode
  (match index
    [41 (compiler-diagnostic-tool-code (ToolUsage))]
    [42 (compiler-diagnostic-tool-code (ToolDiscovery))]
    [43 (compiler-diagnostic-tool-code (ToolRead))]
    [44 (compiler-diagnostic-tool-code (ToolWrite))]
    [45 (compiler-diagnostic-tool-code (FmtParse))]
    [46 (compiler-diagnostic-tool-code (FmtCheck))]
    [47 (compiler-diagnostic-tool-code (LintAnalysis))]
    [48 (compiler-diagnostic-tool-code (DocExample))]
    [49 (compiler-diagnostic-tool-code (TestHarness))]
    [50 (compiler-diagnostic-tool-code (TestFailure))]
    [51 (compiler-diagnostic-package-code (ManifestRead))]
    [52 (compiler-diagnostic-package-code (ManifestSyntax))]
    [53 (compiler-diagnostic-package-code (ManifestValidation))]
    [54 (compiler-diagnostic-package-code (DependencyPolicy))]
    [55 (compiler-diagnostic-package-code (DependencyGraph))]
    [56 (compiler-diagnostic-package-code (LockFormat))]
    [57 (compiler-diagnostic-package-code (LockMismatch))]
    [58 (compiler-diagnostic-package-code (LockPublication))]
    [59 (compiler-diagnostic-package-code (CacheAdmission))]
    [60 (compiler-diagnostic-package-code (CacheIntegrity))]
    [61
      (CompilerCommandDiagnosticCode
        "E0900"
        "driver"
        "error limit reached"
        "compiler driver")]
    [62 (compiler-diagnostic-emission-code (SpecializationArgument))]
    [63 (compiler-diagnostic-emission-code (RuntimeSubstitution))]
    [64 (compiler-diagnostic-emission-code (GeneratedIdentity))]
    [65 (compiler-diagnostic-emission-code (ReferenceShape))]
    [66 (compiler-diagnostic-emission-code (VectorShape))]
    [67 (compiler-diagnostic-emission-code (PackageCallable))]
    [68 (compiler-diagnostic-emission-code (CAggregateAbi))]
    [69 (compiler-diagnostic-emission-code (NativeSymbol))]
    [70 (compiler-diagnostic-emission-code (PrivateArguments))]
    [71 (compiler-diagnostic-emission-code (SyscallTarget))]
    [72 (compiler-diagnostic-emission-code (SharedThread))]
    [73 (compiler-diagnostic-emission-code (MissingEntry))]
    [74 (compiler-diagnostic-emission-code (PicExternal))]
    [75 (compiler-diagnostic-emission-code (ObjectAssembly))]
    [76 (compiler-diagnostic-link-code (LinkUndefinedSymbol))]
    [77 (compiler-diagnostic-link-code (LinkDuplicateSymbol))]
    [78 (compiler-diagnostic-link-code (LinkOutputWrite))]
    [79 (compiler-diagnostic-link-code (LinkHostFailed))]
    [80 (compiler-diagnostic-link-code (LinkHostUnavailable))]
    [_ (CompilerCommandDiagnosticCode "" "" "" "")]))

;; Machine-readable inventory for the public diagnostic surface. Keep this in
;; the module that assigns codes rather than in the `explain` frontend: tests
;; can then prove that every published code has exactly one registry row and a
;; detailed explanation. `owner` identifies the subsystem responsible for
;; keeping the classification and explanation current.
(define (compiler-diagnostic-code-registry-count) : i64
  84)

;; Rows 41 up to here are the command registry; the parse rows added after it
;; follow.
(define (compiler-diagnostic-command-registry-end) : i64
  81)

(define (compiler-diagnostic-code-registry-code [index : i64])
  (:cold) : String
  (cond
    [(= index 0) (compiler-diagnostic-code-parse)]
    [(= index 1) (compiler-diagnostic-code-typecheck)]
    [(= index 2) (compiler-diagnostic-code-typecheck-unbound-name)]
    [(= index 3) (compiler-diagnostic-code-typecheck-arity-mismatch)]
    [(= index 4) (compiler-diagnostic-code-typecheck-non-exhaustive-match)]
    [(= index 5) (compiler-diagnostic-code-typecheck-unknown-struct-field)]
    [(= index 6) (compiler-diagnostic-code-typecheck-region-escape)]
    [(= index 7) (compiler-diagnostic-code-typecheck-type-mismatch)]
    [(= index 8) (compiler-diagnostic-code-typecheck-borrow-violation)]
    [(= index 9) (compiler-diagnostic-code-typecheck-move-violation)]
    [(= index 10) (compiler-diagnostic-code-typecheck-unsafe-context)]
    [(= index 11) (compiler-diagnostic-code-typecheck-lifetime-mismatch)]
    [(= index 12) (compiler-diagnostic-code-typecheck-resource-ownership)]
    [(= index 13) (compiler-diagnostic-code-typecheck-arena-ownership)]
    [(= index 14) (compiler-diagnostic-code-typecheck-pattern)]
    [(= index 15) (compiler-diagnostic-code-typecheck-spmd)]
    [(= index 16) (compiler-diagnostic-code-typecheck-place)]
    [(= index 17) (compiler-diagnostic-code-typecheck-control-flow)]
    [(= index 18) (compiler-diagnostic-code-typecheck-thread-safety)]
    [(= index 19) (compiler-diagnostic-code-typecheck-comptime-constraint)]
    [(= index 20) (compiler-diagnostic-code-typecheck-unsafe-callable-effect)]
    [(= index 21) (compiler-diagnostic-code-typecheck-foreign-global-write)]
    [(= index 22) (compiler-diagnostic-code-typecheck-opaque-representation)]
    [(= index 23) (compiler-diagnostic-code-typecheck-global-borrow-call)]
    [(= index 24) (compiler-diagnostic-code-parse-unbalanced-delimiter)]
    [(= index 25) (compiler-diagnostic-code-parse-malformed-token)]
    [(= index 26) (compiler-diagnostic-code-parse-malformed-form)]
    [(= index 27) (compiler-diagnostic-code-parse-invalid-pattern)]
    [(= index 28) (compiler-diagnostic-code-load-source-read)]
    [(= index 29) (compiler-diagnostic-code-load-include-read)]
    [(= index 30) (compiler-diagnostic-code-load-import-resolution)]
    [(= index 31) (compiler-diagnostic-code-load-selected-item)]
    [(= index 32) (compiler-diagnostic-code-load-ambiguous-import)]
    [(= index 33) (compiler-diagnostic-code-load-duplicate-module)]
    [(= index 34) (compiler-diagnostic-code-for-macro-kind (MacroNamespace))]
    [(= index 35) (compiler-diagnostic-code-for-macro-kind (MacroUse))]
    [(= index 36) (compiler-diagnostic-code-for-macro-kind (MacroOutput))]
    [(= index 37) (compiler-diagnostic-code-for-macro-kind (MacroDepth))]
    [(= index 38)
      (compiler-diagnostic-code-for-macro-kind (ComptimeAuthorError))]
    [(= index 39)
      (compiler-diagnostic-code-for-macro-kind (ComptimeEvaluation))]
    [(= index 40) (compiler-diagnostic-code-for-macro-kind (ComptimeFuel))]
    [(= index 81) (compiler-diagnostic-code-parse-unknown-keyword)]
    [(= index 82) (compiler-diagnostic-code-parse-duplicate-metadata)]
    [(= index 83) (compiler-diagnostic-code-parse-removed-syntax)]
    [else (compiler-diagnostic-command-registry-entry index).code]))

(define (compiler-diagnostic-code-registry-title [index : i64])
  (:cold) : String
  (cond
    [(= index 0) "parse error"]
    [(= index 1) "unclassified typecheck error"]
    [(= index 2) "unbound name"]
    [(= index 3) "arity mismatch"]
    [(= index 4) "non-exhaustive match"]
    [(= index 5) "unknown struct field"]
    [(= index 6) "region escape"]
    [(= index 7) "type mismatch"]
    [(= index 8) "borrow violation"]
    [(= index 9) "move violation"]
    [(= index 10) "unsafe context required"]
    [(= index 11) "lifetime mismatch"]
    [(= index 12) "resource ownership violation"]
    [(= index 13) "arena ownership violation"]
    [(= index 14) "invalid pattern"]
    [(= index 15) "SPMD restriction"]
    [(= index 16) "invalid storage place"]
    [(= index 17) "control-flow misuse"]
    [(= index 18) "thread-safety violation"]
    [(= index 19) "compile-time constraint"]
    [(= index 20) "unsafe callable effect erasure"]
    [(= index 21) "global written outside its module"]
    [(= index 22) "opaque representation used outside its module family"]
    [(= index 23) "call may write a borrowed global"]
    [(= index 24) "unbalanced delimiter"]
    [(= index 25) "malformed token"]
    [(= index 26) "malformed form"]
    [(= index 27) "invalid pattern syntax"]
    [(= index 28) "cannot read source module"]
    [(= index 29) "cannot read included file"]
    [(= index 30) "cannot resolve import or include"]
    [(= index 31) "missing selected import item"]
    [(= index 32) "ambiguous import binding"]
    [(= index 33) "duplicate module declaration"]
    [(= index 34) "macro namespace error"]
    [(= index 35) "invalid macro use"]
    [(= index 36) "invalid macro output"]
    [(= index 37) "macro expansion depth exceeded"]
    [(= index 38) "explicit compile-time error"]
    [(= index 39) "compile-time evaluation failed"]
    [(= index 40) "compile-time evaluation limit exceeded"]
    [(= index 81) "unknown metadata or keyword"]
    [(= index 82) "duplicate metadata"]
    [(= index 83) "removed or deferred syntax"]
    [else (compiler-diagnostic-command-registry-entry index).title]))

(define (compiler-diagnostic-code-or-empty [diag : (& diag CompilerDiagnostic)]) : String
  (match (compiler-diagnostic-code diag)
    [(CompilerDiagnosticSomeString code) code]
    [CompilerDiagnosticNoString ""]))

(define (compiler-diagnostic-category [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticMaybeString
  (compiler-diagnostic-copy-maybe-string-ref (& diag.category)))

(define (compiler-diagnostic-help [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticMaybeString
  (compiler-diagnostic-copy-maybe-string-ref (& diag.help)))

(define (compiler-diagnostic-secondary-spans
  [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticLabelList
  (compiler-diagnostic-copy-label-list-ref (& diag.secondary)))

(define (compiler-diagnostic-notes [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticNoteList
  (compiler-diagnostic-copy-note-list-ref (& diag.notes)))

(define (compiler-diagnostic-fixes [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticFixSeq
  (compiler-diagnostic-copy-fix-list-ref (& diag.fixes)))

(define (compiler-diagnostic-primary-span [diag : (& diag CompilerDiagnostic)]) : CompilerDiagnosticSpan
  (compiler-diagnostic-copy-span (& diag.primary)))

(define (compiler-diagnostic-text-edit-span [edit : CompilerDiagnosticTextEdit]) : CompilerDiagnosticSpan
  edit.span)

(define (compiler-diagnostic-text-edit-replacement
  [edit : CompilerDiagnosticTextEdit]) : String
  edit.replacement)

(define (compiler-diagnostic-fix-title [fix : CompilerDiagnosticFix]) : String
  fix.title)

(define (compiler-diagnostic-fix-applicability [fix : CompilerDiagnosticFix]) : CompilerDiagnosticApplicability
  fix.applicability)

(define (compiler-diagnostic-fix-edits [fix : CompilerDiagnosticFix]) : CompilerDiagnosticTextEditSeq
  fix.edits)

;; A kind tag on `message` becomes the code unless `code` is given, and is
;; removed from the text.
(define (compiler-diagnostic-new
  [message : String]
  [level : CompilerDiagnosticLevel]
  [code : CompilerDiagnosticMaybeString]
  [category : CompilerDiagnosticMaybeString]
  [primary : CompilerDiagnosticSpan]
  [help : CompilerDiagnosticMaybeString]
  [secondary : CompilerDiagnosticLabelList]
  [notes : CompilerDiagnosticNoteList]) : CompilerDiagnostic
  ;; One tag test per diagnostic: a leading kind tag becomes the code (unless
  ;; `code` is given) and is removed from the text.
  (let
    [tagged : bool (compiler-diagnostic-typecheck-tagged? (& message))]
    [resolved : CompilerDiagnosticMaybeString
      (match code
        [CompilerDiagnosticNoString
          (if tagged
            (CompilerDiagnosticSomeString
              (compiler-diagnostic-typecheck-tag-code (& message)))
            CompilerDiagnosticNoString)]
        [(CompilerDiagnosticSomeString text)
          (CompilerDiagnosticSomeString text)])]
    (CompilerDiagnostic
      (if tagged
        (string.substring
          (& message)
          (compiler-diagnostic-typecheck-tag-length)
          (-
            (string.string-length (& message))
            (compiler-diagnostic-typecheck-tag-length)))
        message)
      level
      resolved
      category
      primary
      help
      secondary
      notes
      (CompilerDiagnosticFixSeq (__tl_make-array CompilerDiagnosticFix 0) 0))))

(define (compiler-diagnostic-copy-maybe-string
  [value : (& CompilerDiagnosticMaybeString)])
  (:cold) : CompilerDiagnosticMaybeString
  (match value
    [CompilerDiagnosticNoString CompilerDiagnosticNoString]
    [(CompilerDiagnosticSomeString text)
      (CompilerDiagnosticSomeString (string.copy (& text)))]))

(define (compiler-diagnostic-copy-maybe-string-ref
  [value : (& value CompilerDiagnosticMaybeString)])
  (:cold) : CompilerDiagnosticMaybeString
  (match value
    [CompilerDiagnosticNoString CompilerDiagnosticNoString]
    [(CompilerDiagnosticSomeString text)
      (CompilerDiagnosticSomeString (string.copy (& text)))]))

(define (compiler-diagnostic-copy-span [span : (& CompilerDiagnosticSpan)])
  (:cold) : CompilerDiagnosticSpan
  (CompilerDiagnosticSpan
    (string.copy (& span.path))
    span.start-line
    span.start-col
    span.end-line
    span.end-col))

(define (compiler-diagnostic-label-list-empty) : CompilerDiagnosticLabelList
  (CompilerDiagnosticLabelList (__tl_make-array CompilerDiagnosticLabel 0) 0))

(define (compiler-diagnostic-label-list-count
  [labels : (& labels CompilerDiagnosticLabelList)]) : i64
  labels.len)

(define (compiler-diagnostic-label-list-get
  [labels : (& labels CompilerDiagnosticLabelList)]
  [index : i64]) : CompilerDiagnosticLabel
  (unsafe
    (ptr-read (ptr-offset (__tl_array-data labels.slots) index))))

;; Label attachment is a persistent update. A right-sized replacement keeps the
;; source diagnostic isolated while retaining the established newest-first order.
(define (compiler-diagnostic-label-list-prepend
  [label : CompilerDiagnosticLabel]
  [labels : CompilerDiagnosticLabelList])
  (:cold) : CompilerDiagnosticLabelList
  (let
    [count : i64 labels.len]
    [src : (__tl_dyn-array CompilerDiagnosticLabel) labels.slots]
    [dst : (__tl_dyn-array CompilerDiagnosticLabel)
      (__tl_make-array CompilerDiagnosticLabel (+ count 1))]
    (set! (array-ref dst 0) label)
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst (+ index 1))
        (owned_view.compiler-owned-element-view src index)))
    (CompilerDiagnosticLabelList dst (+ count 1))))

(define (compiler-diagnostic-copy-label-list
  [labels : CompilerDiagnosticLabelList])
  (:cold) : CompilerDiagnosticLabelList
  (let
    [count : i64 labels.len]
    [src : (__tl_dyn-array CompilerDiagnosticLabel) labels.slots]
    [dst : (__tl_dyn-array CompilerDiagnosticLabel)
      (__tl_make-array CompilerDiagnosticLabel count)]
    (for [index (iterator.range 0 count)]
      (let
        [label : CompilerDiagnosticLabel
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data src) index)))]
        (set!
          (array-ref dst index)
          (CompilerDiagnosticLabel
            (compiler-diagnostic-copy-span (& label.span))
            (compiler-diagnostic-copy-maybe-string (& label.label))
            (compiler-diagnostic-copy-maybe-string-ref (& label.macro-name))))))
    (CompilerDiagnosticLabelList dst count)))

(define (compiler-diagnostic-copy-label-list-ref
  [labels : (& labels CompilerDiagnosticLabelList)])
  (:cold) : CompilerDiagnosticLabelList
  (let
    [count : i64 labels.len]
    [dst : (__tl_dyn-array CompilerDiagnosticLabel)
      (__tl_make-array CompilerDiagnosticLabel count)]
    (for [index (iterator.range 0 count)]
      (let
        [label : CompilerDiagnosticLabel
          (compiler-diagnostic-label-list-get labels index)]
        (set!
          (array-ref dst index)
          (CompilerDiagnosticLabel
            (compiler-diagnostic-copy-span (& label.span))
            (compiler-diagnostic-copy-maybe-string-ref (& label.label))
            (compiler-diagnostic-copy-maybe-string-ref (& label.macro-name))))))
    (CompilerDiagnosticLabelList dst count)))

(define (compiler-diagnostic-note-list-empty) : CompilerDiagnosticNoteList
  (CompilerDiagnosticNoteList (__tl_make-array String 0) 0))

(define (compiler-diagnostic-note-list-count
  [notes : (& notes CompilerDiagnosticNoteList)]) : i64
  notes.len)

(define (compiler-diagnostic-note-list-get
  [notes : (& notes CompilerDiagnosticNoteList)]
  [index : i64]) : String
  (unsafe
    (ptr-read (ptr-offset (__tl_array-data notes.slots) index))))

;; Notes have the same persistent newest-first attachment contract as labels.
(define (compiler-diagnostic-note-list-prepend
  [note : String]
  [notes : CompilerDiagnosticNoteList])
  (:cold) : CompilerDiagnosticNoteList
  (let
    [count : i64 notes.len]
    [src : (__tl_dyn-array String) notes.slots]
    [dst : (__tl_dyn-array String) (__tl_make-array String (+ count 1))]
    (set! (array-ref dst 0) note)
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst (+ index 1))
        (owned_view.compiler-owned-element-view src index)))
    (CompilerDiagnosticNoteList dst (+ count 1))))

(define (compiler-diagnostic-copy-note-list
  [notes : CompilerDiagnosticNoteList])
  (:cold) : CompilerDiagnosticNoteList
  (let
    [count : i64 notes.len]
    [src : (__tl_dyn-array String) notes.slots]
    [dst : (__tl_dyn-array String) (__tl_make-array String count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref dst index) (string.copy (& (array-ref src index)))))
    (CompilerDiagnosticNoteList dst count)))

(define (compiler-diagnostic-copy-note-list-ref
  [notes : (& notes CompilerDiagnosticNoteList)])
  (:cold) : CompilerDiagnosticNoteList
  (let
    [count : i64 notes.len]
    [dst : (__tl_dyn-array String) (__tl_make-array String count)]
    (for [index (iterator.range 0 count)]
      (let
        [note : String (compiler-diagnostic-note-list-get notes index)]
        (set! (array-ref dst index) (string.copy (& note)))))
    (CompilerDiagnosticNoteList dst count)))

(define (clone-compiler-diagnostic-text-edit
  [edit : (& CompilerDiagnosticTextEdit)])
  (:cold) : CompilerDiagnosticTextEdit
  (CompilerDiagnosticTextEdit
    (compiler-diagnostic-copy-span (& edit.span))
    (string.copy (& edit.replacement))))

(define (compiler-diagnostic-copy-text-edit-list
  [edits : (& CompilerDiagnosticTextEditSeq)])
  (:cold) : CompilerDiagnosticTextEditSeq
  (let
    [count : i64 edits.len]
    [dst : (__tl_dyn-array CompilerDiagnosticTextEdit)
      (__tl_make-array CompilerDiagnosticTextEdit count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst index)
        (clone-compiler-diagnostic-text-edit (& (array-ref edits.slots index)))))
    (CompilerDiagnosticTextEditSeq dst count)))

(define (clone-compiler-diagnostic-fix [fix : (& CompilerDiagnosticFix)]) : CompilerDiagnosticFix
  (CompilerDiagnosticFix
    (string.copy (& fix.title))
    (match (& fix.applicability)
      [(CompilerDiagnosticMachineApplicable)
        CompilerDiagnosticMachineApplicable]
      [(CompilerDiagnosticMaybeIncorrect) CompilerDiagnosticMaybeIncorrect]
      [(CompilerDiagnosticHasPlaceholders) CompilerDiagnosticHasPlaceholders]
      [(CompilerDiagnosticUnspecified) CompilerDiagnosticUnspecified])
    (compiler-diagnostic-copy-text-edit-list (& fix.edits))))

(define (compiler-diagnostic-copy-fix-list-ref
  [fixes : (& CompilerDiagnosticFixSeq)])
  (:cold) : CompilerDiagnosticFixSeq
  (let
    [count : i64 fixes.len]
    [dst : (__tl_dyn-array CompilerDiagnosticFix)
      (__tl_make-array CompilerDiagnosticFix count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst index)
        (clone-compiler-diagnostic-fix (& (array-ref fixes.slots index)))))
    (CompilerDiagnosticFixSeq dst count)))

(define (compiler-diagnostic-copy [diag : CompilerDiagnostic])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (string.copy (& diag.message))
    diag.level
    (compiler-diagnostic-copy-maybe-string (& diag.code))
    (compiler-diagnostic-copy-maybe-string (& diag.category))
    (compiler-diagnostic-copy-span (& diag.primary))
    (compiler-diagnostic-copy-maybe-string (& diag.help))
    (compiler-diagnostic-copy-label-list diag.secondary)
    (compiler-diagnostic-copy-note-list diag.notes)
    (compiler-diagnostic-copy-fix-list-ref (& diag.fixes))))

(define (compiler-diagnostic-copy-ref [diag : (& diag CompilerDiagnostic)])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (string.copy (& diag.message))
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-copy-maybe-string-ref (& diag.code))
    (compiler-diagnostic-copy-maybe-string-ref (& diag.category))
    (compiler-diagnostic-copy-span (& diag.primary))
    (compiler-diagnostic-copy-maybe-string-ref (& diag.help))
    (compiler-diagnostic-copy-label-list-ref (& diag.secondary))
    (compiler-diagnostic-copy-note-list-ref (& diag.notes))
    (compiler-diagnostic-copy-fix-list-ref (& diag.fixes))))

(define (clone-compiler-diagnostic [diag : (& CompilerDiagnostic)]) : CompilerDiagnostic
  (compiler-diagnostic-copy-ref diag))

(define (compiler-diagnostic-position-before-or-equal?
  [left-line : i64]
  [left-col : i64]
  [right-line : i64]
  [right-col : i64]) : bool
  (or
    (< left-line right-line)
    (and (= left-line right-line) (<= left-col right-col))))

(define (compiler-diagnostic-span-valid-for-edit?
  [span : (& CompilerDiagnosticSpan)]) : bool
  (and
    (> (compiler-diagnostic-span-start-line span) 0)
    (> (compiler-diagnostic-span-start-col span) 0)
    (> (compiler-diagnostic-span-end-line span) 0)
    (> (compiler-diagnostic-span-end-col span) 0)
    (compiler-diagnostic-position-before-or-equal?
      (compiler-diagnostic-span-start-line span)
      (compiler-diagnostic-span-start-col span)
      (compiler-diagnostic-span-end-line span)
      (compiler-diagnostic-span-end-col span))))

(define (compiler-diagnostic-span-empty?
  [span : (& span CompilerDiagnosticSpan)]) : bool
  (and
    (=
      (compiler-diagnostic-span-start-line span)
      (compiler-diagnostic-span-end-line span))
    (=
      (compiler-diagnostic-span-start-col span)
      (compiler-diagnostic-span-end-col span))))

(define (compiler-diagnostic-edit-effective-path
  [diagnostic-path : String]
  [edit : CompilerDiagnosticTextEdit])
  (:cold) : String
  (string.copy (compiler-diagnostic-edit-path-or (& diagnostic-path) (& edit))))

(define (compiler-diagnostic-edit-path-or
  [diagnostic-path : (& path str)]
  [edit : (& path CompilerDiagnosticTextEdit)]) : (& path str)
  (if (string.eq (& edit.span.path) "")
    diagnostic-path
    (& edit.span.path)))

(define (compiler-diagnostic-edit-overlaps?
  [diagnostic-path : (& path str)]
  [left : (& path CompilerDiagnosticTextEdit)]
  [right : (& path CompilerDiagnosticTextEdit)])
  (:cold) : bool
  (let
    [same-path : bool
      (string.eq
        (compiler-diagnostic-edit-path-or diagnostic-path left)
        (compiler-diagnostic-edit-path-or diagnostic-path right))]
    [left-before-right : bool
      (compiler-diagnostic-position-before-or-equal?
        (compiler-diagnostic-span-end-line (& left.span))
        (compiler-diagnostic-span-end-col (& left.span))
        (compiler-diagnostic-span-start-line (& right.span))
        (compiler-diagnostic-span-start-col (& right.span)))]
    [right-before-left : bool
      (compiler-diagnostic-position-before-or-equal?
        (compiler-diagnostic-span-end-line (& right.span))
        (compiler-diagnostic-span-end-col (& right.span))
        (compiler-diagnostic-span-start-line (& left.span))
        (compiler-diagnostic-span-start-col (& left.span)))]
    [same-empty-position : bool
      (and
        (compiler-diagnostic-span-empty? (& left.span))
        (compiler-diagnostic-span-empty? (& right.span))
        (=
          (compiler-diagnostic-span-start-line (& left.span))
          (compiler-diagnostic-span-start-line (& right.span)))
        (=
          (compiler-diagnostic-span-start-col (& left.span))
          (compiler-diagnostic-span-start-col (& right.span))))]
    (and
      same-path
      (or same-empty-position (not (or left-before-right right-before-left))))))

;; Scans the suffix after `start`.
(define (compiler-diagnostic-edit-overlaps-rest?
  [diagnostic-path : (& path str)]
  [edit : (& path CompilerDiagnosticTextEdit)]
  [edits : (& path CompilerDiagnosticTextEditSeq)]
  [start : i64])
  (:cold) : bool
  (let
    [cursor : i64 start]
    [found : bool false]
    (while (and (not found) (< cursor edits.len))
      (if (compiler-diagnostic-edit-overlaps?
        diagnostic-path
        edit
        (& (array-ref edits.slots cursor)))
        (set! found true)
        unit)
      (+= cursor 1))
    found))

(define (compiler-diagnostic-edit-list-valid?
  [diagnostic-path : (& path str)]
  [edits : (& path CompilerDiagnosticTextEditSeq)])
  (:cold) : bool
  (let
    [index : i64 0]
    [ok : bool true]
    (while (and ok (< index edits.len))
      (if (and
        (compiler-diagnostic-span-valid-for-edit?
          (& (array-ref edits.slots index).span))
        (not
          (compiler-diagnostic-edit-overlaps-rest?
            diagnostic-path
            (& (array-ref edits.slots index))
            edits
            (+ index 1))))
        unit
        (set! ok false))
      (+= index 1))
    ok))

(define (compiler-diagnostic-fix-valid-ref?
  [diagnostic-path : (& path str)]
  [fix : (& path CompilerDiagnosticFix)]) : bool
  (and
    (> (string.string-length (& fix.title)) 0)
    (> fix.edits.len 0)
    (compiler-diagnostic-edit-list-valid? diagnostic-path (& fix.edits))))

(define (compiler-diagnostic-fix-valid?
  [diagnostic-path : String]
  [fix : CompilerDiagnosticFix]) : bool
  (compiler-diagnostic-fix-valid-ref? (& diagnostic-path) (& fix)))

;; Where SPAN lies in a text, named TEXT-PATH or left pathless, that is made of
;; a head of HEAD-LINES lines followed by a tail. A span starting in the head
;; takes HEAD-PATH, and a later span takes TAIL-PATH with its lines counted from
;; the tail's first line. A span in any other file is left alone. With no head
;; lines this only renames the text.
(define (compiler-diagnostic-span-split-at-line
  [span : CompilerDiagnosticSpan]
  [text-path : (& text-path str)]
  [head-lines : i64]
  [head-path : (& head-path str)]
  [tail-path : (& tail-path str)])
  (:cold) : CompilerDiagnosticSpan
  (let
    [start-line : i64 (compiler-diagnostic-span-start-line span)]
    [path : String (compiler-diagnostic-span-path span)]
    (cond
      [(not (or (string.eq path "") (string.eq path text-path))) span]
      [(> start-line head-lines)
        (CompilerDiagnosticSpan
          (string.copy tail-path)
          (- start-line head-lines)
          (compiler-diagnostic-span-start-col span)
          (- (compiler-diagnostic-span-end-line span) head-lines)
          (compiler-diagnostic-span-end-col span))]
      [else
        (CompilerDiagnosticSpan
          (string.copy head-path)
          start-line
          (compiler-diagnostic-span-start-col span)
          (compiler-diagnostic-span-end-line span)
          (compiler-diagnostic-span-end-col span))])))

(define (compiler-diagnostic-split-text-edit
  [edit : CompilerDiagnosticTextEdit]
  [text-path : (& text-path str)]
  [head-lines : i64]
  [head-path : (& head-path str)]
  [tail-path : (& tail-path str)])
  (:cold) : CompilerDiagnosticTextEdit
  (CompilerDiagnosticTextEdit
    (compiler-diagnostic-span-split-at-line
      edit.span
      text-path
      head-lines
      head-path
      tail-path)
    edit.replacement))

(define (compiler-diagnostic-split-text-edit-list
  [edits : CompilerDiagnosticTextEditSeq]
  [text-path : (& text-path str)]
  [head-lines : i64]
  [head-path : (& head-path str)]
  [tail-path : (& tail-path str)])
  (:cold) : CompilerDiagnosticTextEditSeq
  (let
    [count : i64 edits.len]
    [src : (__tl_dyn-array CompilerDiagnosticTextEdit) edits.slots]
    [dst : (__tl_dyn-array CompilerDiagnosticTextEdit)
      (__tl_make-array CompilerDiagnosticTextEdit count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst index)
        (compiler-diagnostic-split-text-edit
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data src) index)))
          text-path
          head-lines
          head-path
          tail-path)))
    (CompilerDiagnosticTextEditSeq dst count)))

(define (compiler-diagnostic-split-fix-list
  [fixes : CompilerDiagnosticFixSeq]
  [text-path : (& text-path str)]
  [head-lines : i64]
  [head-path : (& head-path str)]
  [tail-path : (& tail-path str)])
  (:cold) : CompilerDiagnosticFixSeq
  (let
    [count : i64 fixes.len]
    [src : (__tl_dyn-array CompilerDiagnosticFix) fixes.slots]
    [dst : (__tl_dyn-array CompilerDiagnosticFix)
      (__tl_make-array CompilerDiagnosticFix count)]
    (for [index (iterator.range 0 count)]
      (let
        [fix : CompilerDiagnosticFix
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data src) index)))]
        (set!
          (array-ref dst index)
          (CompilerDiagnosticFix
            fix.title
            fix.applicability
            (compiler-diagnostic-split-text-edit-list
              fix.edits
              text-path
              head-lines
              head-path
              tail-path)))))
    (CompilerDiagnosticFixSeq dst count)))

(define compiler-error-budget-default : i64
  50)

;; The accepted `--max-errors` range; there is deliberately no unlimited value.
(define compiler-error-budget-max : i64
  1000000)

;; One compiled root's error budget. The cell lives with its compiler job:
;; `limit` is the job's configured `--max-errors`, and each root starts again
;; with its own `budget`. A budget of -1 (a semantic query, or a job no root
;; has begun) never trips. `unchecked` stays -1 unless typecheck stopped early.
(defstruct CompilerErrorBudgetData
  (limit i64)
  (budget i64)
  (remaining i64)
  (suppressed i64)
  (unchecked i64))

(defstruct CompilerErrorBudget
  (address i64))

(define (compiler-error-budget-new) : CompilerErrorBudget
  (let
    [cell : (__tl_dyn-array CompilerErrorBudgetData)
      (__tl_make-array CompilerErrorBudgetData 1)]
    (set!
      (array-ref cell 0)
      (CompilerErrorBudgetData compiler-error-budget-default -1 -1 0 -1))
    (CompilerErrorBudget
      (cast
        (unsafe
          (ptr->int
            (ptr-cast (__tl_array-data cell) : (Ptr CompilerErrorBudgetData))))
        : i64))))

(define (compiler-error-budget-data [budget : CompilerErrorBudget]) : CompilerErrorBudgetData
  (unsafe
    (ptr-read
      (int->ptr (cast budget.address : u64) : (Ptr CompilerErrorBudgetData)))))

(define (compiler-error-budget-data-set!
  [budget : CompilerErrorBudget]
  [data : CompilerErrorBudgetData]) : unit
  (unsafe
    (ptr-write!
      (int->ptr (cast budget.address : u64) : (MutPtr CompilerErrorBudgetData))
      data)))

(define (compiler-error-budget-limit [budget : CompilerErrorBudget]) : i64
  (compiler-error-budget-data budget).limit)

(define (compiler-error-budget-set-limit!
  [budget : CompilerErrorBudget]
  [limit : i64]) : unit
  (let
    [data : CompilerErrorBudgetData (compiler-error-budget-data budget)]
    (set! data.limit limit)
    (compiler-error-budget-data-set! budget data)))

;; Start a root with `root-budget` errors, before it parses anything.
(define (compiler-error-budget-begin!
  [budget : CompilerErrorBudget]
  [root-budget : i64]) : unit
  (compiler-error-budget-data-set!
    budget
    (CompilerErrorBudgetData
      (compiler-error-budget-limit budget)
      root-budget
      root-budget
      0
      -1)))

;; Count one reported error; true when that spent the budget.
(define (compiler-error-budget-spend! [budget : CompilerErrorBudget]) : bool
  (let
    [data : CompilerErrorBudgetData (compiler-error-budget-data budget)]
    (if (<= data.remaining 0)
      false
      (begin
        (set! data.remaining (- data.remaining 1))
        (compiler-error-budget-data-set! budget data)
        (= data.remaining 0)))))

(define (compiler-error-budget-note-suppressed! [budget : CompilerErrorBudget]) : unit
  (let
    [data : CompilerErrorBudgetData (compiler-error-budget-data budget)]
    (set! data.suppressed (+ data.suppressed 1))
    (compiler-error-budget-data-set! budget data)))

(define (compiler-error-budget-trip!
  [budget : CompilerErrorBudget]
  [unchecked : i64]) : unit
  (let
    [data : CompilerErrorBudgetData (compiler-error-budget-data budget)]
    (set! data.unchecked unchecked)
    (compiler-error-budget-data-set! budget data)))

(define (compiler-error-budget-suppressed [budget : CompilerErrorBudget]) : i64
  (compiler-error-budget-data budget).suppressed)

(define (compiler-error-budget-unchecked [budget : CompilerErrorBudget]) : i64
  (compiler-error-budget-data budget).unchecked)

(define (compiler-diagnostic-budget-summary-new [message : String])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-new
    message
    CompilerDiagnosticError
    (CompilerDiagnosticSomeString "E0900")
    (CompilerDiagnosticSomeString "driver")
    (CompilerDiagnosticSpan "" 0 0 0 0)
    (CompilerDiagnosticSomeString
      "fix the errors above, or raise the limit with --max-errors <N> (1 to 1000000)")
    (compiler-diagnostic-label-list-empty)
    (compiler-diagnostic-note-list-empty)))

(define (compiler-diagnostic-parse-budget-summary [reported : i64])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-budget-summary-new
    (str_cat.str-cat
      "aborting after "
      (string.int->string reported)
      " errors; the rest of the file was not parsed")))

;; The trailer of a root whose budget left declarations unreported.
(define (compiler-diagnostic-typecheck-budget-summary
  [budget : CompilerErrorBudget])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-budget-summary-new
    (str_cat.str-cat
      "aborting after "
      (string.int->string (compiler-error-budget-data budget).budget)
      " errors; "
      (string.int->string (compiler-error-budget-unchecked budget))
      " later declarations were not checked")))

;; Apply a root's budget once to its source-ordered `diagnostics`: keep the
;; first `budget` errors and end with the E0900 trailer when anything was left
;; out. Each dropped error counts as one more unchecked declaration. Exactly
;; `budget` errors with nothing left out end without a trailer.
(define (compiler-error-budget-apply!
  [budget : CompilerErrorBudget]
  [diagnostics : (&mut diagnostics CompilerDiagnosticList)])
  (:cold) : unit
  (let
    [data : CompilerErrorBudgetData (compiler-error-budget-data budget)]
    [dropped : i64 (- diagnostics.len data.budget)]
    (when
      (and (>= data.budget 0) (or (> dropped 0) (>= data.unchecked 0)))
      (when
        (> dropped 0)
        (set! diagnostics.len data.budget)
        (compiler-error-budget-trip!
          budget
          (+
            dropped
            (if (< data.unchecked 0)
              0
              data.unchecked))))
      (compiler-diagnostic-list-push!
        diagnostics
        (compiler-diagnostic-typecheck-budget-summary budget)))))

(define (compiler-diagnostic-budget-summary? [diag : (& CompilerDiagnostic)]) : bool
  (match (& diag.code)
    [(CompilerDiagnosticSomeString code) (string.eq code "E0900")]
    [CompilerDiagnosticNoString false]))

(define (compiler-diagnostic-simple
  [path : String]
  [line : i64]
  [col : i64]
  [message : String]) : CompilerDiagnostic
  (compiler-diagnostic-new
    message
    CompilerDiagnosticError
    CompilerDiagnosticNoString
    CompilerDiagnosticNoString
    (CompilerDiagnosticSpan path line col line col)
    CompilerDiagnosticNoString
    (compiler-diagnostic-label-list-empty)
    (compiler-diagnostic-note-list-empty)))

(define (compiler-diagnostic-from-span
  [path : String]
  [span : token.SourceSpan]
  [message : String])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-new
    message
    CompilerDiagnosticError
    CompilerDiagnosticNoString
    CompilerDiagnosticNoString
    (CompilerDiagnosticSpan
      path
      (token.span-start-line span)
      (token.span-start-col span)
      (token.span-end-line span)
      (token.span-end-col span))
    CompilerDiagnosticNoString
    (compiler-diagnostic-label-list-empty)
    (compiler-diagnostic-note-list-empty)))

(define (compiler-diagnostic-from-ast-span
  [path : String]
  [span : ast.AstSourceSpan]
  [message : String]) : CompilerDiagnostic
  (compiler-diagnostic-new
    message
    CompilerDiagnosticError
    CompilerDiagnosticNoString
    CompilerDiagnosticNoString
    (CompilerDiagnosticSpan
      path
      (ast.ast-source-span-start-line span)
      (ast.ast-source-span-start-col span)
      (ast.ast-source-span-end-line span)
      (ast.ast-source-span-end-col span))
    CompilerDiagnosticNoString
    (compiler-diagnostic-label-list-empty)
    (compiler-diagnostic-note-list-empty)))

;; Coded by the error's kind.
(define (compiler-diagnostic-from-source-error
  [path : String]
  [err : token.SourceError])
  (:cold) : CompilerDiagnostic
  (let
    [kind : CompilerParseKind
      (compiler-diagnostic-parse-kind-of-source-error err.kind)]
    [diag : CompilerDiagnostic
      (compiler-diagnostic-from-span path err.span err.message)]
    (compiler-diagnostic-with-code
      (& diag)
      (compiler-diagnostic-code-for-parse-kind kind))))

(define (compiler-diagnostic-at-start [path : String] [message : String]) : CompilerDiagnostic
  (compiler-diagnostic-simple path 1 1 message))

(define (compiler-diagnostic-with-path
  [diag : (& CompilerDiagnostic)]
  [path : (& str)])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (CompilerDiagnosticSpan
      (string.copy path)
      (compiler-diagnostic-line diag)
      (compiler-diagnostic-col diag)
      (compiler-diagnostic-end-line diag)
      (compiler-diagnostic-end-col diag))
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-split-fix-list
      (compiler-diagnostic-fixes diag)
      ""
      0
      path
      path)))

(define (compiler-diagnostic-split-label-list
  [labels : (& CompilerDiagnosticLabelList)]
  [text-path : (& text-path str)]
  [head-lines : i64]
  [head-path : (& head-path str)]
  [tail-path : (& tail-path str)])
  (:cold) : CompilerDiagnosticLabelList
  (let
    [count : i64 labels.len]
    [dst : (__tl_dyn-array CompilerDiagnosticLabel)
      (__tl_make-array CompilerDiagnosticLabel count)]
    (for [index (iterator.range 0 count)]
      (let
        [entry : CompilerDiagnosticLabel
          (compiler-diagnostic-label-list-get labels index)]
        (set!
          (array-ref dst index)
          (CompilerDiagnosticLabel
            (compiler-diagnostic-span-split-at-line
              entry.span
              text-path
              head-lines
              head-path
              tail-path)
            entry.label
            entry.macro-name))))
    (CompilerDiagnosticLabelList dst count)))

;; A diagnostic located in a text made of a head of HEAD-LINES lines followed
;; by a tail, relocated span by span with
;; `compiler-diagnostic-span-split-at-line`: the primary span, the secondary
;; spans and the fix edits.
(define (compiler-diagnostic-split-at-line
  [diag : (& CompilerDiagnostic)]
  [text-path : (& str)]
  [head-lines : i64]
  [head-path : (& str)]
  [tail-path : (& str)])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-span-split-at-line
      (compiler-diagnostic-primary-span diag)
      text-path
      head-lines
      head-path
      tail-path)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-split-label-list
      (& (compiler-diagnostic-secondary-spans diag))
      text-path
      head-lines
      head-path
      tail-path)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-split-fix-list
      (compiler-diagnostic-fixes diag)
      text-path
      head-lines
      head-path
      tail-path)))

(define (compiler-diagnostic-with-fallback-path
  [diag : CompilerDiagnostic]
  [path : String])
  (:cold) : CompilerDiagnostic
  (if (and
    (not (string.eq path ""))
    (string.eq (compiler-diagnostic-path diag) ""))
    (compiler-diagnostic-with-path (& diag) (& path))
    diag))

(define (compiler-diagnostic-with-level
  [diag : (& CompilerDiagnostic)]
  [level : CompilerDiagnosticLevel])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    level
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-with-code
  [diag : (& CompilerDiagnostic)]
  [code : String]) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (CompilerDiagnosticSomeString code)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-with-category
  [diag : (& CompilerDiagnostic)]
  [category : String]) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (CompilerDiagnosticSomeString category)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-with-help
  [diag : (& CompilerDiagnostic)]
  [help : String])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (CompilerDiagnosticSomeString help)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-with-secondary
  [diag : (& CompilerDiagnostic)]
  [span : CompilerDiagnosticSpan]
  [label : CompilerDiagnosticMaybeString])
  (:cold) : CompilerDiagnostic
  (compiler-diagnostic-with-label
    diag
    (CompilerDiagnosticLabel span label CompilerDiagnosticNoString)))

(define (compiler-diagnostic-with-label
  [diag : (& CompilerDiagnostic)]
  [entry : CompilerDiagnosticLabel])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-label-list-prepend
      entry
      (compiler-diagnostic-secondary-spans diag))
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-maybe-string-eq?
  [left : (& CompilerDiagnosticMaybeString)]
  [right : (& CompilerDiagnosticMaybeString)]) : bool
  (match left
    [CompilerDiagnosticNoString
      (match right
        [CompilerDiagnosticNoString true]
        [(CompilerDiagnosticSomeString _) false])]
    [(CompilerDiagnosticSomeString left-text)
      (match right
        [(CompilerDiagnosticSomeString right-text)
          (string.eq left-text right-text)]
        [CompilerDiagnosticNoString false])]))

(define (compiler-diagnostic-span-eq?
  [left : (& left CompilerDiagnosticSpan)]
  [right : (& right CompilerDiagnosticSpan)]) : bool
  (and
    (string.eq left.path right.path)
    (= left.start-line right.start-line)
    (= left.start-col right.start-col)
    (= left.end-line right.end-line)
    (= left.end-col right.end-col)))

(define (compiler-diagnostic-secondary-present?
  [diag : (& diag CompilerDiagnostic)]
  [span : (& span CompilerDiagnosticSpan)]
  [label : (& CompilerDiagnosticMaybeString)])
  (:cold) : bool
  (let
    [labels : CompilerDiagnosticLabelList
      (compiler-diagnostic-secondary-spans diag)]
    [count : i64 (compiler-diagnostic-label-list-count labels)]
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index count))
      (let
        [entry : CompilerDiagnosticLabel
          (compiler-diagnostic-label-list-get labels index)]
        [entry-span : CompilerDiagnosticSpan entry.span]
        (if (and
          (compiler-diagnostic-span-eq? (& entry-span) (& span))
          (compiler-diagnostic-maybe-string-eq? (& entry.label) label))
          (set! found true)
          unit)
        (+= index 1)))
    found))

(define (compiler-diagnostic-with-secondary-if-new
  [diag : CompilerDiagnostic]
  [span : (& CompilerDiagnosticSpan)]
  [label : (& CompilerDiagnosticMaybeString)])
  (:cold) : CompilerDiagnostic
  (if (compiler-diagnostic-secondary-present? diag span label)
    diag
    (compiler-diagnostic-with-secondary
      (& diag)
      (compiler-diagnostic-copy-span span)
      (compiler-diagnostic-copy-maybe-string label))))

(define (compiler-diagnostic-with-macro-secondary-if-new
  [diag : CompilerDiagnostic]
  [span : (& CompilerDiagnosticSpan)]
  [label : (& CompilerDiagnosticMaybeString)]
  [macro-name : String]) : CompilerDiagnostic
  (if (compiler-diagnostic-secondary-present? diag span label)
    diag
    (compiler-diagnostic-with-label
      (& diag)
      (CompilerDiagnosticLabel
        (compiler-diagnostic-copy-span span)
        (compiler-diagnostic-copy-maybe-string-ref label)
        (CompilerDiagnosticSomeString macro-name)))))

(define (compiler-diagnostic-with-note
  [diag : CompilerDiagnostic]
  [note : String])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-note-list-prepend
      note
      (compiler-diagnostic-notes diag))
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-with-primary-span
  [diag : (& CompilerDiagnostic)]
  [span : CompilerDiagnosticSpan])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    span
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

;; Reuse a diagnostic's location (path/line/col) with a new message. Used by the
;;
;; backend to stamp an error message onto a function's source span.
(define (compiler-diagnostic-with-message
  [diag : (& CompilerDiagnostic)]
  [message : String])
  (:cold) : CompilerDiagnostic
  (CompilerDiagnostic
    message
    (compiler-diagnostic-level diag)
    (compiler-diagnostic-code diag)
    (compiler-diagnostic-category diag)
    (compiler-diagnostic-primary-span diag)
    (compiler-diagnostic-help diag)
    (compiler-diagnostic-secondary-spans diag)
    (compiler-diagnostic-notes diag)
    (compiler-diagnostic-fixes diag)))

(define (compiler-diagnostic-text-edit-new
  [span : CompilerDiagnosticSpan]
  [replacement : String]) : CompilerDiagnosticTextEdit
  (CompilerDiagnosticTextEdit span replacement))

(define (compiler-diagnostic-text-edit-single
  [edit : CompilerDiagnosticTextEdit])
  (:cold) : CompilerDiagnosticTextEditSeq
  (let
    [slots : (__tl_dyn-array CompilerDiagnosticTextEdit)
      (__tl_make-array CompilerDiagnosticTextEdit 1)]
    (set! (array-ref slots 0) edit)
    (CompilerDiagnosticTextEditSeq slots 1)))

(define (compiler-diagnostic-fix-new
  [title : String]
  [applicability : CompilerDiagnosticApplicability]
  [edits : CompilerDiagnosticTextEditSeq]) : CompilerDiagnosticFix
  (CompilerDiagnosticFix title applicability edits))

;; Copies into a right-sized array rather than appending in place: `with-fix` is
;; a persistent update, so the source diagnostic must keep its own fix list.
(define (compiler-diagnostic-fix-prepend
  [fix : CompilerDiagnosticFix]
  [fixes : CompilerDiagnosticFixSeq])
  (:cold) : CompilerDiagnosticFixSeq
  (let
    [count : i64 fixes.len]
    [src : (__tl_dyn-array CompilerDiagnosticFix) fixes.slots]
    [dst : (__tl_dyn-array CompilerDiagnosticFix)
      (__tl_make-array CompilerDiagnosticFix (+ count 1))]
    (set! (array-ref dst 0) fix)
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst (+ index 1))
        (owned_view.compiler-owned-element-view src index)))
    (CompilerDiagnosticFixSeq dst (+ count 1))))

;; Fix attachment is the validation boundary: generated/unknown 0:0 spans,
;; reversed spans, empty edit sets, and overlapping half-open edits are not
;; admitted to the diagnostic. Empty paths inherit the primary source path.
(define (compiler-diagnostic-with-fix
  [diag : CompilerDiagnostic]
  [fix : (& CompilerDiagnosticFix)])
  (:cold) : CompilerDiagnostic
  (if (compiler-diagnostic-fix-valid-ref?
    (& (compiler-diagnostic-path diag))
    fix)
    (CompilerDiagnostic
      (compiler-diagnostic-message diag)
      (compiler-diagnostic-level diag)
      (compiler-diagnostic-code diag)
      (compiler-diagnostic-category diag)
      (compiler-diagnostic-primary-span diag)
      (compiler-diagnostic-help diag)
      (compiler-diagnostic-secondary-spans diag)
      (compiler-diagnostic-notes diag)
      (compiler-diagnostic-fix-prepend
        (clone-compiler-diagnostic-fix fix)
        (compiler-diagnostic-fixes diag)))
    diag))

(define (compiler-diagnostic-render-notes
  [notes : (& CompilerDiagnosticNoteList)]) : String
  (let
    [count : i64 (compiler-diagnostic-note-list-count notes)]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [index (iterator.range 0 count)]
      (text_buf.append! out "\nnote: ")
      (text_buf.append! out (compiler-diagnostic-note-list-get notes index)))
    (text_buf.render out)))

(define (compiler-diagnostic-render-flat-secondary
  [primary-path : (& str)]
  [entry : CompilerDiagnosticLabel]) : String
  (let
    [span : CompilerDiagnosticSpan entry.span]
    [path : String (compiler-diagnostic-span-path (& span))]
    [label : String
      (match entry.label
        [(CompilerDiagnosticSomeString text) text]
        [(CompilerDiagnosticNoString) "related location"])]
    (str_cat.str-cat
      "\nrelated: "
      (if (string.eq path "")
        (string.copy primary-path)
        path)
      ":"
      (string.int->string (compiler-diagnostic-span-start-line (& span)))
      ":"
      (string.int->string (compiler-diagnostic-span-start-col (& span)))
      ": "
      label)))

(define (compiler-diagnostic-render-flat-secondaries
  [primary-path : String]
  [labels : (& CompilerDiagnosticLabelList)])
  (:cold) : String
  (let
    [count : i64 (compiler-diagnostic-label-list-count labels)]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [index (iterator.range 0 count)]
      (text_buf.append!
        out
        (compiler-diagnostic-render-flat-secondary
          (& primary-path)
          (compiler-diagnostic-label-list-get labels index))))
    (text_buf.render out)))

(define (compiler-diagnostic-render [diag : (& diag CompilerDiagnostic)])
  (:cold) : String
  (str_cat.str-cat
    (compiler-diagnostic-path diag)
    ":"
    (string.int->string (compiler-diagnostic-line diag))
    ":"
    (string.int->string (compiler-diagnostic-col diag))
    ": "
    (compiler-diagnostic-message diag)
    (compiler-diagnostic-render-flat-secondaries
      (compiler-diagnostic-path diag)
      (& (compiler-diagnostic-secondary-spans diag)))
    (compiler-diagnostic-render-notes (& (compiler-diagnostic-notes diag)))))

(define (compiler-diagnostic-level-render [level : CompilerDiagnosticLevel]) : String
  (match level
    [(CompilerDiagnosticError) "error"]
    [(CompilerDiagnosticWarning) "warning"]
    [(CompilerDiagnosticNote) "note"]))

(define (compiler-diagnostic-repeat [chunk : (& str)] [count : i64])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [idx (iterator.range 0 count)]
      (text_buf.append! out (string.copy chunk)))
    (text_buf.render out)))

(define (compiler-diagnostic-line-gutter [line : i64])
  (:cold) : String
  (let
    [line-text : String (string.int->string line)]
    (if (< line 10)
      (str_cat.str-cat " " line-text)
      line-text)))

(define (compiler-diagnostic-blank-gutter [line : i64])
  (:cold) : String
  (compiler-diagnostic-repeat
    " "
    (string.string-length (compiler-diagnostic-line-gutter line))))

(define (compiler-diagnostic-column-padding [col : i64]) : i64
  (if (> col 1)
    (- col 1)
    0))

;; Byte `idx` of `line-text` continues a UTF-8 character, so it takes no column
;; of its own when the line is drawn.
(define (compiler-diagnostic-continuation-byte-at?
  [line-text : (& str)]
  [idx : i64]) : bool
  (and
    (>= idx 0)
    (< idx (string.string-length line-text))
    (= (bit-and (cast (string.string-ref line-text idx) : i64) 192) 128)))

;; The caret line's lead-in up to 1-based byte column `col` of `line-text`,
;; drawn as the terminal draws the line: a tab stays a tab and each UTF-8
;; character is one space (continuation bytes add none). Columns past the end
;; of the line are one space each. Reported columns stay byte columns.
(define (compiler-diagnostic-caret-padding [line-text : (& str)] [col : i64])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [length : i64 (string.string-length line-text)]
    (for [idx (iterator.range 0 (compiler-diagnostic-column-padding col))]
      (cond
        [(and (< idx length) (= (string.string-ref line-text idx) '\t'))
          (text_buf.append! out "\t")]
        [(compiler-diagnostic-continuation-byte-at? line-text idx) unit]
        [else (text_buf.append! out " ")]))
    (text_buf.render out)))

;; Carets under a one-line span: one per UTF-8 character of `line-text` it
;; covers (continuation bytes add none), at least one. A span over several
;; lines marks only its start.
(define (compiler-diagnostic-span-width
  [span : (& span CompilerDiagnosticSpan)]
  [line-text : (& str)]) : i64
  (if (=
    (compiler-diagnostic-span-start-line span)
    (compiler-diagnostic-span-end-line span))
    (let
      [width : i64 0]
      (for [idx
        (iterator.range
          (- (compiler-diagnostic-span-start-col span) 1)
          (- (compiler-diagnostic-span-end-col span) 1))]
        (unless
          (compiler-diagnostic-continuation-byte-at? line-text idx)
          (+= width 1)))
      (if (> width 0)
        width
        1))
    1))

;; A diagnostic's source text with the byte offset at which each of its lines
;; starts, found in one pass. Rendering any number of snippets against it then
;; costs that pass plus a substring per snippet, where scanning from byte 0 for
;; every snippet made k diagnostics cost k passes over the file (#7895).
;;
;; Lines are numbered from 1 and split by the shared line-terminator rule
;; (`source_text.source-text-line-break-end?`): `\r\n`, a lone `\r` and `\n` each
;; end one line, and a line's text excludes its terminator. There is always one
;; more line than there are terminators, so the empty text has one empty line
;; and a text ending in a terminator has an empty last line.
(defstruct CompilerDiagnosticSource
  (text String)
  (line-starts (__tl_dyn-array i64))
  (lines i64))

(define (compiler-diagnostic-source-index [text : String])
  (:cold) : CompilerDiagnosticSource
  (let
    [starts : (__tl_dyn-array i64) (source_text.source-text-line-starts text)]
    [lines : i64 (array-length starts)]
    (CompilerDiagnosticSource text starts lines)))

(define (compiler-diagnostic-source-line
  [source : (& source CompilerDiagnosticSource)]
  [target-line : i64]) : CompilerDiagnosticMaybeString
  (if (or (< target-line 1) (> target-line source.lines))
    CompilerDiagnosticNoString
    (let
      [start : i64 (array-ref source.line-starts (- target-line 1))]
      [end : i64 (source_text.line-end source.text start)]
      (CompilerDiagnosticSomeString
        (string.substring source.text start (- end start))))))

(define (compiler-diagnostic-render-header
  [diag : (& diag CompilerDiagnostic)]
  [level : CompilerDiagnosticLevel]
  [code : (& CompilerDiagnosticMaybeString)]) : String
  (let
    [level-text : String
      (user_config.user-config-colour-label
        (compiler-diagnostic-level-render level)
        (&
          (match level
            [(CompilerDiagnosticError) "[31m"]
            [(CompilerDiagnosticWarning) "[33m"]
            [(CompilerDiagnosticNote) "[36m"])))]
    (match code
      [(CompilerDiagnosticSomeString code-text)
        (str_cat.str-cat
          level-text
          "["
          (string.copy code-text)
          "]: "
          (compiler-diagnostic-message diag)
          "\n")]
      [CompilerDiagnosticNoString
        (str_cat.str-cat
          level-text
          ": "
          (str_cat.str-cat (compiler-diagnostic-message diag) "\n"))])))

(define (compiler-diagnostic-render-span-location-with-fallback
  [fallback-path : (& str)]
  [span : (& CompilerDiagnosticSpan)])
  (:cold) : String
  (let
    [path : String (compiler-diagnostic-span-path span)]
    [display-path : String
      (if (string.eq path "")
        (string.copy fallback-path)
        path)]
    (str_cat.str-cat
      "  --> "
      display-path
      ":"
      (string.int->string (compiler-diagnostic-span-start-line span))
      ":"
      (string.int->string (compiler-diagnostic-span-start-col span))
      "\n")))

(define (compiler-diagnostic-render-span-location
  [span : (& CompilerDiagnosticSpan)])
  (:cold) : String
  (compiler-diagnostic-render-span-location-with-fallback "" span))

(define (compiler-diagnostic-render-location
  [diag : (& diag CompilerDiagnostic)])
  (:cold) : String
  (let
    [span : CompilerDiagnosticSpan (compiler-diagnostic-primary-span diag)]
    (compiler-diagnostic-render-span-location (& span))))

(define (compiler-diagnostic-render-label-suffix
  [label : (& CompilerDiagnosticMaybeString)]) : String
  (match label
    [(CompilerDiagnosticSomeString text) (str_cat.str-cat-scoped " " text)]
    [CompilerDiagnosticNoString ""]))

(define (compiler-diagnostic-render-source-snippet
  [span : (& span CompilerDiagnosticSpan)]
  [source : (& source CompilerDiagnosticSource)]
  [label-suffix : (& label-suffix str)])
  (:cold) : String
  (match (compiler-diagnostic-source-line
    source
    (compiler-diagnostic-span-start-line span))
    [(CompilerDiagnosticSomeString line-text)
      (let
        [line : i64 (compiler-diagnostic-span-start-line span)]
        [gutter : String (compiler-diagnostic-line-gutter line)]
        [blank : String (compiler-diagnostic-blank-gutter line)]
        [padding : String
          (compiler-diagnostic-caret-padding
            (& line-text)
            (compiler-diagnostic-span-start-col span))]
        [underline : String
          (compiler-diagnostic-repeat
            "^"
            (compiler-diagnostic-span-width span (& line-text)))]
        (str_cat.str-cat
          (str_cat.str-cat gutter " | " (str_cat.str-cat line-text "\n"))
          (str_cat.str-cat
            blank
            " | "
            padding
            underline
            (string.copy label-suffix)
            "\n")))]
    [CompilerDiagnosticNoString ""]))

(define (compiler-diagnostic-render-secondary-label-only
  [label : (& CompilerDiagnosticMaybeString)]) : String
  (match label
    [(CompilerDiagnosticSomeString text)
      (str_cat.str-cat-scoped "   = label: " text "\n")]
    [CompilerDiagnosticNoString ""]))

(define (compiler-diagnostic-render-secondary-span
  [primary-path : (& primary-path str)]
  [source : (& source CompilerDiagnosticSource)]
  [source-path : (& str)]
  [entry : CompilerDiagnosticLabel]) : String
  (let
    [span : CompilerDiagnosticSpan entry.span]
    [label : CompilerDiagnosticMaybeString entry.label]
    [path : String (compiler-diagnostic-span-path span)]
    [snippet : String
      (if (and
        (if (string.eq path "")
          (string.eq primary-path source-path)
          (string.eq path source-path))
        (not (string.eq source.text "")))
        (compiler-diagnostic-render-source-snippet
          span
          source
          (& (compiler-diagnostic-render-label-suffix (& label))))
        "")]
    (str_cat.str-cat
      (compiler-diagnostic-render-span-location-with-fallback
        primary-path
        (& span))
      "   |\n"
      (if (string.eq snippet "")
        (compiler-diagnostic-render-secondary-label-only (& label))
        snippet))))

(define (compiler-diagnostic-render-secondary-spans
  [primary-path : (& str)]
  [source : (& source CompilerDiagnosticSource)]
  [labels : (& CompilerDiagnosticLabelList)])
  (:cold) : String
  (let
    [count : i64 (compiler-diagnostic-label-list-count labels)]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [index (iterator.range 0 count)]
      (text_buf.append!
        out
        (compiler-diagnostic-render-secondary-span
          primary-path
          source
          primary-path
          (compiler-diagnostic-label-list-get labels index))))
    (text_buf.render out)))

(define (compiler-diagnostic-render-help
  [help : (& CompilerDiagnosticMaybeString)]) : String
  (match help
    [(CompilerDiagnosticSomeString text)
      (str_cat.str-cat-scoped "   = help: " text "\n")]
    [CompilerDiagnosticNoString ""]))

(define (compiler-diagnostic-render-source-notes
  [notes : (& CompilerDiagnosticNoteList)]) : String
  (let
    [count : i64 (compiler-diagnostic-note-list-count notes)]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [index (iterator.range 0 count)]
      (text_buf.append! out "   = note: ")
      (text_buf.append! out (compiler-diagnostic-note-list-get notes index))
      (text_buf.append! out "\n"))
    (text_buf.render out)))

(define (compiler-diagnostic-render-indexed-source-with-labels
  [diag : (& diag CompilerDiagnostic)]
  [source : (& source CompilerDiagnosticSource)]
  [labels : String]) : String
  (when
    (compiler-diagnostic-budget-summary? diag)
    (return
      (str_cat.str-cat
        (compiler-diagnostic-render-header
          diag
          (compiler-diagnostic-level diag)
          (& diag.code))
        (compiler-diagnostic-render-help (& diag.help)))))
  (let
    [primary-span : CompilerDiagnosticSpan
      (compiler-diagnostic-primary-span diag)]
    [empty-label : String ""]
    (str_cat.str-cat
      (compiler-diagnostic-render-header
        diag
        (compiler-diagnostic-level diag)
        (& (compiler-diagnostic-code diag)))
      (compiler-diagnostic-render-location diag)
      "   |\n"
      (compiler-diagnostic-render-source-snippet
        primary-span
        source
        (& empty-label))
      labels
      (compiler-diagnostic-render-help (& (compiler-diagnostic-help diag)))
      (compiler-diagnostic-render-source-notes
        (& (compiler-diagnostic-notes diag))))))

(define (compiler-diagnostic-render-source
  [diag : CompilerDiagnostic]
  [source : String])
  (:cold) : String
  (let
    [indexed : CompilerDiagnosticSource
      (compiler-diagnostic-source-index source)]
    (compiler-diagnostic-render-indexed-source (& diag) (& indexed))))

;; `compiler-diagnostic-render-source` against a source already indexed, for
;; callers rendering several diagnostics against one text.
(define (compiler-diagnostic-render-indexed-source
  [diag : (& CompilerDiagnostic)]
  [source : (& source CompilerDiagnosticSource)])
  (:cold) : String
  (compiler-diagnostic-render-indexed-source-with-labels
    diag
    source
    (compiler-diagnostic-render-secondary-spans
      (& (compiler-diagnostic-path diag))
      source
      (& (compiler-diagnostic-secondary-spans diag)))))

;; The source texts a batch of diagnostics renders against. Each path is read
;; and line-indexed once, the first time a diagnostic names it, however many
;; diagnostics follow and in whatever order their files interleave (#7895). A
;; path that cannot be read is kept as the empty text, as a one-shot render
;; treats it.
(defstruct CompilerDiagnosticSources
  (paths (__tl_dyn-array String))
  (sources (__tl_dyn-array CompilerDiagnosticSource))
  (count i64))

(define (compiler-diagnostic-sources-new)
  (:cold) : CompilerDiagnosticSources
  (CompilerDiagnosticSources
    (__tl_make-array String 4)
    (__tl_make-array CompilerDiagnosticSource 4)
    0))

;; The slot holding `path`'s indexed text, reading and indexing it first when
;; no earlier diagnostic named it.
(define (compiler-diagnostic-sources-slot
  [sources : (&mut sources CompilerDiagnosticSources)]
  [path : String]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)])
  (:cold) : i64
  (let
    [slot : i64 0]
    [found : i64 (- 0 1)]
    (while (< slot sources.count)
      (if (string.eq (array-ref sources.paths slot) path)
        (begin
          (set! found slot)
          (set! slot sources.count))
        (+= slot 1)))
    (if (>= found 0)
      found
      (let
        [source : CompilerDiagnosticSource (read-source (& path))]
        (compiler-diagnostic-sources-add! sources path source)))))

(define (compiler-diagnostic-sources-add!
  [sources : (&mut CompilerDiagnosticSources)]
  [path : String]
  [source : CompilerDiagnosticSource]) : i64
  (if (= sources.count (array-length sources.paths))
    (let
      [capacity : i64 (* 2 (array-length sources.paths))]
      [paths : (__tl_dyn-array String) (__tl_make-array String capacity)]
      [texts : (__tl_dyn-array CompilerDiagnosticSource)
        (__tl_make-array CompilerDiagnosticSource capacity)]
      (for [index (iterator.range 0 sources.count)]
        (set!
          (array-ref paths index)
          (replace! (array-ref sources.paths index) ""))
        (set!
          (array-ref texts index)
          (replace!
            (array-ref sources.sources index)
            (compiler-diagnostic-source-unavailable))))
      (set! sources.paths paths)
      (set! sources.sources texts))
    unit)
  (set! (array-ref sources.sources sources.count) source)
  (set! (array-ref sources.paths sources.count) path)
  (+= sources.count 1)
  (- sources.count 1))

;; Serialize the native diagnostic while the producer's source and spans live.
;; The writer owns only one record at a time.
(define (diagnostic-json-optional
  [out : (&mut events.EventRecord)]
  [key : (& str)]
  [value : (& CompilerDiagnosticMaybeString)]) : unit
  (events.field out key)
  (match value
    [(CompilerDiagnosticNoString) (events.append out "null")]
    [(CompilerDiagnosticSomeString text) (events.json-quote out text)]))

(define (diagnostic-json-byte-offset
  [source : (& CompilerDiagnosticSource)]
  [line : i64]
  [column : i64]) : i64
  (if (and (> line 0) (<= line source.lines) (> column 0))
    (let
      [offset : i64 (+ (array-ref source.line-starts (- line 1)) (- column 1))]
      [end : i64
        (if (< line source.lines)
          (- (array-ref source.line-starts line) 1)
          (string.string-length source.text))]
      (if (<= offset end)
        offset
        -1))
    -1))

(define (diagnostic-json-position
  [out : (&mut events.EventRecord)]
  [line : i64]
  [column : i64]
  [offset : i64]) : unit
  (events.append out "{\"line\":")
  (events.append out (string.int->string line))
  (events.int-field out "column" column)
  (events.field out "byte_offset")
  (events.append
    out
    (if (>= offset 0)
      (string.int->string offset)
      "null"))
  (events.append out "}"))

(define (diagnostic-json-span
  [out : (&mut events.EventRecord)]
  [span : (& CompilerDiagnosticSpan)]
  [fallback : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (let
    [path : String
      (if (string.eq span.path "")
        (string.copy fallback)
        (string.copy span.path))]
    (events.append out "{\"path\":")
    (events.json-quote out (& path))
    (when
      (compiler-diagnostic-source-read-failure? diag)
      (diagnostic-json-span-range
        out
        span
        (& (compiler-diagnostic-source-unavailable)))
      (events.append out "}")
      (return unit))
    (when
      (and (> primary.lines 0) (string.eq (& path) fallback))
      (diagnostic-json-span-range out span primary)
      (events.append out "}")
      (return unit))
    (let
      [slot : i64
        (compiler-diagnostic-sources-slot
          sources
          (resolve
            (& path)
            (compiler-diagnostic-load-failure? diag)
            (not (string.eq (& path) fallback)))
          read-source)]
      (diagnostic-json-span-range out span (& (array-ref sources.sources slot))))
    (events.append out "}")))

(define (diagnostic-json-source [path : (& path str)]) : CompilerDiagnosticSource
  (match (io.try-read-file path)
    [(OkIoBytes bytes)
      (compiler-diagnostic-source-index (byte_buf.to-string bytes))]
    [(ErrIoBytes _) (compiler-diagnostic-source-unavailable)]))

(define (compiler-diagnostic-source-unavailable) : CompilerDiagnosticSource
  (CompilerDiagnosticSource "" (__tl_make-array i64 0) 0))

(define (diagnostic-json-span-range
  [out : (&mut events.EventRecord)]
  [span : (& CompilerDiagnosticSpan)]
  [source : (& CompilerDiagnosticSource)]) : unit
  (events.field out "start")
  (diagnostic-json-position
    out
    span.start-line
    span.start-col
    (diagnostic-json-byte-offset source span.start-line span.start-col))
  (events.field out "end")
  (diagnostic-json-position
    out
    span.end-line
    span.end-col
    (diagnostic-json-byte-offset source span.end-line span.end-col)))

(define (diagnostic-json-applicability
  [value : (& CompilerDiagnosticApplicability)]) : String
  (match value
    [(CompilerDiagnosticMachineApplicable) "machine-applicable"]
    [(CompilerDiagnosticMaybeIncorrect) "maybe-incorrect"]
    [(CompilerDiagnosticHasPlaceholders) "has-placeholders"]
    [(CompilerDiagnosticUnspecified) "unspecified"]))

(define (diagnostic-json-label
  [out : (&mut events.EventRecord)]
  [label : (& CompilerDiagnosticLabel)]
  [path : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (events.append out "{\"span\":")
  (diagnostic-json-span
    out
    (& label.span)
    path
    sources
    read-source
    resolve
    diag
    primary)
  (diagnostic-json-optional out "label" (& label.label))
  (diagnostic-json-optional out "macro_name" (& label.macro-name))
  (events.append out "}"))

(define (diagnostic-json-secondary
  [out : (&mut events.EventRecord)]
  [labels : (& CompilerDiagnosticLabelList)]
  [path : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (events.field out "secondary")
  (events.append out "[")
  (for [index (iterator.range 0 labels.len)]
    (when (> index 0) (events.append out ","))
    (diagnostic-json-label
      out
      (& (array-ref labels.slots index))
      path
      sources
      read-source
      resolve
      diag
      primary))
  (events.append out "]"))

(define (diagnostic-json-edit
  [out : (&mut events.EventRecord)]
  [edit : (& CompilerDiagnosticTextEdit)]
  [path : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (events.append out "{\"span\":")
  (diagnostic-json-span
    out
    (& edit.span)
    path
    sources
    read-source
    resolve
    diag
    primary)
  (events.string-field out "replacement" (& edit.replacement))
  (events.append out "}"))

(define (diagnostic-json-fix
  [out : (&mut events.EventRecord)]
  [fix : (& CompilerDiagnosticFix)]
  [path : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (events.append out "{\"title\":")
  (events.json-quote out (& fix.title))
  (events.string-field
    out
    "applicability"
    (& (diagnostic-json-applicability (& fix.applicability))))
  (events.field out "edits")
  (events.append out "[")
  (for [index (iterator.range 0 fix.edits.len)]
    (when (> index 0) (events.append out ","))
    (diagnostic-json-edit
      out
      (& (array-ref fix.edits.slots index))
      path
      sources
      read-source
      resolve
      diag
      primary))
  (events.append out "]}"))

(define (diagnostic-json-fixes
  [out : (&mut events.EventRecord)]
  [fixes : (& CompilerDiagnosticFixSeq)]
  [path : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [diag : (& diag CompilerDiagnostic)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (events.field out "fixes")
  (events.append out "[")
  (for [index (iterator.range 0 fixes.len)]
    (when (> index 0) (events.append out ","))
    (diagnostic-json-fix
      out
      (& (array-ref fixes.slots index))
      path
      sources
      read-source
      resolve
      diag
      primary))
  (events.append out "]"))

(define (diagnostic-json-record
  [diag : (& diag CompilerDiagnostic)]
  [phase : (& str)]
  [baseline : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [primary : (& primary CompilerDiagnosticSource)]) : events.EventRecord
  (let
    [out : events.EventRecord (events.begin-record "diagnostic")]
    (events.string-field
      (&mut out)
      "severity"
      (& (compiler-diagnostic-level-render (compiler-diagnostic-level diag))))
    (events.string-field (&mut out) "message" (& diag.message))
    (events.string-field (&mut out) "position_encoding" "utf-8")
    (events.nullable-string-field (&mut out) "phase" phase)
    ;; A lint finding under an active baseline says whether it is new or
    ;; recorded debt; no other diagnostic carries the field.
    (unless
      (string.eq baseline "")
      (events.string-field (&mut out) "baseline" baseline))
    (diagnostic-json-optional (&mut out) "code" (& diag.code))
    (diagnostic-json-optional (&mut out) "category" (& diag.category))
    (diagnostic-json-optional (&mut out) "help" (& diag.help))
    (events.field (&mut out) "primary")
    (diagnostic-json-span
      (&mut out)
      (& diag.primary)
      (& diag.primary.path)
      sources
      read-source
      resolve
      diag
      primary)
    (diagnostic-json-secondary
      (&mut out)
      (& diag.secondary)
      (& diag.primary.path)
      sources
      read-source
      resolve
      diag
      primary)
    (events.field (&mut out) "notes")
    (events.append (&mut out) "[")
    (for [index (iterator.range 0 diag.notes.len)]
      (when (> index 0) (events.append (&mut out) ","))
      (events.json-quote (&mut out) (& (array-ref diag.notes.slots index))))
    (events.append (&mut out) "]")
    (diagnostic-json-fixes
      (&mut out)
      (& diag.fixes)
      (& diag.primary.path)
      sources
      read-source
      resolve
      diag
      primary)
    out))

(define (diagnostic-emit-with-sources!
  [diag : (& diag CompilerDiagnostic)]
  [phase : (& str)]
  [baseline : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (when
    (events.enabled?)
    (events.finish-record!
      (diagnostic-json-record
        diag
        phase
        baseline
        sources
        read-source
        resolve
        primary))))

;; The `diagnostic` record for `diag` as one NDJSON line, with sources from
;; `read-source`. The emitters write this same record.
(define (compiler-diagnostic-event-text
  [diag : (& CompilerDiagnostic)]
  [phase : (& str)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]) : String
  (let
    [sources : CompilerDiagnosticSources (compiler-diagnostic-sources-new)]
    (events.record-text
      (diagnostic-json-record
        diag
        phase
        ""
        (&mut sources)
        read-source
        diagnostic-identity-path
        (& (compiler-diagnostic-source-unavailable))))))

(define (diagnostic-identity-path
  [path : (& path str)]
  [_load-failure? : bool]
  [_secondary? : bool]) : String
  (string.copy path))

(define (compiler-diagnostic-emit-from!
  [diag : (& CompilerDiagnostic)]
  [phase : (& str)]
  [sources : (&mut CompilerDiagnosticSources)]
  [read-source : (-> (& callback-path str) CompilerDiagnosticSource)]
  [resolve : (-> (& callback-path str) bool bool String)]) : unit
  (when
    (events.enabled?)
    (diagnostic-emit-with-sources!
      diag
      phase
      ""
      sources
      read-source
      resolve
      (& (compiler-diagnostic-source-unavailable)))))

(define (diagnostic-emit-from-disk!
  [diag : (& CompilerDiagnostic)]
  [phase : (& str)]
  [baseline : (& str)]
  [primary : (& primary CompilerDiagnosticSource)]) : unit
  (when
    (events.enabled?)
    (let
      [sources : CompilerDiagnosticSources (compiler-diagnostic-sources-new)]
      [_emit : unit
        (diagnostic-emit-with-sources!
          diag
          phase
          baseline
          (&mut sources)
          diagnostic-json-source
          diagnostic-identity-path
          primary)]
      unit)))

(define (compiler-diagnostic-emit-indexed!
  [diag : (& CompilerDiagnostic)]
  [phase : (& str)]
  [source : (& CompilerDiagnosticSource)]) : unit
  (with-scratch (diagnostic-emit-from-disk! diag phase "" source)))

;: Emit the lint finding `diag` with its `baseline` classification (`new` or
;: `recorded`), or none when "" because no baseline is active.
(define (compiler-diagnostic-emit-lint-indexed!
  [diag : (& CompilerDiagnostic)]
  [source : (& CompilerDiagnosticSource)]
  [baseline : (& str)]) : unit
  (with-scratch (diagnostic-emit-from-disk! diag "lint" baseline source)))

(define (compiler-diagnostic-emit!
  [diag : (& CompilerDiagnostic)]
  [phase : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (diagnostic-emit-from-disk!
        diag
        phase
        ""
        (& (compiler-diagnostic-source-unavailable))))))

(define (compiler-diagnostic-report-tool-error
  [kind : CompilerToolKind]
  [path : (& str)]
  [message : (& str)]) : unit
  (if (events.machine?)
    (compiler-diagnostic-emit!
      (&
        (compiler-diagnostic-tool
          kind
          (compiler-diagnostic-simple
            (string.copy path)
            0
            0
            (string.copy message))))
      "")
    (io.print-error (compiler-diagnostic-tool-message kind message))))