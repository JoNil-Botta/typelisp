(import stdlib.iterator)
(import compiler_check_core as check)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import sym_i64_env)
(import stdlib.arena)
(import stdlib.hashmap)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_ast_types as ast)
(import compiler_typecheck_core as tc)
(import compiler_symbols as csym)
(import compiler_intern as ci)
(import compiler_parse_core as parser)
(import stdlib.option)
(import (option.option i64) as option_i64)
(import compiler_owned_view as owned_view)
(import (hashmap.hashmap i64 i64) as fact_index)
(import (hashmap.hashmap (Tuple i64 i64) i64) as binding_index)
(import (hashmap.hashmap (Tuple i64 i64 i64) i64) as slot_index)

(defenum CompilerSemanticFactReliability
  (Reliable)
  (Unresolved)
  (Poisoned)
  (Dependent))

(defenum CompilerSemanticFactProvenance
  (Unknown)
  (Source)
  (MacroArgument)
  (Synthetic)
  (CheckedGenerated))

(defenum CompilerSemanticTryCarrierKind
  (Result)
  (Option))

;; One side of a compatible `tc-try-query`: the carrier kind and the intern ids
;; of its enum's resolved success and residual variant spellings. The ids are
;; valid only while the snapshot consumer runs; read them with `intern-str`.
(defstruct CompilerSemanticTryCarrier
  (kind CompilerSemanticTryCarrierKind)
  (success-variant i64)
  (residual-variant i64))

;; `Compatible` carries the operand carrier, then the enclosing carrier.
(defenum CompilerSemanticTryFact
  (NotTry)
  (Compatible CompilerSemanticTryCarrier CompilerSemanticTryCarrier)
  (Incompatible String)
  (Missing))

(defenum CompilerSemanticFactIdentityKind
  (None)
  (Value)
  (Function)
  (Variant)
  (CoreOperation)
  (Parameter)
  (Local)
  (Field)
  (Struct)
  (Enum))

;; Ordinals identify declarations within this snapshot. Owned owner/name/path
;; and token provenance let consumers derive persistent anchors without
;; retaining an intern table or a mutable checker environment.
(defstruct CompilerSemanticFactIdentity
  ;; Persistent enclosing nominal for field and variant identities.
  (nominal-owner String)
  (kind CompilerSemanticFactIdentityKind)
  (module String)
  (name String)
  (path String)
  (declaration i64)
  (local i64)
  (scope i64)
  (span ast.AstSourceSpan)
  (handle i64)
  (function i64))

(defenum CompilerSemanticValueUse
  (Consumed)
  (Returned)
  (Discarded)
  (Unreliable))

(defenum CompilerSemanticMustUse
  (Unmarked)
  (Marked)
  (Result)
  (Propagate))

(defstruct CompilerSemanticFactType
  (text String)
  (nominal CompilerSemanticFactIdentity))

(defstruct CompilerSemanticFactFunction
  (identity CompilerSemanticFactIdentity)
  (body i64)
  (return-type CompilerSemanticFactType))

(defstruct CompilerSemanticExpressionFact
  (expression i64)
  (resolved-type CompilerSemanticFactType)
  (resolved-value CompilerSemanticFactIdentity)
  (function i64)
  (scope i64)
  (path String)
  (span ast.AstSourceSpan)
  (provenance CompilerSemanticFactProvenance)
  (reliability CompilerSemanticFactReliability)
  (early-exit-allowed bool)
  (try-fact CompilerSemanticTryFact)
  (value-use CompilerSemanticValueUse)
  ;; Look up this expression for the preferred report span and provenance.
  (report-expression i64)
  (sequence-tail i64)
  (must-use CompilerSemanticMustUse)
  (must-use-type String))

(define (clone-compiler-semantic-try-fact [fact : (& CompilerSemanticTryFact)]) : CompilerSemanticTryFact
  (match fact
    [(CompilerSemanticTryFact.NotTry) CompilerSemanticTryFact.NotTry]
    [(CompilerSemanticTryFact.Compatible operand enclosing)
      (CompilerSemanticTryFact.Compatible operand enclosing)]
    [(CompilerSemanticTryFact.Incompatible text)
      (CompilerSemanticTryFact.Incompatible (string.copy text))]
    [(CompilerSemanticTryFact.Missing) CompilerSemanticTryFact.Missing]))

(define (clone-compiler-semantic-fact-identity-kind
  [kind : (& CompilerSemanticFactIdentityKind)]) : CompilerSemanticFactIdentityKind
  (match kind
    [(CompilerSemanticFactIdentityKind.None)
      CompilerSemanticFactIdentityKind.None]
    [(CompilerSemanticFactIdentityKind.Value)
      CompilerSemanticFactIdentityKind.Value]
    [(CompilerSemanticFactIdentityKind.Function)
      CompilerSemanticFactIdentityKind.Function]
    [(CompilerSemanticFactIdentityKind.Variant)
      CompilerSemanticFactIdentityKind.Variant]
    [(CompilerSemanticFactIdentityKind.CoreOperation)
      CompilerSemanticFactIdentityKind.CoreOperation]
    [(CompilerSemanticFactIdentityKind.Parameter)
      CompilerSemanticFactIdentityKind.Parameter]
    [(CompilerSemanticFactIdentityKind.Local)
      CompilerSemanticFactIdentityKind.Local]
    [(CompilerSemanticFactIdentityKind.Field)
      CompilerSemanticFactIdentityKind.Field]
    [(CompilerSemanticFactIdentityKind.Struct)
      CompilerSemanticFactIdentityKind.Struct]
    [(CompilerSemanticFactIdentityKind.Enum)
      CompilerSemanticFactIdentityKind.Enum]))

(define (clone-compiler-semantic-fact-provenance
  [provenance : (& CompilerSemanticFactProvenance)]) : CompilerSemanticFactProvenance
  (match provenance
    [(CompilerSemanticFactProvenance.Unknown)
      CompilerSemanticFactProvenance.Unknown]
    [(CompilerSemanticFactProvenance.Source)
      CompilerSemanticFactProvenance.Source]
    [(CompilerSemanticFactProvenance.MacroArgument)
      CompilerSemanticFactProvenance.MacroArgument]
    [(CompilerSemanticFactProvenance.Synthetic)
      CompilerSemanticFactProvenance.Synthetic]
    [(CompilerSemanticFactProvenance.CheckedGenerated)
      CompilerSemanticFactProvenance.CheckedGenerated]))

(define (clone-compiler-semantic-fact-reliability
  [reliability : (& CompilerSemanticFactReliability)]) : CompilerSemanticFactReliability
  (match reliability
    [(CompilerSemanticFactReliability.Reliable)
      CompilerSemanticFactReliability.Reliable]
    [(CompilerSemanticFactReliability.Unresolved)
      CompilerSemanticFactReliability.Unresolved]
    [(CompilerSemanticFactReliability.Poisoned)
      CompilerSemanticFactReliability.Poisoned]
    [(CompilerSemanticFactReliability.Dependent)
      CompilerSemanticFactReliability.Dependent]))

(define (clone-compiler-semantic-fact-identity
  [identity : (& CompilerSemanticFactIdentity)]) : CompilerSemanticFactIdentity
  (CompilerSemanticFactIdentity
    (string.copy (& identity.nominal-owner))
    (clone-compiler-semantic-fact-identity-kind (& identity.kind))
    (string.copy (& identity.module))
    (string.copy (& identity.name))
    (string.copy (& identity.path))
    identity.declaration
    identity.local
    identity.scope
    (ast.clone-ast-source-span (& identity.span))
    identity.handle
    identity.function))

(define (clone-compiler-semantic-fact-type [ty : (& CompilerSemanticFactType)]) : CompilerSemanticFactType
  (CompilerSemanticFactType
    (string.copy (& ty.text))
    (clone-compiler-semantic-fact-identity (& ty.nominal))))

(define (clone-compiler-semantic-fact-function
  [func : (& CompilerSemanticFactFunction)]) : CompilerSemanticFactFunction
  (CompilerSemanticFactFunction
    (clone-compiler-semantic-fact-identity (& func.identity))
    func.body
    (clone-compiler-semantic-fact-type (& func.return-type))))

(define (clone-compiler-semantic-expression-fact
  [fact : (& CompilerSemanticExpressionFact)]) : CompilerSemanticExpressionFact
  (CompilerSemanticExpressionFact
    fact.expression
    (clone-compiler-semantic-fact-type (& fact.resolved-type))
    (clone-compiler-semantic-fact-identity (& fact.resolved-value))
    fact.function
    fact.scope
    (string.copy (& fact.path))
    (ast.clone-ast-source-span (& fact.span))
    (clone-compiler-semantic-fact-provenance (& fact.provenance))
    (clone-compiler-semantic-fact-reliability (& fact.reliability))
    fact.early-exit-allowed
    (clone-compiler-semantic-try-fact (& fact.try-fact))
    (match (& fact.value-use)
      [(Consumed) CompilerSemanticValueUse.Consumed]
      [(Returned) CompilerSemanticValueUse.Returned]
      [(Discarded) CompilerSemanticValueUse.Discarded]
      [(Unreliable) CompilerSemanticValueUse.Unreliable])
    fact.report-expression
    fact.sequence-tail
    (match (& fact.must-use)
      [(Unmarked) CompilerSemanticMustUse.Unmarked]
      [(Marked) CompilerSemanticMustUse.Marked]
      [(Result) CompilerSemanticMustUse.Result]
      [(Propagate) CompilerSemanticMustUse.Propagate])
    (string.copy (& fact.must-use-type))))

;; Only owned text, scalar identities and immutable source spans cross the
;; callback boundary. No AstType node ids, TcContext, TcTypeEnv or parser
;; sidecars are stored in the consumer-facing value.
;; One variant of a coverage enum: its spelling and, per payload, the index
;; of the payload's enum in the same coverage table, or -1 when the table does
;; not describe the payload's type.
(defstruct CompilerSemanticCoverageVariant
  (name String)
  (payload (__tl_dyn-array i64)))

(defstruct CompilerSemanticCoverageEnum
  (name String)
  (variants (__tl_dyn-array CompilerSemanticCoverageVariant)))

;; A match scrutinee's source and span, and the index of its resolved enum in
;; the check's coverage table.
(defstruct CompilerSemanticCoverageFact
  (path String)
  (span ast.AstSourceSpan)
  (root i64))

;; The declared variants of every enum the recorded scrutinees reach, once per
;; enum. Payload types are followed only for enums declared in the checked
;; module, so their names resolve in the scope that declared them. An enum
;; whose declaration cannot be read has no variants.
(defstruct CompilerSemanticCoverageTable
  (enums (__tl_dyn-array CompilerSemanticCoverageEnum)))

;; One check of a call-argument borrow `(& r)` or `(&mut r)` at a listed call:
;; `redundant` when `r` already is a reference of the needed kind there, and
;; `source-mutable` when that reference is a `&mut`.
(defstruct CompilerSemanticReborrowFact
  (path String)
  (span ast.AstSourceSpan)
  (redundant bool)
  (source-mutable bool))

(defstruct CompilerSemanticFactStorage
  (expressions (__tl_dyn-array CompilerSemanticExpressionFact))
  (expression-count i64)
  (expression-index fact_index.Map)
  (functions (__tl_dyn-array CompilerSemanticFactFunction))
  (function-count i64)
  (bindings (__tl_dyn-array CompilerSemanticFactIdentity))
  (binding-count i64)
  (coverage (__tl_dyn-array CompilerSemanticCoverageFact))
  (coverage-enums (__tl_dyn-array CompilerSemanticCoverageEnum))
  ;; The symbol handle of each entry of `coverage-enums`.
  (coverage-handles (__tl_dyn-array i64))
  (reborrows (__tl_dyn-array CompilerSemanticReborrowFact)))

(defstruct CompilerSemanticFactFrame
  (expression i64)
  (function i64)
  (scope i64)
  (forbidden bool)
  (provenance CompilerSemanticFactProvenance)
  (expansion-path i64)
  (member-handle i64)
  (reference-key i64)
  (global-reference bool)
  (reference-binding i64)
  (binding-site ast.AstSourceSpan)
  (report-expression i64)
  (sequence-tail i64))

(defstruct CompilerSemanticFactExpansion
  (template-depth i64)
  (provenance CompilerSemanticFactProvenance)
  (path i64))

;; One source a recorder records: its path, the sorted packed positions the
;; manual-result-propagation, covered-match-arm and redundant-reborrow lints
;; listed in it (each empty for every other caller), and whether it is
;; checked generated source.
(defstruct CompilerSemanticFactSource
  (path String)
  (propagation-ranges (__tl_dyn-array i64))
  (coverage-positions (__tl_dyn-array i64))
  (reborrow-positions (__tl_dyn-array i64))
  (generated bool))

(defstruct CompilerSemanticFactRecorderData
  (owner arena.Arena)
  (facts CompilerSemanticFactStorage)
  (request-path String)
  (must-use-only bool)
  (discard-only bool)
  ;; Also query a `match` scrutinee against the enclosing return carrier.
  ;; Off for every caller except the manual-result-propagation lint.
  (propagation-facts bool)
  ;; Sorted, disjoint packed source ranges `[start end ...]` (line * 2^20 +
  ;; column). A must-use-only recorder also records every expression that
  ;; starts inside one of them.
  (propagation-ranges (__tl_dyn-array i64))
  ;; Sorted packed start positions of the match scrutinees whose enum
  ;; coverage the covered-match-arm lint reads; empty for every other caller.
  (coverage-positions (__tl_dyn-array i64))
  ;; Sorted packed start positions of the calls whose borrowed arguments the
  ;; redundant-reborrow lint reads; empty for every other caller.
  (reborrow-positions (__tl_dyn-array i64))
  (source-provenance CompilerSemanticFactProvenance)
  (recording bool)
  (initializer i64)
  (current-path String)
  (current-function i64)
  (current-scope i64)
  (frames (__tl_dyn-array CompilerSemanticFactFrame))
  (frame-count i64)
  (expansions (__tl_dyn-array CompilerSemanticFactExpansion))
  (expansion-depth i64)
  (function-parents (__tl_dyn-array i64))
  (function-depth i64)
  (spmd-functions (__tl_dyn-array i64))
  (spmd-depth i64)
  (function-index fact_index.Map)
  ;; Scoped carriers have distinct per-job lookup epochs. Imports may shift
  ;; slots, so slot/generation alone cannot identify a declaration.
  (slot-bindings slot_index.Map)
  (persistent-bindings binding_index.Map)
  (origins (__tl_dyn-array parser.CompilerParseSemanticOrigin))
  (origin-used (__tl_dyn-array bool))
  (declaration-origins (__tl_dyn-array CompilerSemanticFactIdentity))
  (declaration-origin-index fact_index.Map)
  (generated bool)
  (sealed bool)
  ;; The path the recorded declaration was checked at: a package build's
  ;; package-owned path, otherwise the requested source.
  (declaration-path String)
  ;; The requested sources, and the index of the one whose path and
  ;; positions `request-path` and the position fields hold.
  (sources (__tl_dyn-array CompilerSemanticFactSource))
  (active i64)
  ;; Per requested source, the module its own declarations were checked in
  ;; (or "").
  (modules (__tl_dyn-array String)))

(defstruct CompilerSemanticFactRecorder
  (address i64))

(defenum CompilerSemanticFactLookup
  (Missing)
  (Found CompilerSemanticExpressionFact))

(define (compiler-semantic-fact-identity-empty) : CompilerSemanticFactIdentity
  (CompilerSemanticFactIdentity
    ""
    CompilerSemanticFactIdentityKind.None
    ""
    ""
    ""
    -1
    -1
    -1
    (ast.ast-source-span 0 0 0 0)
    -1
    -1))

(define (compiler-semantic-fact-type-empty) : CompilerSemanticFactType
  (CompilerSemanticFactType "" (compiler-semantic-fact-identity-empty)))

(define (compiler-semantic-facts-new) : CompilerSemanticFactStorage
  (CompilerSemanticFactStorage
    (__tl_make-array CompilerSemanticExpressionFact 16)
    0
    (fact_index.with-capacity 32)
    (__tl_make-array CompilerSemanticFactFunction 4)
    0
    (__tl_make-array CompilerSemanticFactIdentity 16)
    0
    (__tl_make-array CompilerSemanticCoverageFact 0)
    (__tl_make-array CompilerSemanticCoverageEnum 0)
    (__tl_make-array i64 0)
    (__tl_make-array CompilerSemanticReborrowFact 0)))

(define (compiler-semantic-fact-recorder-new
  [sources : (& (__tl_dyn-array CompilerSemanticFactSource))]
  [must-use-only : bool]) : CompilerSemanticFactRecorder
  (let
    [owned : (__tl_dyn-array CompilerSemanticFactSource)
      (__tl_make-array CompilerSemanticFactSource (array-length sources))]
    [listed? : bool false]
    [_copy : unit
      (for [index (iterator.range 0 (array-length sources))]
        (set!
          listed?
          (or
            listed?
            (> (array-length (array-ref sources index).propagation-ranges) 0)
            (> (array-length (array-ref sources index).coverage-positions) 0)
            (> (array-length (array-ref sources index).reborrow-positions) 0)))
        (set!
          (array-ref owned index)
          (CompilerSemanticFactSource
            (string.copy (& (array-ref sources index).path))
            (compiler-semantic-fact-positions-copy
              (& (array-ref sources index).propagation-ranges))
            (compiler-semantic-fact-positions-copy
              (& (array-ref sources index).coverage-positions))
            (compiler-semantic-fact-positions-copy
              (& (array-ref sources index).reborrow-positions))
            (array-ref sources index).generated)))]
    [path : String (string.copy (& (array-ref owned 0).path))]
    [ranges : (__tl_dyn-array i64)
      (compiler-semantic-fact-positions-copy
        (& (array-ref owned 0).propagation-ranges))]
    [coverage : (__tl_dyn-array i64)
      (compiler-semantic-fact-positions-copy
        (& (array-ref owned 0).coverage-positions))]
    [reborrow : (__tl_dyn-array i64)
      (compiler-semantic-fact-positions-copy
        (& (array-ref owned 0).reborrow-positions))]
    [initial-path : String
      (if must-use-only
        (string.copy (& path))
        "")]
    ;; Listed positions need every expression event.
    [discard-only? : bool (and must-use-only (not listed?))]
    [cell : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (__tl_make-array
        (CompilerSemanticFactRecorderData
          (arena.current)
          (compiler-semantic-facts-new)
          path
          must-use-only
          discard-only?
          (> (array-length ranges) 0)
          ranges
          coverage
          reborrow
          (compiler-semantic-fact-source-provenance
            (array-ref owned 0).generated)
          false
          -1
          initial-path
          -1
          -1
          (__tl_make-array CompilerSemanticFactFrame 0)
          0
          (__tl_make-array CompilerSemanticFactExpansion 0)
          0
          (__tl_make-array i64 0)
          0
          (__tl_make-array i64 0)
          0
          (fact_index.with-capacity 32)
          (slot_index.with-capacity 32)
          (binding_index.with-capacity 32)
          (__tl_make-array parser.CompilerParseSemanticOrigin 0)
          (__tl_make-array bool 0)
          (__tl_make-array CompilerSemanticFactIdentity 0)
          (fact_index.with-capacity 32)
          false
          false
          ""
          owned
          0
          (__tl_make-array String (array-length sources))))]
    ;; The address names a handle to the one-element `cell`, so each event
    ;; borrows the data in place instead of copying the whole record.
    [slot : (__tl_dyn-array (__tl_dyn-array CompilerSemanticFactRecorderData))
      (__tl_make-array cell)]
    (CompilerSemanticFactRecorder
      (cast
        (unsafe
          (ptr->int (__tl_array-data slot)))
        : i64))))

;; The one-element array that holds the recorder's data. Borrow
;; `(array-ref slot 0)`; the handle aliases the recorder's storage.
(define (compiler-semantic-fact-recorder-slot
  [recorder : CompilerSemanticFactRecorder]) : (__tl_dyn-array
    CompilerSemanticFactRecorderData)
  (unsafe
    (ptr-read
      (int->ptr
        (cast recorder.address : u64)
        : (Ptr (__tl_dyn-array CompilerSemanticFactRecorderData))))))

(define (compiler-semantic-facts-find-index
  [facts : (& facts CompilerSemanticFactStorage)]
  [expression : i64]) : i64
  (fact_index.get-value-or (& facts.expression-index) expression -1))

(defstruct CompilerSemanticFacts
  (address i64))

(defenum CompilerSemanticFunctionLookup
  (Missing)
  (Found CompilerSemanticFactFunction))

(defenum CompilerSemanticBindingLookup
  (Missing)
  (Found CompilerSemanticFactIdentity))

;; The public capability contains no writable buffers. Selected records are
;; cloned into the consumer's active arena; reading the underlying storage
;; directly requires the same unsafe proof as other compiler state handles.
(unsafe
  (define (compiler-semantic-facts-storage
    [facts : (& facts CompilerSemanticFacts)]) : CompilerSemanticFactStorage
    (let
      [slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
        (compiler-semantic-fact-recorder-slot
          (CompilerSemanticFactRecorder facts.address))]
      (owned_view.compiler-owned-reference-shared-view
        (& (array-ref slot 0).facts)))))

(define (compiler-semantic-facts-expression-count
  [facts : (& facts CompilerSemanticFacts)]) : i64
  (unsafe
    (compiler-semantic-facts-storage facts)).expression-count)

(define (compiler-semantic-facts-function-count
  [facts : (& facts CompilerSemanticFacts)]) : i64
  (unsafe
    (compiler-semantic-facts-storage facts)).function-count)

(define (compiler-semantic-facts-binding-count
  [facts : (& facts CompilerSemanticFacts)]) : i64
  (unsafe
    (compiler-semantic-facts-storage facts)).binding-count)

(define (compiler-semantic-facts-expression-at
  [facts : (& facts CompilerSemanticFacts)]
  [index : i64]) : CompilerSemanticFactLookup
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    (if (and (>= index 0) (< index storage.expression-count))
      (CompilerSemanticFactLookup.Found
        (clone-compiler-semantic-expression-fact
          (& (array-ref storage.expressions index))))
      CompilerSemanticFactLookup.Missing)))

(define (compiler-semantic-facts-lookup
  [facts : (& facts CompilerSemanticFacts)]
  [expression : i64]) : CompilerSemanticFactLookup
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    (compiler-semantic-facts-expression-at
      facts
      (compiler-semantic-facts-find-index (& storage) expression))))

(define (compiler-semantic-facts-function-at
  [facts : (& facts CompilerSemanticFacts)]
  [index : i64]) : CompilerSemanticFunctionLookup
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    (if (and (>= index 0) (< index storage.function-count))
      (CompilerSemanticFunctionLookup.Found
        (clone-compiler-semantic-fact-function
          (& (array-ref storage.functions index))))
      CompilerSemanticFunctionLookup.Missing)))

(define (compiler-semantic-facts-binding-at
  [facts : (& facts CompilerSemanticFacts)]
  [index : i64]) : CompilerSemanticBindingLookup
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    (if (and (>= index 0) (< index storage.binding-count))
      (CompilerSemanticBindingLookup.Found
        (clone-compiler-semantic-fact-identity
          (& (array-ref storage.bindings index))))
      CompilerSemanticBindingLookup.Missing)))

;; Copy the coverage table out of the snapshot into the active arena.
(define (compiler-semantic-facts-coverage-table
  [facts : (& facts CompilerSemanticFacts)]) : CompilerSemanticCoverageTable
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    ;; Every array is allocated at its exact size and filled in place.
    [enums : (__tl_dyn-array CompilerSemanticCoverageEnum)
      (__tl_make-array
        CompilerSemanticCoverageEnum
        (array-length storage.coverage-enums))]
    (for [index (iterator.range 0 (array-length storage.coverage-enums))]
      (let
        [source (& (array-ref storage.coverage-enums index))]
        [variants : (__tl_dyn-array CompilerSemanticCoverageVariant)
          (__tl_make-array
            CompilerSemanticCoverageVariant
            (array-length source.variants))]
        (for [variant (iterator.range 0 (array-length source.variants))]
          (let
            [from (& (array-ref source.variants variant))]
            [payload : (__tl_dyn-array i64)
              (__tl_make-array i64 (array-length from.payload))]
            (for [slot (iterator.range 0 (array-length from.payload))]
              (set! (array-ref payload slot) (array-ref from.payload slot)))
            (set!
              (array-ref variants variant)
              (CompilerSemanticCoverageVariant
                (string.copy (& from.name))
                payload))))
        (set!
          (array-ref enums index)
          (CompilerSemanticCoverageEnum (string.copy (& source.name)) variants))))
    (CompilerSemanticCoverageTable enums)))

(define (compiler-semantic-facts-coverage-count
  [facts : (& facts CompilerSemanticFacts)]) : i64
  (array-length
    (unsafe
      (compiler-semantic-facts-storage facts)).coverage))

(define (compiler-semantic-facts-coverage-at
  [facts : (& facts CompilerSemanticFacts)]
  [index : i64]) : CompilerSemanticCoverageFact
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    [span : ast.AstSourceSpan (array-ref storage.coverage index).span]
    (CompilerSemanticCoverageFact
      (string.copy (& (array-ref storage.coverage index).path))
      (ast.AstSourceSpan
        span.start-line
        span.start-col
        span.end-line
        span.end-col)
      (array-ref storage.coverage index).root)))

(define (compiler-semantic-facts-reborrow-count
  [facts : (& facts CompilerSemanticFacts)]) : i64
  (array-length
    (unsafe
      (compiler-semantic-facts-storage facts)).reborrows))

(define (compiler-semantic-facts-reborrow-at
  [facts : (& facts CompilerSemanticFacts)]
  [index : i64]) : CompilerSemanticReborrowFact
  (let
    [storage : CompilerSemanticFactStorage
      (unsafe
        (compiler-semantic-facts-storage facts))]
    [span : ast.AstSourceSpan (array-ref storage.reborrows index).span]
    (CompilerSemanticReborrowFact
      (string.copy (& (array-ref storage.reborrows index).path))
      (ast.AstSourceSpan
        span.start-line
        span.start-col
        span.end-line
        span.end-col)
      (array-ref storage.reborrows index).redundant
      (array-ref storage.reborrows index).source-mutable)))

(define (compiler-semantic-fact-editable?
  [fact : (& fact CompilerSemanticExpressionFact)]) : bool
  (and
    (> fact.span.start-line 0)
    (match fact.reliability
      [(CompilerSemanticFactReliability.Reliable) true]
      [_ false])
    (match fact.provenance
      [(or (CompilerSemanticFactProvenance.Source)
           (CompilerSemanticFactProvenance.MacroArgument)
           (CompilerSemanticFactProvenance.CheckedGenerated))
        true]
      [_ false])))

(define (compiler-semantic-fact-recorder-grow!
  [recorder : CompilerSemanticFactRecorder]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [old : (__tl_dyn-array CompilerSemanticExpressionFact)
      data.facts.expressions]
    (in-arena
      data.owner
      (let
        [next : (__tl_dyn-array CompilerSemanticExpressionFact)
          (__tl_make-array
            CompilerSemanticExpressionFact
            (* 2 (array-length old)))]
        (for [index (iterator.range 0 data.facts.expression-count)]
          (set!
            (array-ref next index)
            (owned_view.compiler-owned-array-element-shared-view old index)))
        (set! data.facts.expressions next)))))

(define (compiler-semantic-fact-recorder-store!
  [recorder : CompilerSemanticFactRecorder]
  [fact : CompilerSemanticExpressionFact]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [existing : i64
      (compiler-semantic-facts-find-index (& data.facts) fact.expression)]
    (unless
      data.sealed
      (if (>= existing 0)
        (set! (array-ref data.facts.expressions existing) fact)
        (begin
          (when
            (>=
              data.facts.expression-count
              (array-length data.facts.expressions))
            (compiler-semantic-fact-recorder-grow! recorder))
          (let
            [ready-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
              (compiler-semantic-fact-recorder-slot recorder)]
            [ready (&mut (array-ref ready-slot 0))]
            [index : i64 ready.facts.expression-count]
            (in-arena
              ready.owner
              (fact_index.insert-ref!
                (&mut ready.facts.expression-index)
                fact.expression
                index)
              (set! (array-ref ready.facts.expressions index) fact)
              (set! ready.facts.expression-count (+ index 1)))))))))

(define (compiler-semantic-fact-direct-nominal-name
  [ctx : tc.TcContext]
  [ty : (& ty ast.AstType)]) : i64
  (match ty
    [(or (ast.AstType.Struct name) (ast.AstType.StructArgs name _)
         (ast.AstType.Enum name) (ast.AstType.EnumArgs name _))
      name]
    [(ast.AstType.Region _ inner)
      (compiler-semantic-fact-direct-nominal-name
        ctx
        (& (tc.tc-context-type-get ctx inner)))]
    [_ -1]))

(define (compiler-semantic-fact-handle-identity
  [ctx : tc.TcContext]
  [handle : i64]
  [fallback-path : String]) : CompilerSemanticFactIdentity
  (if (not (csym.compiler-symbols-handle-found? handle))
    (compiler-semantic-fact-identity-empty)
    (let
      [tag : i64 (csym.compiler-symbol-handle-kind handle)]
      [member : bool
        (or
          (= tag (csym.compiler-symbol-kind-enum-variant))
          (= tag (csym.compiler-symbol-kind-struct-field)))]
      [declaration : i64
        (if member
          (csym.compiler-registry-handle-owner-index handle)
          (csym.compiler-symbol-handle-index handle))]
      [symbols : (& ctx csym.CompilerSymbols) (tc.tc-context-symbols ctx)]
      [module : i64
        (csym.compiler-symbols-owner-module-id-at-index-or
          symbols
          declaration
          -1)]
      [path-id : i64
        (csym.compiler-symbols-provenance-id-at-index-or symbols declaration -1)]
      [name : i64
        (csym.compiler-symbols-decl-name-id-at-index symbols declaration)]
      [kind : CompilerSemanticFactIdentityKind
        (cond
          [(= tag (csym.compiler-symbol-kind-defstruct))
            CompilerSemanticFactIdentityKind.Struct]
          [(= tag (csym.compiler-symbol-kind-defenum))
            CompilerSemanticFactIdentityKind.Enum]
          [(= tag (csym.compiler-symbol-kind-enum-variant))
            CompilerSemanticFactIdentityKind.Variant]
          [(= tag (csym.compiler-symbol-kind-struct-field))
            CompilerSemanticFactIdentityKind.Field]
          [(or
              (= tag (csym.compiler-symbol-kind-function-define))
              (= tag (csym.compiler-symbol-kind-extern))
              (= tag (csym.compiler-symbol-kind-defdispatch)))
            CompilerSemanticFactIdentityKind.Function]
          [else CompilerSemanticFactIdentityKind.Value])]
      (CompilerSemanticFactIdentity
        (if (and member (>= name 0))
          (ci.intern-str name)
          "")
        kind
        (if (>= module 0)
          (tc.macro-decl-module-display module)
          "")
        (if (>= name 0)
          (ci.intern-str name)
          "")
        (if (>= path-id 0)
          (tc.tc-provenance-display-path path-id)
          fallback-path)
        declaration
        (if member
          (csym.compiler-registry-handle-child-index handle)
          -1)
        -1
        (ast.ast-decl-span-fallback)
        handle
        -1))))

(define (compiler-semantic-fact-span-before?
  [left : ast.AstSourceSpan]
  [right : ast.AstSourceSpan]) : bool
  (or
    (< left.start-line right.start-line)
    (and
      (= left.start-line right.start-line)
      (< left.start-col right.start-col))))

(define (compiler-semantic-fact-span-contains?
  [outer : ast.AstSourceSpan]
  [inner : ast.AstSourceSpan]) : bool
  (and
    (> inner.start-line 0)
    (not (compiler-semantic-fact-span-before? inner outer))
    (or
      (< inner.end-line outer.end-line)
      (and (= inner.end-line outer.end-line) (<= inner.end-col outer.end-col)))))

;; The source path of a fact expanded from `expansion-path` (or -1): an
;; expansion of the recorded declaration's own (package-owned) path is the
;; requested source.
(define (compiler-semantic-fact-expansion-path
  [data : (& CompilerSemanticFactRecorderData)]
  [expansion-path : i64]) : String
  (if (< expansion-path 0)
    (string.copy (& data.current-path))
    (let
      [expanded : String (ci.intern-str expansion-path)]
      (if (string.eq (& expanded) (& data.declaration-path))
        (string.copy (& data.current-path))
        (string.copy (& expanded))))))

;; The requested source the declaration checked at `path` belongs to, or -1.
;; A package build checks package-owned paths; the declaration's provenance
;; still names its source file, consulted only when no path matches.
;; `text`, a type rendered in the checked program, as the requested source
;; reads it when checked on its own: without its own module's qualifier.
(define (compiler-semantic-fact-source-type-text
  [data : (& CompilerSemanticFactRecorderData)]
  [text : String]) : String
  (let
    [module : String (string.copy (& (array-ref data.modules data.active)))]
    (when (= (string.string-length (& module)) 0) (return text))
    (let
      [qualifier : String (str_cat.str-cat module "/")]
      [width : i64 (string.string-length (& qualifier))]
      [length : i64 (string.string-length (& text))]
      [out : String ""]
      [start : i64 0]
      [index : i64 0]
      (while (< index length)
        (if (and
          (or
            (= index 0)
            (let
              [c : char (string.char-at (& text) (- index 1))]
              (or (= c ' ') (= c '(') (= c ')') (= c '[') (= c ']'))))
          (<= (+ index width) length)
          (string.eq (& (string.substring (& text) index width)) (& qualifier)))
          (begin
            (set!
              out
              (str_cat.str-cat
                out
                (string.substring (& text) start (- index start))))
            (+= index width)
            (set! start index))
          (+= index 1)))
      (str_cat.str-cat out (string.substring (& text) start (- length start))))))

(define (compiler-semantic-fact-recorder-source-index
  [data : (& CompilerSemanticFactRecorderData)]
  [ctx : tc.TcContext]
  [path : (& str)]) : i64
  (when (string.eq (& data.request-path) path) (return data.active))
  (for [index (iterator.range 0 (array-length data.sources))]
    (when
      (string.eq (& (array-ref data.sources index).path) path)
      (return index)))
  (let
    [provenance : i64 (tc.tc-context-provider-provenance-id ctx)]
    (when (< provenance 0) (return -1))
    (let
      [provenance-path : String (ci.intern-str provenance)]
      (for [index (iterator.range 0 (array-length data.sources))]
        (when
          (string.eq
            (& (array-ref data.sources index).path)
            (& provenance-path))
          (return index)))
      -1)))

;; The provenance of the facts of a source, by whether it is checked
;; generated source.
(define (compiler-semantic-fact-source-provenance [generated : bool]) : CompilerSemanticFactProvenance
  (if generated
    CompilerSemanticFactProvenance.CheckedGenerated
    CompilerSemanticFactProvenance.Source))

;; Note the module the declaration checked in `ctx` belongs to as source
;; `index`'s own: the first module that is not a generated instantiation.
(define (compiler-semantic-fact-recorder-note-module!
  [data : (&mut CompilerSemanticFactRecorderData)]
  [ctx : tc.TcContext]
  [index : i64]) : unit
  (when
    (and
      (= (string.string-length (& (array-ref data.modules index))) 0)
      (>= (tc.tc-context-type-module-id ctx) 0))
    (let
      [module : String (ci.intern-str (tc.tc-context-type-module-id ctx))]
      (unless
        (string.contains (& module) ".generated.")
        (set! (array-ref data.modules index) module)))))

;; Record the declarations of requested source `index` next: its path names
;; their facts, its positions select their lint facts and its generated flag
;; their provenance.
(define (compiler-semantic-fact-recorder-activate!
  [data : (&mut CompilerSemanticFactRecorderData)]
  [index : i64]) : unit
  (unless
    (= index data.active)
    (set! data.active index)
    (set!
      data.request-path
      (string.copy (& (array-ref data.sources index).path)))
    (set!
      data.propagation-ranges
      (compiler-semantic-fact-positions-copy
        (& (array-ref data.sources index).propagation-ranges)))
    (set! data.propagation-facts (> (array-length data.propagation-ranges) 0))
    (set!
      data.coverage-positions
      (compiler-semantic-fact-positions-copy
        (& (array-ref data.sources index).coverage-positions)))
    (set!
      data.reborrow-positions
      (compiler-semantic-fact-positions-copy
        (& (array-ref data.sources index).reborrow-positions)))
    (set!
      data.source-provenance
      (compiler-semantic-fact-source-provenance
        (array-ref data.sources index).generated))
    (when
      data.must-use-only
      (set! data.current-path (string.copy (& data.request-path))))))

(define (compiler-semantic-fact-recorder-declaration!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [storage : i64]
  [slot : i64]
  [path : String]
  [decl : ast.AstDecl]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    (if (array-ref data-slot 0).must-use-only
      (let
        [data (&mut (array-ref data-slot 0))]
        [source : i64
          (compiler-semantic-fact-recorder-source-index data ctx (& path))]
        [recording? : bool
          (and
            (>= source 0)
            (match (ast.ast-decl-unwrapped (& decl))
              [(ast.AstDecl.DefMacro _ _ _ _ _) false]
              [_ true]))]
        (set! data.recording recording?)
        (when
          recording?
          (compiler-semantic-fact-recorder-activate! data source)
          (compiler-semantic-fact-recorder-note-module! data ctx source)
          (set! data.declaration-path (string.copy (& path)))
          (set!
            data.initializer
            (match (ast.ast-decl-unwrapped (& decl))
              [(ast.AstDecl.Def _ _ _ body) body]
              [_ -1]))
          (set!
            data.generated
            (match (ast.ast-decl-generated-meta (& decl))
              [(ast.AstGeneratedDeclMeta.No) false]
              [(ast.AstGeneratedDeclMeta.Some _ _ _ _) true]))))
      (let
        [run : parser.CompilerParseMaybeSemanticOriginRun
          (parser.compiler-parse-semantic-origin-run-key-slot-in-state
            (tc.tc-job-state-parser-control ctx.job-state)
            storage
            slot)]
        [_declaration-origin : unit
          (compiler-semantic-fact-declaration-origins!
            recorder
            ctx
            (owned_view.compiler-owned-shared-view decl)
            (owned_view.compiler-owned-shared-view path)
            run)]
        [data (&mut (array-ref data-slot 0))]
        [source : i64
          (compiler-semantic-fact-recorder-source-index data ctx (& path))]
        [_select : unit
          (set!
            data.recording
            (and
              (>= source 0)
              (match (ast.ast-decl-unwrapped (& decl))
                [(ast.AstDecl.DefMacro _ _ _ _ _) false]
                [_ true])))]
        (in-arena
          data.owner
          (unless data.recording (return unit))
          (compiler-semantic-fact-recorder-activate! data source)
          (compiler-semantic-fact-recorder-note-module! data ctx source)
          (set! data.current-path (string.copy (& data.request-path)))
          (set! data.declaration-path (string.copy (& path)))
          (set!
            data.initializer
            (match (ast.ast-decl-unwrapped (& decl))
              [(ast.AstDecl.Def _ _ _ body) body]
              [_ -1]))
          (set!
            data.generated
            (match (ast.ast-decl-generated-meta (& decl))
              [(ast.AstGeneratedDeclMeta.No) false]
              [(ast.AstGeneratedDeclMeta.Some _ _ _ _) true]))
          (set!
            data.origins
            (__tl_make-array parser.CompilerParseSemanticOrigin 0))
          (set! data.origin-used (__tl_make-array bool 0))
          ;; Only binding events of a source declaration consume origins: a
          ;; generated declaration takes the fallback span. Copying the run for
          ;; those made `lint` quadratic in the field count of a struct.
          (match (if data.generated
            (parser.CompilerParseMaybeSemanticOriginRun.None)
            run)
            [(parser.CompilerParseMaybeSemanticOriginRun.None) unit]
            [(parser.CompilerParseMaybeSemanticOriginRun.Some origins)
              (for [i
                (iterator.range
                  0
                  (parser.compiler-parse-semantic-origin-run-len (& origins)))]
                (__tl_array-push!
                  data.origins
                  (parser.compiler-parse-semantic-origin-run-get
                    (& origins)
                    i
                    (parser.compiler-parse-semantic-origin-fallback)))
                (__tl_array-push! data.origin-used false))])
          ;; The declaration's name precedes parameters and body bindings.
          (when
            (> (array-length data.origin-used) 0)
            (match (array-ref data.origins 0).kind
              [(parser.CompilerParseSemanticOriginKind.ValueName)
                (set! (array-ref data.origin-used 0) true)]
              [_ unit])))))))

(define (compiler-semantic-fact-declaration-origins!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [decl : ast.AstDecl]
  [path : String]
  [run : parser.CompilerParseMaybeSemanticOriginRun]) : unit
  (match (owned_view.compiler-owned-shared-view decl)
    [(ast.AstDecl.Unsafe inner)
      (compiler-semantic-fact-declaration-origins!
        recorder
        ctx
        (ast.ast-decl-box-shared-view inner)
        path
        run)]
    [_
      (let
        [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
          (compiler-semantic-fact-recorder-slot recorder)]
        [data (&mut (array-ref data-slot 0))]
        [name : i64
          (match (csym.compiler-symbol-owner-decl-name-id (& decl))
            [(option_i64.Some id) id]
            [(option_i64.None) -1])]
        [nominal : bool
          (match decl
            [(or (ast.AstDecl.DefStruct _ _ _ _ _)
                 (ast.AstDecl.DefStructLifetimes _ _ _ _ _ _)
                 (ast.AstDecl.DefEnum _ _ _ _)
                 (ast.AstDecl.DefEnumLifetimes _ _ _ _ _))
              true]
            [_ false])]
        [nominal-name : i64
          (if nominal
            (tc.tc-check-decl-scoped-name-id ctx name)
            -1)]
        [handle : i64
          (if (< name 0)
            -1
            (if nominal
              (csym.compiler-symbols-lookup-type-id-or
                (tc.tc-context-symbols ctx)
                nominal-name
                (csym.compiler-symbols-missing-handle))
              (match (csym.compiler-symbols-lookup-value-in-module-id
                (tc.tc-context-symbols ctx)
                (tc.tc-context-module-id ctx)
                name)
                [(option_i64.Some id) id]
                [(option_i64.None) -1])))]
        (match run
          [(parser.CompilerParseMaybeSemanticOriginRun.None) unit]
          [(parser.CompilerParseMaybeSemanticOriginRun.Some origins)
            (for [i (iterator.range 0 origins.count)]
              (let
                [origin : parser.CompilerParseSemanticOrigin
                  (parser.compiler-parse-semantic-origin-run-get
                    (& origins)
                    i
                    (parser.compiler-parse-semantic-origin-fallback))]
                [origin-handle : i64
                  (match origin.kind
                    [(parser.CompilerParseSemanticOriginKind.TypeDefinition)
                      handle]
                    [(parser.CompilerParseSemanticOriginKind.ValueName)
                      (if (and (= i 0) (= origin.written-name name))
                        handle
                        -1)]
                    [(parser.CompilerParseSemanticOriginKind.StructFieldDefinition)
                      (csym.compiler-registries-lookup-struct-field-id-or
                        (tc.tc-context-registries ctx)
                        nominal-name
                        origin.written-name
                        -1)]
                    [(parser.CompilerParseSemanticOriginKind.EnumVariantDefinition)
                      (tc.tc-variant-name-handle
                        ctx
                        nominal-name
                        origin.written-name)]
                    [_ -1])]
                (when
                  (>= origin-handle 0)
                  (let
                    [identity : CompilerSemanticFactIdentity
                      (compiler-semantic-fact-handle-identity
                        ctx
                        origin-handle
                        (owned_view.compiler-owned-shared-view path))]
                    (in-arena
                      data.owner
                      (set! identity.span origin.span)
                      (set! identity.path (string.copy (& path)))
                      (when
                        (or
                          (= origin-handle handle)
                          (=
                            (csym.compiler-symbol-handle-kind origin-handle)
                            (csym.compiler-symbol-kind-enum-variant))
                          (=
                            (csym.compiler-symbol-handle-kind origin-handle)
                            (csym.compiler-symbol-kind-struct-field)))
                        (set!
                          identity.name
                          (string.copy (ci.intern-str origin.written-name))))
                      (let
                        [index : i64 (array-length data.declaration-origins)]
                        (__tl_array-push!
                          data.declaration-origins
                          (clone-compiler-semantic-fact-identity (& identity)))
                        (fact_index.insert-ref!
                          (&mut data.declaration-origin-index)
                          origin-handle
                          index)))))))]))]))

(define (compiler-semantic-fact-binding-span!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [name : i64]) : ast.AstSourceSpan
  (if (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    (or
      (< data.current-function 0)
      data.generated
      (and
        (> data.frame-count 0)
        (match (array-ref data.frames (- data.frame-count 1)).provenance
          [(CompilerSemanticFactProvenance.Synthetic) true]
          [(CompilerSemanticFactProvenance.Unknown) true]
          [_ false]))))
    (ast.ast-decl-span-fallback)
    (let
      [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
        (compiler-semantic-fact-recorder-slot recorder)]
      [data (&mut (array-ref data-slot 0))]
      [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
      [expression : i64
        (if (> data.frame-count 0)
          (array-ref data.frames (- data.frame-count 1)).expression
          -1)]
      [parameter : bool
        (or
          (= data.frame-count 0)
          (!=
            (array-ref data.frames (- data.frame-count 1)).function
            data.current-function))]
      [site : i64
        (if parameter
          (array-ref data.facts.functions data.current-function).body
          (match (ast.ast-expr-unspan-with-pools
            (& pools)
            (& (tc.tc-context-expr-get ctx expression)))
            [(ast.AstExpr.Foreach payload)
              (match (ast.ast-foreach-box-shared-view payload)
                [(ast.AstForeach.Foreach index _ start _ _)
                  (if (= index name)
                    start
                    -1)]
                [(ast.AstForeach.Foreach2
                    outer
                    _
                    outer-start
                    _
                    inner
                    _
                    inner-start
                    _
                    _)
                  (cond
                    [(= outer name) outer-start]
                    [(= inner name) inner-start]
                    [else -1])])]
            [(ast.AstExpr.ForeachActive lane body)
              (if (= lane name)
                body
                -1)]
            [(ast.AstExpr.SpmdReduce payload)
              (match (ast.ast-spmd-reduce-box-shared-view payload)
                [(ast.AstSpmdReduce.Reduce _ index _ start _ _ _)
                  (if (= index name)
                    start
                    -1)])]
            [(ast.AstExpr.SpmdScan payload)
              (match (ast.ast-spmd-scan-box-shared-view payload)
                [(ast.AstSpmdScan.Scan _ index _ start _ prefix _ init _ _)
                  (cond [(= index name) start] [(= prefix name) init] [else -1])])]
            [(ast.AstExpr.SpmdCompact payload)
              (match (ast.ast-spmd-compact-box-shared-view payload)
                [(ast.AstSpmdCompact.Compact index _ start _ slot _ init _ _)
                  (cond [(= index name) start] [(= slot name) init] [else -1])])]
            [_ -1]))]
      [explicit : ast.AstSourceSpan
        (if (or parameter (= data.frame-count 0))
          (ast.ast-decl-span-fallback)
          (array-ref data.frames (- data.frame-count 1)).binding-site)]
      [anchor : ast.AstSourceSpan
        (if (> explicit.start-line 0)
          explicit
          (if (< site 0)
            (ast.ast-decl-span-fallback)
            (match (tc.tc-expr-id-maybe-span
              (tc.tc-context-expr-bases ctx)
              site)
              [(tc.TcMaybeAstSourceSpan.Some span) span]
              [_ (ast.ast-decl-span-fallback)])))]
      [limit : ast.AstSourceSpan
        (if (< expression 0)
          (ast.ast-decl-span-fallback)
          (match (tc.tc-expr-id-maybe-span
            (tc.tc-context-expr-bases ctx)
            expression)
            [(tc.TcMaybeAstSourceSpan.Some span) span]
            [_ (ast.ast-decl-span-fallback)]))]
      [selected : i64 -1]
      ;; The checker supplies the initializer, so the nearest preceding token
      ;; is stable across rechecks and excludes bindings inside that initializer.
      ;; Without such an anchor, consume only exact parser tokens in this scope.
      (for [i (iterator.range 0 (array-length data.origins))]
        (let
          [origin : parser.CompilerParseSemanticOrigin
            (array-ref data.origins i)]
          (when
            (and
              (= origin.written-name name)
              (match origin.kind
                [(parser.CompilerParseSemanticOriginKind.BindingDefinition)
                  true]
                [_ false])
              (or
                (= limit.start-line 0)
                (compiler-semantic-fact-span-contains? limit origin.span))
              (if (> anchor.start-line 0)
                (or
                  (< origin.span.end-line anchor.start-line)
                  (and
                    (= origin.span.end-line anchor.start-line)
                    (<= origin.span.end-col anchor.start-col)))
                (not (array-ref data.origin-used i))))
            (when
              (or
                (< selected 0)
                (and
                  (> anchor.start-line 0)
                  (compiler-semantic-fact-span-before?
                    (array-ref data.origins selected).span
                    origin.span)))
              (set! selected i)))))
      (if (>= selected 0)
        (begin
          (set! (array-ref data.origin-used selected) true)
          (array-ref data.origins selected).span)
        (ast.ast-decl-span-fallback)))))

(define (compiler-semantic-fact-recorder-binding!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [epoch : i64]
  [slot : i64]
  [generation : i64]
  [name : i64]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [span : ast.AstSourceSpan
      (compiler-semantic-fact-binding-span! recorder ctx name)]
    (when
      (>= data.current-function 0)
      (in-arena
        data.owner
        (let
          [text : String
            (string.copy
              (tc.tc-env-key-name-text-for-session
                (tc.tc-context-structural-session ctx)
                name))]
          [index : i64 -1]
          [i : i64 0]
          ;; A source body may be checked again for its SPMD form. Reuse
          ;; the same owned declaration, while publishing the new slot's
          ;; generation. Distinct shadow tokens never share this identity.
          (while (and
            (> span.start-line 0)
            (< i data.facts.binding-count)
            (< index 0))
            (let
              [previous : CompilerSemanticFactIdentity
                (owned_view.compiler-owned-array-element-shared-view
                  data.facts.bindings
                  i)]
              (when
                (and
                  (= previous.function data.current-function)
                  (= previous.scope data.current-scope)
                  (= previous.span.start-line span.start-line)
                  (= previous.span.start-col span.start-col)
                  (= previous.span.end-line span.end-line)
                  (= previous.span.end-col span.end-col)
                  (string.eq (& previous.name) (& text)))
                (set! index i))
              (+= i 1)))
          (when
            (< index 0)
            (set! index data.facts.binding-count)
            (when
              (>= index (array-length data.facts.bindings))
              (__tl_array-push!
                data.facts.bindings
                (compiler-semantic-fact-identity-empty)))
            (set!
              (array-ref data.facts.bindings index)
              (CompilerSemanticFactIdentity
                ""
                (if (or
                  (= data.frame-count 0)
                  (!=
                    (array-ref data.frames (- data.frame-count 1)).function
                    data.current-function))
                  CompilerSemanticFactIdentityKind.Parameter
                  CompilerSemanticFactIdentityKind.Local)
                (string.copy (tc.tc-context-module ctx))
                text
                (string.copy (& data.current-path))
                (array-ref data.facts.functions data.current-function).identity.declaration
                index
                data.current-scope
                span
                -1
                data.current-function))
            (set! data.facts.binding-count (+ index 1)))
          (slot_index.insert-ref!
            (&mut data.slot-bindings)
            (tuple epoch slot generation)
            index))))))

(define (compiler-semantic-fact-reset-binding-origins!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [expression : i64]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [limit : ast.AstSourceSpan
      (match (tc.tc-expr-id-maybe-span
        (tc.tc-context-expr-bases ctx)
        expression)
        [(tc.TcMaybeAstSourceSpan.Some span) span]
        [_ (ast.ast-decl-span-fallback)])]
    [i : i64 0]
    (while (< i (array-length data.origins))
      (let
        [origin : parser.CompilerParseSemanticOrigin (array-ref data.origins i)]
        (when
          (and
            (compiler-semantic-fact-span-contains? limit origin.span)
            (match origin.kind
              [(parser.CompilerParseSemanticOriginKind.BindingDefinition) true]
              [_ false]))
          (set! (array-ref data.origin-used i) false))
        (+= i 1)))))

(define (compiler-semantic-fact-core-operation [name : i64]) : CompilerSemanticFactIdentity
  (CompilerSemanticFactIdentity
    ""
    CompilerSemanticFactIdentityKind.CoreOperation
    ""
    (ci.intern-str name)
    ""
    -1
    -1
    -1
    (ast.ast-decl-span-fallback)
    -1
    -1))

(define (compiler-semantic-fact-reference-identity
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]) : CompilerSemanticFactIdentity
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [frame : CompilerSemanticFactFrame
      (owned_view.compiler-owned-array-element-shared-view
        data.frames
        (- data.frame-count 1))]
    [key : i64 frame.reference-key]
    [slot : i64
      (if (and
        (>= key 0)
        (not frame.global-reference)
        (tc.tc-type-env-scoped-runtime-active? env))
        (tc.tc-type-env-scoped-runtime-lookup-index env key)
        -1)]
    [binding : i64
      (if (>= slot 0)
        (slot_index.get-value-or
          (& data.slot-bindings)
          (tuple
            (tc.tc-type-env-scoped-runtime-lookup-epoch env)
            slot
            (tc.tc-type-env-scoped-runtime-slot-generation env slot))
          -1)
        -1)]
    (cond
      [(and
          (>= frame.reference-binding 0)
          (< frame.reference-binding data.facts.binding-count))
        (clone-compiler-semantic-fact-identity
          (& (array-ref data.facts.bindings frame.reference-binding)))]
      [(>= frame.member-handle 0)
        (compiler-semantic-fact-handle-identity
          ctx
          frame.member-handle
          (owned_view.compiler-owned-reference-shared-view
            (& data.current-path)))]
      [(and (>= slot 0) (>= binding 0) (< binding data.facts.binding-count))
        (clone-compiler-semantic-fact-identity
          (& (array-ref data.facts.bindings binding)))]
      [(>= slot 0) (compiler-semantic-fact-identity-empty)]
      [(>= key 0)
        (match (csym.compiler-symbols-lookup-value-id
          (tc.tc-context-symbols ctx)
          key)
          [(option_i64.Some handle)
            (compiler-semantic-fact-handle-identity
              ctx
              handle
              (owned_view.compiler-owned-reference-shared-view
                (& data.current-path)))]
          [(option_i64.None) (compiler-semantic-fact-identity-empty)])]
      [else (compiler-semantic-fact-identity-empty)])))

(define (compiler-semantic-fact-expression-identity
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [expression : i64]) : CompilerSemanticFactIdentity
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    [expr : ast.AstExpr
      (ast.ast-expr-unspan-with-pools
        (& pools)
        (& (tc.tc-context-expr-get ctx expression)))]
    (match expr
      [(or (ast.AstExpr.Var _) (ast.AstExpr.Call _ _))
        (compiler-semantic-fact-reference-identity recorder ctx env)]
      [(ast.AstExpr.Binary operation _ _)
        (compiler-semantic-fact-core-operation
          (tc.macro-binop-symbol-id operation))]
      [(ast.AstExpr.Unary operation _)
        (compiler-semantic-fact-core-operation
          (tc.macro-unop-symbol-id operation))]
      [(ast.AstExpr.StructGet _ _)
        (compiler-semantic-fact-handle-identity
          ctx
          (if (> data.frame-count 0)
            (array-ref data.frames (- data.frame-count 1)).member-handle
            -1)
          (owned_view.compiler-owned-reference-shared-view
            (& data.current-path)))]
      [_ (compiler-semantic-fact-identity-empty)])))

(define (compiler-semantic-fact-try-carrier [info : tc.TcResultInfo]) : CompilerSemanticTryCarrier
  (match info
    [(tc.TcResultInfo.TcResultInfo kind _ success _ residual _)
      (CompilerSemanticTryCarrier
        (match kind
          [(tc.TcTryKind.TcTryResult) CompilerSemanticTryCarrierKind.Result]
          [(tc.TcTryKind.TcTryOption) CompilerSemanticTryCarrierKind.Option])
        success
        residual)]))

;; The shared `tc-try-query` for `operand` against the enclosing return type.
(define (compiler-semantic-fact-operand-try-query
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [operand : i64]
  [forbidden : bool]) : CompilerSemanticTryFact
  (match (tc.tc-semantic-recorded-type ctx operand)
    [(tc.TcBodyTypeFact.Miss) CompilerSemanticTryFact.Missing]
    [(tc.TcBodyTypeFact.Hit ty)
      (match (tc.tc-current-return-type env)
        [(tc.ResultTcType.Err _) CompilerSemanticTryFact.Missing]
        [(tc.ResultTcType.Ok ret)
          (match (tc.tc-try-query
            ctx
            ty
            ret
            (if forbidden
              tc.TcTryEarlyExitContext.TcTryEarlyExitForbiddenSpmd
              tc.TcTryEarlyExitContext.TcTryEarlyExitAllowed))
            [(tc.TcTryQueryResult.TcTryQueryCompatible
                operand-info
                enclosing-info)
              (CompilerSemanticTryFact.Compatible
                (compiler-semantic-fact-try-carrier operand-info)
                (compiler-semantic-fact-try-carrier enclosing-info))]
            [(tc.TcTryQueryResult.TcTryQueryIncompatible _ _ reason)
              (CompilerSemanticTryFact.Incompatible
                (tc.tc-try-incompatibility-message reason))])])]))

;; A `try` records its operand's query. A `match` records its scrutinee's
;; query only when the recorder was asked for propagation facts.
(define (compiler-semantic-fact-try-query
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [expression : i64]
  [forbidden : bool]
  [propagation-facts : bool]) : CompilerSemanticTryFact
  (let
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    [expr : ast.AstExpr
      (ast.ast-expr-unspan-with-pools
        (& pools)
        (& (tc.tc-context-expr-get ctx expression)))]
    (match expr
      [(ast.AstExpr.Try operand)
        (compiler-semantic-fact-operand-try-query ctx env operand forbidden)]
      [(ast.AstExpr.Match match-box)
        (if propagation-facts
          (match (& (deref match-box))
            [(ast.AstMatch.Match scrutinee _)
              (compiler-semantic-fact-operand-try-query
                ctx
                env
                scrutinee
                forbidden)])
          CompilerSemanticTryFact.NotTry)]
      [_ CompilerSemanticTryFact.NotTry])))

(define (compiler-semantic-fact-grow-functions!
  [facts : (&mut facts CompilerSemanticFactStorage)]) : unit
  (let
    [next : (__tl_dyn-array CompilerSemanticFactFunction)
      (__tl_make-array
        CompilerSemanticFactFunction
        (* 2 (array-length facts.functions)))]
    (for [index (iterator.range 0 facts.function-count)]
      (set!
        (array-ref next index)
        (replace!
          (array-ref facts.functions index)
          (CompilerSemanticFactFunction
            (compiler-semantic-fact-identity-empty)
            -1
            (compiler-semantic-fact-type-empty)))))
    (set! facts.functions next)))

(define (compiler-semantic-fact-recorder-function-enter!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [name : i64]
  [body : i64]
  [ret : ast.AstMaybeType]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    [owner : i64 (ast.ast-node-pool-context-expr-source-owner (& pools) body)]
    [key : i64
      (if (>= owner 0)
        owner
        body)]
    [existing : i64
      (if (>= key 0)
        (fact_index.get-value-or (& data.function-index) key -1)
        -1)]
    [identity : CompilerSemanticFactIdentity
      (if (< name 0)
        (compiler-semantic-fact-identity-empty)
        (match (csym.compiler-symbols-lookup-value-in-module-id
          (tc.tc-context-symbols ctx)
          (tc.tc-context-module-id ctx)
          name)
          [(option_i64.Some handle)
            (compiler-semantic-fact-handle-identity
              ctx
              handle
              (owned_view.compiler-owned-reference-shared-view
                (& data.current-path)))]
          [(option_i64.None) (compiler-semantic-fact-identity-empty)]))]
    [return-type : CompilerSemanticFactType
      (match ret
        [(ast.AstMaybeType.Some ty)
          (compiler-semantic-fact-type
            ctx
            ty
            (owned_view.compiler-owned-reference-shared-view
              (& data.current-path)))]
        [(ast.AstMaybeType.No) (compiler-semantic-fact-type-empty)])]
    [_binding-origins : unit
      (when
        (and (not data.must-use-only) (>= existing 0) (> data.frame-count 0))
        (compiler-semantic-fact-reset-binding-origins!
          recorder
          ctx
          (array-ref data.frames (- data.frame-count 1)).expression))]
    (in-arena
      data.owner
      (when
        (< name 0)
        (set! identity.kind CompilerSemanticFactIdentityKind.Function)
        (set! identity.module (string.copy (tc.tc-context-module ctx)))
        (set! identity.path (string.copy (& data.current-path)))
        (set! identity.scope data.current-scope)
        (set!
          identity.span
          (if (> data.frame-count 0)
            (match (tc.tc-expr-id-maybe-span
              (tc.tc-context-expr-bases ctx)
              (array-ref data.frames (- data.frame-count 1)).expression)
              [(tc.TcMaybeAstSourceSpan.Some span) span]
              [_ (ast.ast-decl-span-fallback)])
            (ast.ast-decl-span-fallback))))
      (when
        (>= data.function-depth (array-length data.function-parents))
        (__tl_array-push! data.function-parents -1))
      (set!
        (array-ref data.function-parents data.function-depth)
        data.current-function)
      (+= data.function-depth 1)
      (set!
        data.current-function
        (if (>= existing 0)
          existing
          data.facts.function-count))
      (set! data.current-scope body)
      (when
        (< existing 0)
        (when
          (>= data.facts.function-count (array-length data.facts.functions))
          (compiler-semantic-fact-grow-functions! (&mut data.facts)))
        (set!
          (array-ref data.facts.functions data.facts.function-count)
          (CompilerSemanticFactFunction
            (clone-compiler-semantic-fact-identity (& identity))
            body
            (clone-compiler-semantic-fact-type (& return-type))))
        (+= data.facts.function-count 1)
        (when
          (>= key 0)
          (fact_index.insert-ref!
            (&mut data.function-index)
            key
            data.current-function))))))

(define (compiler-semantic-fact-set-result-use!
  [data : (&mut data CompilerSemanticFactRecorderData)]
  [expression : i64]
  [use : CompilerSemanticValueUse]) : unit
  (when (= data.facts.expression-count 0) (return unit))
  (let
    [next : i64 expression]
    (while (>= next 0)
      (let
        [index : i64 (compiler-semantic-facts-find-index (& data.facts) next)]
        (when (< index 0) (return unit))
        (let
          [canonical : i64
            (compiler-semantic-facts-find-index
              (& data.facts)
              (array-ref data.facts.expressions index).report-expression)]
          [item
            (&mut
              (array-ref
                data.facts.expressions
                (if (>= canonical 0)
                  canonical
                  index)))]
          (set!
            item.value-use
            (match (& item.reliability)
              [(Reliable)
                (match (& use)
                  [(Consumed) CompilerSemanticValueUse.Consumed]
                  [(Returned) CompilerSemanticValueUse.Returned]
                  [(Discarded) CompilerSemanticValueUse.Discarded]
                  [(Unreliable) CompilerSemanticValueUse.Unreliable])]
              [_ CompilerSemanticValueUse.Unreliable]))
          (set!
            next
            (match (& use)
              [(or (Returned) (Unreliable))
                (if (= item.sequence-tail next)
                  -1
                  item.sequence-tail)]
              [_ -1])))))))

(define (compiler-semantic-fact-recorder-function-leave!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [return-compatible? : bool]
  [inferred-return : ast.AstMaybeType]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    (when
      (and (>= data.current-function 0) (> data.function-depth 0))
      (begin
        (let
          [body : i64
            (array-ref data.facts.functions data.current-function).body]
          (compiler-semantic-fact-set-result-use!
            data
            body
            (cond
              [(not return-compatible?) CompilerSemanticValueUse.Unreliable]
              [(= body data.initializer) CompilerSemanticValueUse.Consumed]
              [else CompilerSemanticValueUse.Returned])))
        (match inferred-return
          [(ast.AstMaybeType.Some ty)
            (let
              [ret : CompilerSemanticFactType
                (compiler-semantic-fact-type
                  ctx
                  ty
                  (owned_view.compiler-owned-reference-shared-view
                    (& data.current-path)))]
              (in-arena
                data.owner
                (set!
                  (array-ref data.facts.functions data.current-function).return-type
                  (clone-compiler-semantic-fact-type (& ret)))))]
          [_ unit])
        (-= data.function-depth 1)
        (set!
          data.current-function
          (array-ref data.function-parents data.function-depth))
        (set!
          data.current-scope
          (if (> data.frame-count 0)
            (array-ref data.frames (- data.frame-count 1)).scope
            -1))))))

;; A named expansion enters a template. A caller marker steps back through
;; one template, which can itself be synthetic when a macro calls a helper.
(define (compiler-semantic-fact-expansion
  [ctx : tc.TcContext]
  [parent : CompilerSemanticFactExpansion]
  [path : i64]
  [name : i64]
  [inner : i64]) : CompilerSemanticFactExpansion
  (cond
    [(>= name 0)
      (CompilerSemanticFactExpansion
        (+ parent.template-depth 1)
        CompilerSemanticFactProvenance.Synthetic
        path)]
    [(> parent.template-depth 1)
      (CompilerSemanticFactExpansion
        (- parent.template-depth 1)
        CompilerSemanticFactProvenance.Synthetic
        path)]
    [else
      (CompilerSemanticFactExpansion
        0
        (if (and
          (>= path 0)
          (match (tc.tc-context-expr-get ctx inner)
            [(ast.AstExpr.Spanned _ span) (> span.start-line 0)]
            [_ false]))
          CompilerSemanticFactProvenance.MacroArgument
          CompilerSemanticFactProvenance.Unknown)
        path)]))

(define (compiler-semantic-fact-current-expansion
  [data : (& data CompilerSemanticFactRecorderData)]) : CompilerSemanticFactExpansion
  (if (> data.expansion-depth 0)
    (array-ref data.expansions (- data.expansion-depth 1))
    (CompilerSemanticFactExpansion
      0
      (if data.generated
        CompilerSemanticFactProvenance.Synthetic
        data.source-provenance)
      -1)))

(define (compiler-semantic-fact-expression-expansion
  [ctx : tc.TcContext]
  [expression : i64]
  [fallback : CompilerSemanticFactExpansion]) : CompilerSemanticFactExpansion
  (match (tc.tc-context-expr-get ctx expression)
    [(ast.AstExpr.Spanned inner _)
      (compiler-semantic-fact-expression-expansion ctx inner fallback)]
    [(ast.AstExpr.MacroExpansion inner provenance name)
      (let
        [expansion : CompilerSemanticFactExpansion
          (compiler-semantic-fact-expansion
            ctx
            fallback
            (tc.macro-expansion-origin-path-id provenance)
            name
            inner)]
        ;; Named wrappers retain the invocation's synthetic provenance. A
        ;; checked source operand below them can provide the report location.
        (if (>= name 0)
          expansion
          (compiler-semantic-fact-expression-expansion ctx inner expansion)))]
    [_ fallback]))

(define (compiler-semantic-fact-wrapper-inner
  [ctx : tc.TcContext]
  [expression : i64]) : i64
  (match (tc.tc-context-expr-get ctx expression)
    [(or (ast.AstExpr.Spanned inner _) (ast.AstExpr.Ann inner _)
         (ast.AstExpr.MacroExpansion inner _ _))
      inner]
    [_ -1]))

;; Selected inference can read through several transparent wrappers without
;; opening an observation frame for each shell.
(define (compiler-semantic-fact-wrapper-contains?
  [ctx : tc.TcContext]
  [outer : i64]
  [expression : i64]
  [source-owner : i64]) : bool
  (let
    [inner : i64 (compiler-semantic-fact-wrapper-inner ctx outer)]
    (while (>= inner 0)
      (when (or (= inner expression) (= inner source-owner)) (return true))
      (set! inner (compiler-semantic-fact-wrapper-inner ctx inner)))
    false))

(define (compiler-semantic-fact-wrapper-result-index
  [ctx : tc.TcContext]
  [facts : (& facts CompilerSemanticFactStorage)]
  [expression : i64]) : i64
  (let
    [inner : i64 (compiler-semantic-fact-wrapper-inner ctx expression)]
    (while (>= inner 0)
      (let
        [index : i64 (compiler-semantic-facts-find-index facts inner)]
        (when (>= index 0) (return index)))
      (set! inner (compiler-semantic-fact-wrapper-inner ctx inner)))
    -1))

(define (compiler-semantic-fact-recorder-enter!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [expression : i64]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    [same-function : bool
      (and
        (> data.frame-count 0)
        (=
          (array-ref data.frames (- data.frame-count 1)).function
          data.current-function))]
    [report-expression : i64
      (if same-function
        (let
          [parent : i64
            (array-ref data.frames (- data.frame-count 1)).expression]
          (if (compiler-semantic-fact-wrapper-contains?
            ctx
            parent
            expression
            (ast.ast-node-pool-context-expr-source-owner (& pools) expression))
            (array-ref data.frames (- data.frame-count 1)).report-expression
            expression))
        expression)]
    [forbidden : bool
      (or
        (and
          (> data.spmd-depth 0)
          (=
            (array-ref data.spmd-functions (- data.spmd-depth 1))
            data.current-function))
        (and
          same-function
          (or
            (array-ref data.frames (- data.frame-count 1)).forbidden
            (match (ast.ast-expr-unspan-with-pools
              (& pools)
              (&
                (tc.tc-context-expr-get
                  ctx
                  (array-ref data.frames (- data.frame-count 1)).expression)))
              [(ast.AstExpr.Foreach payload)
                (match (ast.ast-foreach-box-shared-view payload)
                  [(or (ast.AstForeach.Foreach _ _ _ _ body)
                       (ast.AstForeach.Foreach2 _ _ _ _ _ _ _ _ body))
                    (or
                      (= expression body)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        body))])]
              [(ast.AstExpr.SpmdReduce payload)
                (match (ast.ast-spmd-reduce-box-shared-view payload)
                  [(ast.AstSpmdReduce.Reduce _ _ _ _ _ _ value)
                    (or
                      (= expression value)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        value))])]
              [(ast.AstExpr.SpmdScan payload)
                (match (ast.ast-spmd-scan-box-shared-view payload)
                  [(ast.AstSpmdScan.Scan _ _ _ _ _ _ _ _ value body)
                    (or
                      (= expression value)
                      (= expression body)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        value)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        body))])]
              [(ast.AstExpr.SpmdCompact payload)
                (match (ast.ast-spmd-compact-box-shared-view payload)
                  [(ast.AstSpmdCompact.Compact _ _ _ _ _ _ _ keep body)
                    (or
                      (= expression keep)
                      (= expression body)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        keep)
                      (=
                        (ast.ast-node-pool-context-expr-source-owner
                          (& pools)
                          expression)
                        body))])]
              [_ false]))))]
    [scope : i64
      (match (ast.ast-expr-unspan-with-pools
        (& pools)
        (& (tc.tc-context-expr-get ctx expression)))
        [(ast.AstExpr.Let payload)
          (match (ast.ast-let-box-shared-view payload)
            [(ast.AstLet.Let _ body) body])]
        [(or (ast.AstExpr.Match _) (ast.AstExpr.Foreach _)
             (ast.AstExpr.SpmdReduce _) (ast.AstExpr.SpmdScan _)
             (ast.AstExpr.SpmdCompact _) (ast.AstExpr.WithResource _)
             (ast.AstExpr.WithRegion _ _))
          expression]
        [(ast.AstExpr.ForeachActive _ body) body]
        [_ data.current-scope])]
    [expansion : CompilerSemanticFactExpansion
      (compiler-semantic-fact-expression-expansion
        ctx
        expression
        (compiler-semantic-fact-current-expansion data))]
    [_binding-origins : unit
      (when
        (and (not data.must-use-only) (!= scope data.current-scope))
        (compiler-semantic-fact-reset-binding-origins! recorder ctx expression))]
    (in-arena
      data.owner
      (when
        (>= data.frame-count (array-length data.frames))
        (__tl_array-push!
          data.frames
          (CompilerSemanticFactFrame
            -1
            -1
            -1
            false
            CompilerSemanticFactProvenance.Unknown
            -1
            -1
            -1
            false
            -1
            (ast.ast-decl-span-fallback)
            -1
            -1)))
      (set!
        (array-ref data.frames data.frame-count)
        (CompilerSemanticFactFrame
          expression
          data.current-function
          scope
          forbidden
          expansion.provenance
          expansion.path
          -1
          -1
          false
          -1
          (ast.ast-decl-span-fallback)
          report-expression
          -1))
      (+= data.frame-count 1)
      (set! data.current-scope scope))))

(define (compiler-semantic-fact-recorder-observe!
  [address : i64]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [event : tc.TcSemanticEvent]) : unit
  (let
    [recorder : CompilerSemanticFactRecorder
      (CompilerSemanticFactRecorder address)]
    ;; A must-use-only recorder drops binding and reference events; decide by
    ;; event kind before it touches the recorder's data.
    [binding-event? : bool
      (match (& event)
        [(or (Binding _ _ _ _ _ _) (BindingSite _)
             (BindingMaterialized _ _ _ _ _) (BindingImported _ _ _ _ _)
             (PersistentReference _ _) (Reference _ _) (ResolvedMember _))
          true]
        [_ false])]
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [_dropped : unit
      (when
        (and binding-event? (array-ref data-slot 0).must-use-only)
        (return unit))]
    [data (&mut (array-ref data-slot 0))]
    (match (owned_view.compiler-owned-shared-view event)
      [(tc.TcSemanticEvent.Declaration decls slot path decl)
        (compiler-semantic-fact-recorder-declaration!
          recorder
          ctx
          decls
          slot
          path
          decl)]
      [_
        (when
          data.recording
          (match event
            [(tc.TcSemanticEvent.BindingSite initializer)
              (when
                (> data.frame-count 0)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).binding-site
                  (match initializer
                    [(tc.TcMaybeAstSourceSpan.Some span) span]
                    [_ (ast.ast-decl-span-fallback)])))]
            [(tc.TcSemanticEvent.BindingMaterialized
                epoch
                slot
                generation
                store
                node)
              (let
                [binding : i64
                  (slot_index.get-value-or
                    (& data.slot-bindings)
                    (tuple epoch slot generation)
                    -1)]
                (when
                  (>= binding 0)
                  (in-arena
                    data.owner
                    (binding_index.insert-ref!
                      (&mut data.persistent-bindings)
                      (tuple store node)
                      binding))))]
            [(tc.TcSemanticEvent.BindingImported
                epoch
                slot
                generation
                store
                node)
              (let
                [binding : i64
                  (binding_index.get-value-or
                    (& data.persistent-bindings)
                    (tuple store node)
                    -1)]
                (when
                  (>= binding 0)
                  (in-arena
                    data.owner
                    (slot_index.insert-ref!
                      (&mut data.slot-bindings)
                      (tuple epoch slot generation)
                      binding))))]
            [(tc.TcSemanticEvent.PersistentReference store node)
              (when
                (> data.frame-count 0)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).reference-binding
                  (binding_index.get-value-or
                    (& data.persistent-bindings)
                    (tuple store node)
                    -1)))]
            [(tc.TcSemanticEvent.SpmdEnter)
              (when
                (>= data.spmd-depth (array-length data.spmd-functions))
                (in-arena data.owner (__tl_array-push! data.spmd-functions -1)))
              (set!
                (array-ref data.spmd-functions data.spmd-depth)
                (if data.discard-only
                  data.function-depth
                  data.current-function))
              (+= data.spmd-depth 1)]
            [(tc.TcSemanticEvent.SpmdLeave)
              (when (> data.spmd-depth 0) (-= data.spmd-depth 1))]
            [(tc.TcSemanticEvent.ScopeEnter scope)
              (set! data.current-scope scope)]
            [(tc.TcSemanticEvent.ScopeLeave)
              (set!
                data.current-scope
                (if (> data.frame-count 0)
                  (array-ref data.frames (- data.frame-count 1)).scope
                  -1))]
            [(tc.TcSemanticEvent.Reference key global)
              (when
                (> data.frame-count 0)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).reference-key
                  key)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).global-reference
                  global))]
            [(tc.TcSemanticEvent.ResolvedMember handle)
              (when
                (> data.frame-count 0)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).member-handle
                  handle))]
            [(tc.TcSemanticEvent.ExpansionEnter path name inner)
              (let
                [expansion : CompilerSemanticFactExpansion
                  (compiler-semantic-fact-expansion
                    ctx
                    (compiler-semantic-fact-current-expansion data)
                    path
                    name
                    inner)]
                (when
                  (>= data.expansion-depth (array-length data.expansions))
                  (in-arena
                    data.owner
                    (__tl_array-push! data.expansions expansion)))
                (set!
                  (array-ref data.expansions data.expansion-depth)
                  expansion)
                (+= data.expansion-depth 1))]
            [(tc.TcSemanticEvent.ExpansionLeave)
              (when (> data.expansion-depth 0) (-= data.expansion-depth 1))]
            [(tc.TcSemanticEvent.ExpressionEnter expression)
              (compiler-semantic-fact-recorder-enter! recorder ctx expression)]
            [(tc.TcSemanticEvent.SequenceResult expression last? required-unit?)
              (cond
                [required-unit?
                  (compiler-semantic-fact-set-result-use!
                    data
                    expression
                    CompilerSemanticValueUse.Unreliable)]
                [(not last?)
                  (compiler-semantic-fact-set-result-use!
                    data
                    expression
                    CompilerSemanticValueUse.Discarded)]
                [(> data.frame-count 0)
                  (set!
                    (array-ref data.frames (- data.frame-count 1)).sequence-tail
                    expression)]
                [else unit])]
            [(tc.TcSemanticEvent.Expression expression result dependent)
              (when
                (> (array-length data.coverage-positions) 0)
                (compiler-semantic-fact-record-coverage!
                  recorder
                  ctx
                  expression
                  (& result)))
              (when
                (> (array-length data.reborrow-positions) 0)
                (compiler-semantic-fact-record-reborrow!
                  recorder
                  ctx
                  env
                  expression
                  (& result)))
              (if (or
                (not data.must-use-only)
                (and
                  (not dependent)
                  (compiler-semantic-fact-marked-type? ctx (& result)))
                (and
                  data.propagation-facts
                  (compiler-semantic-fact-in-propagation-range?
                    (& data.propagation-ranges)
                    ctx
                    expression)))
                (compiler-semantic-fact-recorder-expression!
                  recorder
                  ctx
                  env
                  expression
                  result
                  dependent)
                (compiler-semantic-fact-set-result-use!
                  data
                  expression
                  CompilerSemanticValueUse.Unreliable))
              (compiler-semantic-fact-recorder-expression-leave! recorder)]
            [(tc.TcSemanticEvent.DiscardedValue expression ty)
              (compiler-semantic-fact-recorder-discarded-value!
                recorder
                ctx
                env
                expression
                ty)]
            [(tc.TcSemanticEvent.Declaration _ _ _ _) unit]
            [(tc.TcSemanticEvent.FunctionEnter name body _ ret)
              (if data.discard-only
                (+= data.function-depth 1)
                (compiler-semantic-fact-recorder-function-enter!
                  recorder
                  ctx
                  name
                  body
                  ret))]
            [(tc.TcSemanticEvent.FunctionLeave compatible? inferred-return)
              (if data.discard-only
                (when (> data.function-depth 0) (-= data.function-depth 1))
                (compiler-semantic-fact-recorder-function-leave!
                  recorder
                  ctx
                  compatible?
                  inferred-return))]
            [(tc.TcSemanticEvent.Binding epoch slot generation name _ _)
              (compiler-semantic-fact-recorder-binding!
                recorder
                ctx
                epoch
                slot
                generation
                name)
              (when
                (> data.frame-count 0)
                (set!
                  (array-ref data.frames (- data.frame-count 1)).binding-site
                  (ast.ast-decl-span-fallback)))]))])))

;; The expression starts inside one of the sorted, disjoint packed ranges.
(define (compiler-semantic-fact-in-propagation-range?
  [ranges : (& (__tl_dyn-array i64))]
  [ctx : tc.TcContext]
  [expression : i64]) : bool
  (if (= (array-length ranges) 0)
    false
    (match (tc.tc-expr-id-maybe-span (tc.tc-context-expr-bases ctx) expression)
      [(tc.TcMaybeAstSourceSpan.Some span)
        (let
          [position : i64
            (+
              (* (cast span.start-line : i64) 1048576)
              (cast span.start-col : i64))]
          [low : i64 0]
          [high : i64 (/ (array-length ranges) 2)]
          ;; `low` ends as the number of ranges starting at or before it.
          (while (< low high)
            (let
              [middle : i64 (/ (+ low high) 2)]
              (if (<= (array-ref ranges (* 2 middle)) position)
                (set! low (+ middle 1))
                (set! high middle))))
          (and (> low 0) (<= position (array-ref ranges (- (* 2 low) 1)))))]
      [(tc.TcMaybeAstSourceSpan.No) false])))

;; Give the recorder the sorted packed scrutinee start positions whose enum
;; coverage it records. Never called when the covered-match-arm lint is off.
(define (compiler-semantic-fact-positions-copy
  [positions : (& positions (__tl_dyn-array i64))]) : (__tl_dyn-array i64)
  (let
    [copy : (__tl_dyn-array i64) (__tl_make-array i64 (array-length positions))]
    (for [index (iterator.range 0 (array-length positions))]
      (set! (array-ref copy index) (array-ref positions index)))
    copy))

(define (compiler-semantic-fact-position-listed?
  [positions : (& positions (__tl_dyn-array i64))]
  [position : i64]) : bool
  (let
    [low : i64 0]
    [high : i64 (array-length positions)]
    (while (< low high)
      (let
        [middle : i64 (/ (+ low high) 2)]
        (if (< (array-ref positions middle) position)
          (set! low (+ middle 1))
          (set! high middle))))
    (and
      (< low (array-length positions))
      (= (array-ref positions low) position))))

;; The defenum handle behind references and regions of `ty`, or -1.
(define (compiler-semantic-fact-enum-handle
  [ctx : tc.TcContext]
  [ty : (& ty ast.AstType)]) : i64
  (match ty
    [(or (ast.AstType.Ref _ inner) (ast.AstType.MutRef _ inner)
         (ast.AstType.Region _ inner))
      (compiler-semantic-fact-enum-handle
        ctx
        (& (tc.tc-context-type-get ctx inner)))]
    [(or (ast.AstType.Enum name) (ast.AstType.EnumArgs name _)
         (ast.AstType.Var name) (ast.AstType.VarArgs name _))
      (let
        [handle : i64
          (tc.tc-resolve-type-name-symbol-lookup-id
            (tc.tc-job-state-nominal-cache (tc.tc-context-job-state ctx))
            (tc.tc-context-symbols ctx)
            (ast.ast-nominal-name-id-key name))]
        (if (and
          (csym.compiler-symbols-handle-found? handle)
          (=
            (csym.compiler-symbol-handle-kind handle)
            (csym.compiler-symbol-kind-defenum)))
          handle
          -1))]
    [_ -1]))

;; Enums one file's coverage table may describe.
(define compiler-semantic-coverage-enum-limit : i64
  256)

;; The table index of `handle`, appended as a pending entry when new; -1 past
;; the limit.
(define (compiler-semantic-fact-coverage-slot
  [storage : (&mut storage CompilerSemanticFactStorage)]
  [handle : i64]) : i64
  (for [index (iterator.range 0 (array-length storage.coverage-handles))]
    (when (= (array-ref storage.coverage-handles index) handle) (return index)))
  (if (>=
    (array-length storage.coverage-handles)
    compiler-semantic-coverage-enum-limit)
    -1
    (begin
      (__tl_array-push! storage.coverage-handles handle)
      (__tl_array-push!
        storage.coverage-enums
        (CompilerSemanticCoverageEnum
          ""
          (__tl_make-array CompilerSemanticCoverageVariant 0)))
      (- (array-length storage.coverage-handles) 1))))

;; The declared variants of the enum `handle` names.
(define (compiler-semantic-fact-coverage-enum
  [ctx : tc.TcContext]
  [storage : (&mut storage CompilerSemanticFactStorage)]
  [handle : i64]) : CompilerSemanticCoverageEnum
  (let
    [declaration : i64 (csym.compiler-symbol-handle-index handle)]
    [symbols : (& ctx csym.CompilerSymbols) (tc.tc-context-symbols ctx)]
    [local? : bool (tc.tc-current-module-handle? ctx handle)]
    [name : String
      (string.copy
        (ci.intern-str
          (csym.compiler-symbols-decl-name-id-at-index symbols declaration)))]
    (match (tc.tc-context-enum-variants-at-handle
      ctx
      handle
      -1
      (string.copy (& name)))
      [(Ok defs)
        ;; Each declared variant fills its own slot of an exact-size array.
        (let
          [variants : (__tl_dyn-array CompilerSemanticCoverageVariant)
            (__tl_make-array CompilerSemanticCoverageVariant defs.len)]
          (for [index (iterator.range 0 defs.len)]
            (match (& (array-ref defs.slots index))
              [(ast.AstVariantDef.Def variant types _)
                (let
                  [payload : (__tl_dyn-array i64)
                    (__tl_make-array i64 types.len)]
                  (for [slot (iterator.range 0 types.len)]
                    (set!
                      (array-ref payload slot)
                      (if local?
                        (let
                          [inner : i64
                            (compiler-semantic-fact-enum-handle
                              ctx
                              (&
                                (tc.tc-context-type-get
                                  ctx
                                  (array-ref types.slots slot))))]
                          (if (< inner 0)
                            -1
                            (compiler-semantic-fact-coverage-slot storage inner)))
                        -1)))
                  (set!
                    (array-ref variants index)
                    (CompilerSemanticCoverageVariant
                      (string.copy (ci.intern-str variant))
                      payload)))]))
          (CompilerSemanticCoverageEnum name variants))]
      [(Err _)
        (CompilerSemanticCoverageEnum
          name
          (__tl_make-array CompilerSemanticCoverageVariant 0))])))

;; The table index of `root`, describing it and every payload enum it reaches
;; on first use; -1 when the table is full.
(define (compiler-semantic-fact-coverage-root!
  [ctx : tc.TcContext]
  [storage : (&mut storage CompilerSemanticFactStorage)]
  [root : i64]) : i64
  (let
    [next : i64 (array-length storage.coverage-handles)]
    [index : i64 (compiler-semantic-fact-coverage-slot storage root)]
    (while (< next (array-length storage.coverage-handles))
      (let
        [entry : CompilerSemanticCoverageEnum
          (compiler-semantic-fact-coverage-enum
            ctx
            storage
            (array-ref storage.coverage-handles next))]
        (set! (array-ref storage.coverage-enums next) entry)
        (+= next 1)))
    index))

;; Record the enum coverage of an expression that starts at a listed scrutinee
;; position and resolves to an enum.
(define (compiler-semantic-fact-record-coverage!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [expression : i64]
  [result : (& result tc.ResultTcType)]) : unit
  (match (tc.tc-expr-id-maybe-span (tc.tc-context-expr-bases ctx) expression)
    [(tc.TcMaybeAstSourceSpan.Some span)
      (let
        [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
          (compiler-semantic-fact-recorder-slot recorder)]
        [data (&mut (array-ref data-slot 0))]
        (when
          (and
            (not data.sealed)
            (compiler-semantic-fact-position-listed?
              (& data.coverage-positions)
              (+
                (* (cast span.start-line : i64) 1048576)
                (cast span.start-col : i64))))
          (match result
            [(tc.ResultTcType.Ok resolved)
              (let
                [handle : i64 (compiler-semantic-fact-enum-handle ctx resolved)]
                (when
                  (>= handle 0)
                  (in-arena
                    data.owner
                    (let
                      [root : i64
                        (compiler-semantic-fact-coverage-root!
                          ctx
                          (&mut data.facts)
                          handle)]
                      (when
                        (>= root 0)
                        (__tl_array-push!
                          data.facts.coverage
                          (CompilerSemanticCoverageFact
                            (string.copy (& data.request-path))
                            span
                            root)))))))]
            [(tc.ResultTcType.Err _) unit])))]
    [(tc.TcMaybeAstSourceSpan.No) unit]))

;; Whether `expression` is source code or a source macro argument, by the
;; provenance its observation frame has or would have. A call a macro
;; template spells may treat its operands as syntax.
(define (compiler-semantic-fact-reborrow-source?
  [ctx : tc.TcContext]
  [data : (& data CompilerSemanticFactRecorderData)]
  [expression : i64]) : bool
  (match (compiler-semantic-fact-expression-expansion
    ctx
    expression
    (compiler-semantic-fact-current-expansion data)).provenance
    [(or (CompilerSemanticFactProvenance.Source)
         (CompilerSemanticFactProvenance.MacroArgument))
      true]
    [_ false]))

;; Whether `name` heads a call of a declared function or a function value.
;; Such a call reborrows a `&mut` argument passed bare, and weakens it where a
;; `&` is expected; builtins and other forms may move it instead.
(define (compiler-semantic-fact-reborrow-callee?
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [name : i64]) : bool
  (or
    (>= (tc.tc-selected-call-declared-function ctx env name) 0)
    (match (tc.tc-lookup-visible-id ctx env name)
      [(tc.ResultTcType.Ok ty)
        (match (tc.tc-type-strip-region ty)
          [(ast.AstType.Func _ _) true]
          [_ false])]
      [_ false])))

;; For the call argument `arg`: 1 when it is `(& r)` or `(&mut r)` and `r`
;; is already a `&mut` reference, 0 when it is `(& r)` and `r` a `&` one,
;; -1 for any other such borrow of a name, else -2. A `String` referent borrows as `str`, and a fixed array unsizes
;; only through an explicit borrow, so neither is reported.
(define (compiler-semantic-fact-reborrow-kind
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [arg : i64]) : i64
  (let
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    (match (ast.ast-expr-unspan-with-pools
      (& pools)
      (& (tc.tc-context-expr-get ctx arg)))
      [(ast.AstExpr.Borrow mutable lifetime operand)
        (let
          [name : i64
            (if (= lifetime ast.ast-borrow-lifetime-id-absent)
              (match (ast.ast-expr-unspan-with-pools
                (& pools)
                (& (tc.tc-context-expr-get ctx operand)))
                [(ast.AstExpr.Var name) name]
                [_ -1])
              -1)]
          (if (< name 0)
            -2
            (match (tc.tc-lookup-visible-id ctx env name)
              [(tc.ResultTcType.Ok ty)
                (let
                  [source : ast.AstType (tc.tc-type-strip-region ty)]
                  [kind : i64
                    (match (& source)
                      [(ast.AstType.Ref _ _)
                        (if mutable
                          -1
                          0)]
                      [(ast.AstType.MutRef _ _) 1]
                      [_ -1])]
                  [referent : i64
                    (match (& source)
                      [(or (ast.AstType.Ref _ inner)
                           (ast.AstType.MutRef _ inner))
                        inner]
                      [_ -1])]
                  (if (or (< kind 0) (< referent 0))
                    -1
                    (let
                      [referent-ty : ast.AstType
                        (tc.tc-type-strip-region
                          (tc.tc-context-type-get ctx referent))]
                      (if (or
                        (tc.tc-poison-type?
                          (ast.clone-ast-type (& referent-ty)))
                        (match (& referent-ty)
                          [(or (ast.AstType.String) (ast.AstType.Array _ _))
                            true]
                          [_ false]))
                        -1
                        kind))))]
              [_ -1])))]
      [_ -2])))

;; The source span of `expression`, or of the parser node that owns it: an
;; operand may be checked through its unwrapped node.
(define (compiler-semantic-fact-reborrow-span
  [ctx : tc.TcContext]
  [expression : i64]) : tc.TcMaybeAstSourceSpan
  (match (tc.tc-expr-id-maybe-span (tc.tc-context-expr-bases ctx) expression)
    [(tc.TcMaybeAstSourceSpan.Some span) (tc.TcMaybeAstSourceSpan.Some span)]
    [(tc.TcMaybeAstSourceSpan.No)
      (let
        [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
        [owner : i64
          (ast.ast-node-pool-context-expr-source-owner (& pools) expression)]
        (if (or (< owner 0) (= owner expression))
          tc.TcMaybeAstSourceSpan.No
          (tc.tc-expr-id-maybe-span (tc.tc-context-expr-bases ctx) owner)))]))

;; At each check of a listed call, record for every direct argument `(& r)`
;; or `(&mut r)` whether it can pass `r` itself: only when the call checked,
;; source code spells it and its callee reborrows. Runs for every checked
;; expression, so anything but a call returns before the span lookup.
(define (compiler-semantic-fact-record-reborrow!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [expression : i64]
  [result : (& result tc.ResultTcType)]) : unit
  (let
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    (match (ast.ast-expr-unspan-with-pools
      (& pools)
      (& (tc.tc-context-expr-get ctx expression)))
      [(ast.AstExpr.Call head args)
        (match (compiler-semantic-fact-reborrow-span ctx expression)
          [(tc.TcMaybeAstSourceSpan.Some span)
            (let
              [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
                (compiler-semantic-fact-recorder-slot recorder)]
              [data (&mut (array-ref data-slot 0))]
              (when
                (and
                  (not data.sealed)
                  (compiler-semantic-fact-position-listed?
                    (& data.reborrow-positions)
                    (+
                      (* (cast span.start-line : i64) 1048576)
                      (cast span.start-col : i64))))
                (let
                  [head-id : i64 (tc.tc-call-head-var-id ctx head)]
                  [eligible : bool
                    (and
                      (match result
                        [(tc.ResultTcType.Ok resolved)
                          (not
                            (tc.tc-poison-type? (ast.clone-ast-type resolved)))]
                        [(tc.ResultTcType.Err _) false])
                      (compiler-semantic-fact-reborrow-source?
                        ctx
                        data
                        expression)
                      (>= head-id 0)
                      (compiler-semantic-fact-reborrow-callee?
                        ctx
                        env
                        (tc.tc-expr-var-name-id
                          (tc.tc-context-expr-bases ctx)
                          (tc.tc-context-expr-get ctx head-id))))]
                  (for [index (iterator.range 0 args.len)]
                    (let
                      [arg : i64 (ast.ast-expr-list-get (& args) index -1)]
                      [kind : i64
                        (compiler-semantic-fact-reborrow-kind ctx env arg)]
                      (when
                        (>= kind -1)
                        (match (compiler-semantic-fact-reborrow-span ctx arg)
                          [(tc.TcMaybeAstSourceSpan.Some arg-span)
                            (in-arena
                              data.owner
                              (__tl_array-push!
                                data.facts.reborrows
                                (CompilerSemanticReborrowFact
                                  (string.copy (& data.request-path))
                                  arg-span
                                  (and eligible (>= kind 0))
                                  (= kind 1))))]
                          [(tc.TcMaybeAstSourceSpan.No) unit])))))))]
          [(tc.TcMaybeAstSourceSpan.No) unit])]
      [_ unit])))

(define (compiler-semantic-fact-recorder-observer
  [recorder : CompilerSemanticFactRecorder]) : tc.TcSemanticObserver
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (& (array-ref data-slot 0))]
    [observer
      (tc.tc-semantic-observer-new
        recorder.address
        compiler-semantic-fact-recorder-observe!)]
    (when
      data.must-use-only
      (for [index (iterator.range 0 (array-length data.sources))]
        (tc.tc-semantic-observer-limit-to-source!
          observer
          (string.copy (& (array-ref data.sources index).path)))))
    (when
      data.discard-only
      (tc.tc-semantic-observer-set-discard-only! observer true))
    observer))

(define (compiler-semantic-fact-recorder-finish!
  [recorder : CompilerSemanticFactRecorder]) : CompilerSemanticFacts
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    (unless
      data.must-use-only
      (compiler-semantic-fact-complete-identities! data))
    (set! data.sealed true)
    ;; Parser identities are only recording scratch. The published records
    ;; contain owned spellings and spans, never these generation-bound ids.
    (set! data.origins (__tl_make-array parser.CompilerParseSemanticOrigin 0))
    (set! data.origin-used (__tl_make-array bool 0))
    (CompilerSemanticFacts recorder.address)))

(define (compiler-semantic-fact-complete-identity
  [data : (& data CompilerSemanticFactRecorderData)]
  [identity : CompilerSemanticFactIdentity]) : CompilerSemanticFactIdentity
  (let
    [index : i64
      (fact_index.get-value-or
        (& data.declaration-origin-index)
        identity.handle
        -1)]
    (if (and (>= index 0) (< index (array-length data.declaration-origins)))
      (clone-compiler-semantic-fact-identity
        (& (array-ref data.declaration-origins index)))
      identity)))

(define (compiler-semantic-fact-complete-identities!
  [data : (&mut data CompilerSemanticFactRecorderData)]) : unit
  (let
    [i : i64 0]
    (in-arena
      data.owner
      (while (< i data.facts.expression-count)
        (let
          [fact : CompilerSemanticExpressionFact
            (owned_view.compiler-owned-array-element-shared-view
              data.facts.expressions
              i)]
          (set!
            fact.resolved-value
            (compiler-semantic-fact-complete-identity data fact.resolved-value))
          (set!
            fact.resolved-type.nominal
            (compiler-semantic-fact-complete-identity
              data
              fact.resolved-type.nominal))
          (set! (array-ref data.facts.expressions i) fact)
          (+= i 1)))
      (set! i 0)
      (while (< i data.facts.function-count)
        (let
          [function : CompilerSemanticFactFunction
            (owned_view.compiler-owned-array-element-shared-view
              data.facts.functions
              i)]
          (set!
            function.identity
            (compiler-semantic-fact-complete-identity data function.identity))
          (set!
            function.return-type.nominal
            (compiler-semantic-fact-complete-identity
              data
              function.return-type.nominal))
          (set! (array-ref data.facts.functions i) function)
          (+= i 1))))))

(define (compiler-semantic-fact-type
  [ctx : tc.TcContext]
  [ty : ast.AstType]
  [path : String]) : CompilerSemanticFactType
  (let
    [resolved : ast.AstType ty]
    [name : i64 (compiler-semantic-fact-direct-nominal-name ctx (& resolved))]
    [identity : CompilerSemanticFactIdentity
      (if (>= name 0)
        (compiler-semantic-fact-handle-identity
          ctx
          (tc.tc-resolve-type-name-symbol-lookup-id
            (tc.tc-job-state-nominal-cache (tc.tc-context-job-state ctx))
            (tc.tc-context-symbols ctx)
            (ast.ast-nominal-name-id-key name))
          path)
        (compiler-semantic-fact-identity-empty))]
    (CompilerSemanticFactType (tc.tc-type-render resolved) identity)))

(define (compiler-semantic-fact-must-use
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [ty : ast.AstType]
  [declaration : i64]
  [early-exit-allowed? : bool]) : CompilerSemanticMustUse
  (match (csym.compiler-symbols-decl-at-index
    (tc.tc-context-symbols ctx)
    declaration)
    [(Ok decl)
      (if (ast.ast-decl-must-use? (& decl))
        (match (tc.tc-current-return-type env)
          [(tc.ResultTcType.Ok ret)
            (match (tc.tc-try-query
              ctx
              ty
              ret
              (if early-exit-allowed?
                tc.TcTryEarlyExitContext.TcTryEarlyExitAllowed
                tc.TcTryEarlyExitContext.TcTryEarlyExitForbiddenSpmd))
              [(tc.TcTryQueryResult.TcTryQueryCompatible
                  (tc.TcResultInfo.TcResultInfo
                    (tc.TcTryKind.TcTryResult)
                    _
                    _
                    _
                    _
                    _)
                  _)
                CompilerSemanticMustUse.Propagate]
              [(tc.TcTryQueryResult.TcTryQueryIncompatible
                  (tc.TcTryCarrierClassification.TcTryCarrier
                    (tc.TcResultInfo.TcResultInfo
                      (tc.TcTryKind.TcTryResult)
                      _
                      _
                      _
                      _
                      _))
                  _
                  _)
                CompilerSemanticMustUse.Result]
              [_ CompilerSemanticMustUse.Marked])]
          [_ CompilerSemanticMustUse.Marked])
        CompilerSemanticMustUse.Unmarked)]
    [(Err _) CompilerSemanticMustUse.Unmarked]))

(define (compiler-semantic-fact-recorder-expression-leave!
  [recorder : CompilerSemanticFactRecorder]) : unit
  (let
    [ready-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [ready (&mut (array-ref ready-slot 0))]
    (when (> ready.frame-count 0) (-= ready.frame-count 1))
    (set!
      ready.current-scope
      (if (> ready.frame-count 0)
        (array-ref ready.frames (- ready.frame-count 1)).scope
        (if (>= ready.current-function 0)
          (array-ref ready.facts.functions ready.current-function).body
          -1)))))

(define (compiler-semantic-fact-marked-ast-type?
  [ctx : tc.TcContext]
  [ty : (& ty ast.AstType)]) : bool
  (let
    [name : i64 (compiler-semantic-fact-direct-nominal-name ctx ty)]
    (if (< name 0)
      false
      (let
        [symbols (tc.tc-context-symbols ctx)]
        [handle : i64
          (tc.tc-resolve-type-name-symbol-lookup-id
            (tc.tc-job-state-nominal-cache (tc.tc-context-job-state ctx))
            symbols
            (ast.ast-nominal-name-id-key name))]
        (if (csym.compiler-symbols-handle-found? handle)
          (match (csym.compiler-symbols-decl-at-index
            symbols
            (csym.compiler-symbol-handle-index handle))
            [(Ok decl) (ast.ast-decl-must-use? (& decl))]
            [_ false])
          false)))))

(define (compiler-semantic-fact-marked-type?
  [ctx : tc.TcContext]
  [result : (& result tc.ResultTcType)]) : bool
  (match result
    [(tc.ResultTcType.Ok ty) (compiler-semantic-fact-marked-ast-type? ctx ty)]
    [_ false]))

(defstruct CompilerSemanticFactLocation
  (provenance CompilerSemanticFactProvenance)
  (expansion-path i64)
  (span ast.AstSourceSpan))

;; Walk transparent `Spanned` / `Ann` / `MacroExpansion` wrappers to match the
;; full recorder's `wrapper-result-index` promotion of a `MacroArgument` operand.
(define (compiler-semantic-fact-discard-location
  [ctx : tc.TcContext]
  [pools : (& pools ast.AstNodePoolContext)]
  [expression : i64]
  [current : CompilerSemanticFactExpansion]) : CompilerSemanticFactLocation
  (let
    [expansion : CompilerSemanticFactExpansion
      (compiler-semantic-fact-expression-expansion ctx expression current)]
    [span : ast.AstSourceSpan
      (match (& expansion.provenance)
        [(MacroArgument)
          (match (ast.ast-node-pool-context-expr-view-span pools expression)
            [(ast.AstMaybeSourceSpan.Some own) own]
            [_ (ast.ast-decl-span-fallback)])]
        [_
          (match (tc.tc-expr-id-maybe-span
            (tc.tc-context-expr-bases ctx)
            expression)
            [(tc.TcMaybeAstSourceSpan.Some source) source]
            [(tc.TcMaybeAstSourceSpan.No) (ast.ast-source-span 0 0 0 0)])])]
    [provenance : CompilerSemanticFactProvenance
      (if (> span.start-line 0)
        expansion.provenance
        (match expansion.provenance
          [(CompilerSemanticFactProvenance.Synthetic)
            CompilerSemanticFactProvenance.Synthetic]
          [_ CompilerSemanticFactProvenance.Unknown]))]
    (match (& provenance)
      [(or (Synthetic) (Unknown))
        (let
          [fallback : CompilerSemanticFactLocation
            (CompilerSemanticFactLocation provenance expansion.path span)]
          (match (tc.tc-context-expr-get ctx expression)
            [(ast.AstExpr.Spanned inner _)
              (let
                [child : CompilerSemanticFactLocation
                  (match (tc.tc-context-expr-get ctx inner)
                    [(ast.AstExpr.MacroExpansion expanded prov name)
                      (compiler-semantic-fact-discard-location
                        ctx
                        pools
                        expanded
                        (compiler-semantic-fact-expansion
                          ctx
                          current
                          (tc.macro-expansion-origin-path-id prov)
                          name
                          expanded))]
                    [_
                      (compiler-semantic-fact-discard-location
                        ctx
                        pools
                        inner
                        current)])]
                (match (& child.provenance)
                  [(MacroArgument)
                    (if (> child.span.start-line 0)
                      child
                      fallback)]
                  [_ fallback]))]
            [(ast.AstExpr.MacroExpansion expanded prov name)
              (let
                [child : CompilerSemanticFactLocation
                  (compiler-semantic-fact-discard-location
                    ctx
                    pools
                    expanded
                    (compiler-semantic-fact-expansion
                      ctx
                      current
                      (tc.macro-expansion-origin-path-id prov)
                      name
                      expanded))]
                (match (& child.provenance)
                  [(MacroArgument)
                    (if (> child.span.start-line 0)
                      child
                      fallback)]
                  [_ fallback]))]
            [(ast.AstExpr.Ann inner _)
              (let
                [child : CompilerSemanticFactLocation
                  (compiler-semantic-fact-discard-location
                    ctx
                    pools
                    inner
                    current)]
                (match (& child.provenance)
                  [(MacroArgument)
                    (if (> child.span.start-line 0)
                      child
                      fallback)]
                  [_ fallback]))]
            [_ fallback]))]
      [_ (CompilerSemanticFactLocation provenance expansion.path span)])))

(define (compiler-semantic-fact-recorder-discarded-value!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [expression : i64]
  [ty : ast.AstType]) : unit
  (unless (compiler-semantic-fact-marked-ast-type? ctx (& ty)) (return unit))
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [fact : CompilerSemanticExpressionFact
      (let
        [data (& (array-ref data-slot 0))]
        [forbidden? : bool
          (and
            (> data.spmd-depth 0)
            (=
              (array-ref data.spmd-functions (- data.spmd-depth 1))
              data.function-depth))]
        [early-exit-allowed? : bool
          (and (> data.function-depth 0) (not forbidden?))]
        [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
        [location : CompilerSemanticFactLocation
          (compiler-semantic-fact-discard-location
            ctx
            (& pools)
            expression
            (compiler-semantic-fact-current-expansion data))]
        (in-arena
          data.owner
          (let
            [fact-ty : CompilerSemanticFactType
              (compiler-semantic-fact-type
                ctx
                (ast.clone-ast-type (& ty))
                (string.copy (& data.current-path)))]
            [must-use : CompilerSemanticMustUse
              (if (< fact-ty.nominal.declaration 0)
                CompilerSemanticMustUse.Unmarked
                (compiler-semantic-fact-must-use
                  ctx
                  env
                  (ast.clone-ast-type (& ty))
                  fact-ty.nominal.declaration
                  early-exit-allowed?))]
            [must-use-type : String
              (match (& must-use)
                [(Unmarked) ""]
                [_
                  (tc.tc-type-render
                    (tc.tc-type-strip-region (ast.clone-ast-type (& ty))))])]
            [path : String
              (compiler-semantic-fact-expansion-path
                data
                location.expansion-path)]
            (CompilerSemanticExpressionFact
              expression
              fact-ty
              (compiler-semantic-fact-identity-empty)
              (if (> data.function-depth 0)
                0
                -1)
              -1
              path
              location.span
              location.provenance
              CompilerSemanticFactReliability.Reliable
              early-exit-allowed?
              CompilerSemanticTryFact.NotTry
              CompilerSemanticValueUse.Discarded
              expression
              -1
              must-use
              must-use-type))))]
    (compiler-semantic-fact-recorder-store! recorder fact)))

(define (compiler-semantic-fact-recorder-expression!
  [recorder : CompilerSemanticFactRecorder]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [expression : i64]
  [result : tc.ResultTcType]
  [dependent : bool]) : unit
  (let
    [data-slot : (__tl_dyn-array CompilerSemanticFactRecorderData)
      (compiler-semantic-fact-recorder-slot recorder)]
    [data (&mut (array-ref data-slot 0))]
    [diagnostic-span : ast.AstSourceSpan
      (match (tc.tc-expr-id-maybe-span
        (tc.tc-context-expr-bases ctx)
        expression)
        [(tc.TcMaybeAstSourceSpan.Some source) source]
        [(tc.TcMaybeAstSourceSpan.No) (ast.ast-source-span 0 0 0 0)])]
    [ty : CompilerSemanticFactType
      (match (owned_view.compiler-owned-shared-view result)
        [(tc.ResultTcType.Ok resolved)
          (if (tc.tc-poison-type?
            (owned_view.compiler-owned-shared-view resolved))
            (compiler-semantic-fact-type-empty)
            (compiler-semantic-fact-type
              ctx
              resolved
              (owned_view.compiler-owned-reference-shared-view
                (& data.current-path))))]
        [(tc.ResultTcType.Err _) (compiler-semantic-fact-type-empty)])]
    [reliability : CompilerSemanticFactReliability
      (match (& result)
        [(tc.ResultTcType.Err _)
          (if dependent
            CompilerSemanticFactReliability.Dependent
            CompilerSemanticFactReliability.Unresolved)]
        [(tc.ResultTcType.Ok resolved)
          (cond
            [(tc.tc-poison-type? (ast.clone-ast-type resolved))
              CompilerSemanticFactReliability.Poisoned]
            [dependent CompilerSemanticFactReliability.Dependent]
            [else CompilerSemanticFactReliability.Reliable])])]
    [value : CompilerSemanticFactIdentity
      (if (>= data.frame-count 1)
        (compiler-semantic-fact-expression-identity recorder ctx env expression)
        (compiler-semantic-fact-identity-empty))]
    [frame : CompilerSemanticFactFrame
      (if (> data.frame-count 0)
        (owned_view.compiler-owned-array-element-shared-view
          data.frames
          (- data.frame-count 1))
        (CompilerSemanticFactFrame
          expression
          data.current-function
          data.current-scope
          false
          CompilerSemanticFactProvenance.Unknown
          -1
          -1
          -1
          false
          -1
          (ast.ast-decl-span-fallback)
          expression
          -1))]
    [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
    [source-owner : i64
      (ast.ast-node-pool-context-expr-source-owner (& pools) expression)]
    [span : ast.AstSourceSpan
      (match (& frame.provenance)
        [(MacroArgument)
          ;; A descendant span used for diagnostics is not an editable
          ;; location for the expression that actually produced the value.
          (match (ast.ast-node-pool-context-expr-view-span (& pools) expression)
            [(ast.AstMaybeSourceSpan.Some own) own]
            [_ (ast.ast-decl-span-fallback)])]
        [_ diagnostic-span])]
    [provenance : CompilerSemanticFactProvenance
      (if (> span.start-line 0)
        frame.provenance
        (match frame.provenance
          [(CompilerSemanticFactProvenance.Synthetic)
            CompilerSemanticFactProvenance.Synthetic]
          [_ CompilerSemanticFactProvenance.Unknown]))]
    [argument : i64
      (match (& provenance)
        [(or (Synthetic) (Unknown))
          (compiler-semantic-fact-wrapper-result-index
            ctx
            (& data.facts)
            expression)]
        [_ -1])]
    [report-argument? : bool
      (and
        (>= argument 0)
        (match (& (array-ref data.facts.expressions argument).provenance)
          [(MacroArgument)
            (> (array-ref data.facts.expressions argument).span.start-line 0)]
          [_ false]))]
    [must-use : CompilerSemanticMustUse
      (if (< ty.nominal.declaration 0)
        CompilerSemanticMustUse.Unmarked
        (match (& result)
          [(tc.ResultTcType.Ok resolved)
            (compiler-semantic-fact-must-use
              ctx
              env
              (ast.clone-ast-type resolved)
              ty.nominal.declaration
              (and (>= frame.function 0) (not frame.forbidden)))]
          [_ CompilerSemanticMustUse.Unmarked]))]
    [must-use-type : String
      (match (& must-use)
        [(Unmarked) ""]
        [_
          (match (& result)
            [(tc.ResultTcType.Ok resolved)
              (compiler-semantic-fact-source-type-text
                data
                (tc.tc-type-render
                  (tc.tc-type-strip-region (ast.clone-ast-type resolved))))]
            [_ ""])])]
    [try-fact : CompilerSemanticTryFact
      (compiler-semantic-fact-try-query
        ctx
        env
        expression
        frame.forbidden
        data.propagation-facts)]
    (in-arena
      data.owner
      (let
        [fact : CompilerSemanticExpressionFact
          (CompilerSemanticExpressionFact
            expression
            (clone-compiler-semantic-fact-type (& ty))
            (clone-compiler-semantic-fact-identity (& value))
            frame.function
            frame.scope
            (if report-argument?
              (string.copy (& (array-ref data.facts.expressions argument).path))
              (compiler-semantic-fact-expansion-path data frame.expansion-path))
            (if report-argument?
              (array-ref data.facts.expressions argument).span
              span)
            (if report-argument?
              CompilerSemanticFactProvenance.MacroArgument
              provenance)
            reliability
            (and (>= frame.function 0) (not frame.forbidden))
            (clone-compiler-semantic-try-fact (& try-fact))
            (match (& reliability)
              [(Reliable) CompilerSemanticValueUse.Consumed]
              [_ CompilerSemanticValueUse.Unreliable])
            frame.report-expression
            frame.sequence-tail
            must-use
            (string.copy (& must-use-type)))]
        (compiler-semantic-fact-recorder-store!
          recorder
          (owned_view.compiler-owned-shared-view fact))
        (when
          (and (>= source-owner 0) (!= source-owner expression))
          (set! fact.expression source-owner)
          (compiler-semantic-fact-recorder-store! recorder fact))))))

;; The collector is opt-in at the import boundary as well as at runtime. The
;; ordinary CLI imports the checked pipeline without loading these records.
(defstruct CompilerSemanticCheckRequest
  (input check.CompilerSemanticCheckInput)
  (stdlib-roots svec.Vec)
  (cfgs sym_i64_env.SymI64Env)
  (job-state tc.TcJobState)
  (facts-arena arena.Arena)
  (checked-generated-source bool)
  (must-use-only bool)
  ;; Packed match ranges for the manual-result-propagation lint; empty for
  ;; every other caller, which keeps the recorder unchanged.
  (propagation-ranges (__tl_dyn-array i64))
  ;; Sorted packed scrutinee start positions for the covered-match-arm lint;
  ;; empty for every other caller, which keeps the recorder unchanged.
  (coverage-positions (__tl_dyn-array i64))
  ;; Sorted packed start positions of the calls the redundant-reborrow lint
  ;; reads; empty for every other caller.
  (reborrow-positions (__tl_dyn-array i64))
  (consumer-context i64)
  (consumer (-> i64 (& facts CompilerSemanticFacts) unit)))

(defstruct CompilerSemanticConsumerHandoff
  (recorder CompilerSemanticFactRecorder)
  (facts-arena arena.Arena)
  (context i64)
  (consumer (-> i64 (& facts CompilerSemanticFacts) unit)))

(define (compiler-semantic-consumer-handoff [context : i64]) : unit
  (let
    [handoff : CompilerSemanticConsumerHandoff
      (unsafe
        (ptr-read
          (int->ptr
            (cast context : u64)
            : (Ptr CompilerSemanticConsumerHandoff))))]
    [facts : CompilerSemanticFacts
      (in-arena
        handoff.facts-arena
        (compiler-semantic-fact-recorder-finish! handoff.recorder))]
    (handoff.consumer handoff.context (& facts))))

;: Observe one check with a fact recorder for the requested `sources` (at
;: least one); once the check ends, `consumer` receives the finished facts in
;: `facts-arena`.
(define (compiler-semantic-check-observation
  [sources : (& (__tl_dyn-array CompilerSemanticFactSource))]
  [facts-arena : arena.Arena]
  [must-use-only : bool]
  [consumer-context : i64]
  [consumer : (-> i64 (& facts CompilerSemanticFacts) unit)]) : check.CompilerCheckObservation
  (let
    [owner : arena.Arena
      (unsafe
        (arena.from-raw-handle (arena.raw-handle facts-arena)))]
    [recorder : CompilerSemanticFactRecorder
      (in-arena
        owner
        (compiler-semantic-fact-recorder-new sources must-use-only))]
    [observer : tc.TcSemanticObserver
      (in-arena owner (compiler-semantic-fact-recorder-observer recorder))]
    [handoff : (__tl_dyn-array CompilerSemanticConsumerHandoff)
      (in-arena
        owner
        (__tl_make-array
          (CompilerSemanticConsumerHandoff
            recorder
            owner
            consumer-context
            consumer)))]
    ;; The observer and handoff live in `facts-arena`; only their addresses
    ;; leave this function.
    (check.CompilerCheckObservation
      (tc.TcSemanticObserver observer.address)
      (not must-use-only)
      (unsafe
        (cast (ptr->int (__tl_array-data handoff)) : i64))
      compiler-semantic-consumer-handoff)))

(define (compiler-check-semantic-request
  [request : CompilerSemanticCheckRequest]) : check.ResultCompilerCheck
  (let
    [entry-path : String
      (match (owned_view.compiler-owned-shared-view request.input)
        [(or (check.CompilerSemanticCheckInput.Source path _)
             (check.CompilerSemanticCheckInput.PreparedSource path _ _)
             (check.CompilerSemanticCheckInput.PreparedPackageSource
               path
               _
               _
               _
               _
               _) (check.CompilerSemanticCheckInput.File path)
             (check.CompilerSemanticCheckInput.PackageEntry path _ _ _))
          path])]
    (check.compiler-check-observed-request
      (check.CompilerObservedCheckRequest
        request.input
        request.stdlib-roots
        request.cfgs
        request.job-state
        (compiler-semantic-check-observation
          (&
            (__tl_make-array
              (CompilerSemanticFactSource
                entry-path
                request.propagation-ranges
                request.coverage-positions
                request.reborrow-positions
                request.checked-generated-source)))
          request.facts-arena
          request.must-use-only
          request.consumer-context
          request.consumer)))))