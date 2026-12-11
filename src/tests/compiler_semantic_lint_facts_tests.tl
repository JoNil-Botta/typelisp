(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.test)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import stdlib.profile)
(import (vector.vector String) as roots)
(import compiler_check_core as check)
(import compiler_semantic_lint_facts as facts)
(import compiler_intern as ci)
(import compiler_typecheck_core as tc)
(import compiler_typecheck_api as tc_api)
(import compiler_load as load)
(import compiler_load_tests as load_tests)
(import compiler_driver_core as driver)
(import compiler_owned_view as owned_view)
(import compiler_parse_core as parser)
(import lint_core)
(import lint_driver_core as lint_driver)
(import compiler_check_core)
(import lint_manual_result)
(import lint_match_coverage)
(import lint_reborrow)

(define semantic-facts-test-calls : i64
  0)
(define semantic-facts-test-expression-count : i64
  0)
(define semantic-facts-test-binding-count : i64
  0)
(define semantic-facts-test-function-count : i64
  0)
(define semantic-facts-test-local-uses : i64
  0)
(define semantic-facts-test-unreliable : i64
  0)
(define semantic-facts-test-poisoned : i64
  0)
(define semantic-facts-test-unresolved : i64
  0)
(define semantic-facts-test-dependent : i64
  0)
(define semantic-facts-test-imported : i64
  0)
(define semantic-facts-test-owned-type : String
  "")
(define semantic-facts-test-field-uses : i64
  0)
(define semantic-facts-test-nominal-uses : i64
  0)
(define semantic-facts-test-variant-uses : i64
  0)
(define semantic-facts-test-core-uses : i64
  0)
(define semantic-facts-test-forbidden : i64
  0)
(define semantic-facts-test-compatible-try : i64
  0)
(define semantic-facts-test-macro-arguments : i64
  0)
(define semantic-facts-test-synthetic : i64
  0)
(define semantic-facts-test-missing-binding-spans : i64
  0)
(define semantic-facts-test-function-uses : i64
  0)
(define semantic-facts-test-generated : i64
  0)
(define semantic-facts-test-missing-nominal-spans : i64
  0)
(define semantic-facts-test-reliable-bools : i64
  0)
(define semantic-facts-test-captured-uses : i64
  0)
(define semantic-facts-test-allowed-lane-operands : i64
  0)
(define semantic-facts-test-forbidden-lane-operands : i64
  0)
(define semantic-facts-test-growth-line : i64
  -1)
(define semantic-facts-test-growth-uses : i64
  0)
(define semantic-facts-test-growth-mismatches : i64
  0)
(define semantic-facts-test-persistent-binding-count : i64
  0)

(define (semantic-facts-test-growth-identity
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]
  [fact : (& fact facts.CompilerSemanticExpressionFact)]) : unit
  (when
    (and
      (> semantic-facts-test-growth-line 0)
      (string.eq (& fact.resolved-value.name) "growth-probe"))
    (let
      [previous : bool
        (match (facts.compiler-semantic-facts-function-at
          snapshot
          fact.function)
          [(facts.CompilerSemanticFunctionLookup.Found row)
            (string.eq (& row.identity.name) "previous")]
          [_ false])]
      [owner-matches : bool
        (match (facts.compiler-semantic-facts-function-at
          snapshot
          fact.resolved-value.function)
          [(facts.CompilerSemanticFunctionLookup.Found row)
            (string.eq
              (& row.identity.name)
              (if previous
                "previous"
                "value"))]
          [_ false])]
      (+= semantic-facts-test-growth-uses 1)
      (unless
        (and
          owner-matches
          (match fact.resolved-value.kind
            [(facts.CompilerSemanticFactIdentityKind.Local) true]
            [_ false])
          (=
            fact.resolved-value.span.start-line
            (cast
              (if previous
                (cast 2 : i64)
                semantic-facts-test-growth-line)
              : i32)))
        (+= semantic-facts-test-growth-mismatches 1)))))

(define semantic-facts-test-discarded-marked : i64
  0)
(define semantic-facts-test-returned-marked : i64
  0)
(define semantic-facts-test-discarded-line : i64
  0)

(define (semantic-facts-test-consumer
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (+= semantic-facts-test-calls 1)
  (set!
    semantic-facts-test-expression-count
    (facts.compiler-semantic-facts-expression-count snapshot))
  (set!
    semantic-facts-test-binding-count
    (facts.compiler-semantic-facts-binding-count snapshot))
  (set!
    semantic-facts-test-function-count
    (facts.compiler-semantic-facts-function-count snapshot))
  (set! semantic-facts-test-local-uses 0)
  (set! semantic-facts-test-growth-uses 0)
  (set! semantic-facts-test-growth-mismatches 0)
  (when
    (> semantic-facts-test-growth-line 0)
    (set!
      semantic-facts-test-persistent-binding-count
      (array-ref
        (facts.compiler-semantic-fact-recorder-slot
          (facts.CompilerSemanticFactRecorder snapshot.address))
        0).persistent-bindings.len))
  (set! semantic-facts-test-unreliable 0)
  (set! semantic-facts-test-poisoned 0)
  (set! semantic-facts-test-unresolved 0)
  (set! semantic-facts-test-dependent 0)
  (set! semantic-facts-test-imported 0)
  (set! semantic-facts-test-field-uses 0)
  (set! semantic-facts-test-nominal-uses 0)
  (set! semantic-facts-test-variant-uses 0)
  (set! semantic-facts-test-core-uses 0)
  (set! semantic-facts-test-forbidden 0)
  (set! semantic-facts-test-compatible-try 0)
  (set! semantic-facts-test-macro-arguments 0)
  (set! semantic-facts-test-synthetic 0)
  (set! semantic-facts-test-missing-binding-spans 0)
  (set! semantic-facts-test-function-uses 0)
  (set! semantic-facts-test-generated 0)
  (set! semantic-facts-test-missing-nominal-spans 0)
  (set! semantic-facts-test-reliable-bools 0)
  (set! semantic-facts-test-captured-uses 0)
  (set! semantic-facts-test-allowed-lane-operands 0)
  (set! semantic-facts-test-forbidden-lane-operands 0)
  (set! semantic-facts-test-discarded-marked 0)
  (set! semantic-facts-test-returned-marked 0)
  (set! semantic-facts-test-discarded-line 0)
  (for [i
    (iterator.range 0 (facts.compiler-semantic-facts-expression-count snapshot))]
    (let
      [fact : facts.CompilerSemanticExpressionFact
        (match (facts.compiler-semantic-facts-expression-at snapshot i)
          [(facts.CompilerSemanticFactLookup.Found row) row]
          [_
            (test.assert-true false "in-range expression")
            (return unit)])]
      (when
        (and
          (= fact.expression fact.report-expression)
          (> fact.span.start-line 0)
          (match (& fact.must-use)
            [(Marked) true]
            [_ false]))
        (match (& fact.value-use)
          [(Discarded)
            (+= semantic-facts-test-discarded-marked 1)
            (set!
              semantic-facts-test-discarded-line
              (cast fact.span.start-line : i64))]
          [(Returned) (+= semantic-facts-test-returned-marked 1)]
          [_ unit]))
      (semantic-facts-test-growth-identity snapshot (& fact))
      (match fact.reliability
        [(facts.CompilerSemanticFactReliability.Unresolved)
          (+= semantic-facts-test-unresolved 1)]
        [(facts.CompilerSemanticFactReliability.Poisoned)
          (+= semantic-facts-test-poisoned 1)]
        [(facts.CompilerSemanticFactReliability.Dependent)
          (+= semantic-facts-test-dependent 1)]
        [_ unit])
      (when
        (string.contains (& fact.resolved-value.name) "shared-value")
        (begin
          (test.assert-true
            (> fact.resolved-value.declaration -1)
            "import retains the actual declaration")
          (test.assert-true
            (> fact.resolved-value.span.start-line 0)
            "import retains its declaring token")
          (test.assert-true
            (string.contains (& fact.resolved-value.module) "helper")
            "import retains its owning module")
          (test.assert-true
            (string.contains (& fact.resolved-value.path) "/helper.tl")
            "import retains its declaring file")
          (+= semantic-facts-test-imported 1)))
      (when
        (string.eq (& fact.resolved-value.name) "lane-probe")
        (if fact.early-exit-allowed
          (+= semantic-facts-test-allowed-lane-operands 1)
          (+= semantic-facts-test-forbidden-lane-operands 1)))
      (match fact.resolved-value.kind
        [(facts.CompilerSemanticFactIdentityKind.Local)
          (when
            (and
              (>= fact.resolved-value.function 0)
              (!= fact.function fact.resolved-value.function))
            (+= semantic-facts-test-captured-uses 1))
          (+= semantic-facts-test-local-uses 1)]
        [(facts.CompilerSemanticFactIdentityKind.Parameter)
          (+= semantic-facts-test-local-uses 1)]
        [(facts.CompilerSemanticFactIdentityKind.Field)
          (+= semantic-facts-test-field-uses 1)]
        [(facts.CompilerSemanticFactIdentityKind.Variant)
          (+= semantic-facts-test-variant-uses 1)]
        [(facts.CompilerSemanticFactIdentityKind.CoreOperation)
          (+= semantic-facts-test-core-uses 1)]
        [(facts.CompilerSemanticFactIdentityKind.Function)
          (test.assert-true
            (> fact.resolved-value.declaration -1)
            "resolved function declaration")
          (+= semantic-facts-test-function-uses 1)]
        [_ unit])
      (when
        (>= fact.resolved-type.nominal.declaration 0)
        (begin
          (+= semantic-facts-test-nominal-uses 1)
          (test.assert-true
            (> (string.string-length fact.resolved-type.nominal.name) 0)
            "direct nominal identity owns its spelling")
          (when
            (= fact.resolved-type.nominal.span.start-line 0)
            (+= semantic-facts-test-missing-nominal-spans 1))))
      (when
        (and (>= fact.function 0) (not fact.early-exit-allowed))
        (+= semantic-facts-test-forbidden 1))
      (match fact.try-fact
        [(facts.CompilerSemanticTryFact.Compatible _ _)
          (+= semantic-facts-test-compatible-try 1)]
        [_ unit])
      (match fact.provenance
        [(facts.CompilerSemanticFactProvenance.MacroArgument)
          (+= semantic-facts-test-macro-arguments 1)]
        [(facts.CompilerSemanticFactProvenance.Synthetic)
          (+= semantic-facts-test-synthetic 1)]
        [(facts.CompilerSemanticFactProvenance.CheckedGenerated)
          (+= semantic-facts-test-generated 1)]
        [_ unit])
      (match fact.reliability
        [(facts.CompilerSemanticFactReliability.Reliable)
          (when
            (string.eq (& fact.resolved-type.text) "bool")
            (+= semantic-facts-test-reliable-bools 1))
          (set!
            semantic-facts-test-owned-type
            (string.copy (& fact.resolved-type.text)))]
        [_ (+= semantic-facts-test-unreliable 1)])
      (match (facts.compiler-semantic-facts-lookup snapshot fact.expression)
        [(facts.CompilerSemanticFactLookup.Found same)
          (test.assert-i64-eq
            same.expression
            fact.expression
            "source ID round trip")]
        [_ (test.assert-true false "every enumerated expression is indexed")])))
  (for [i
    (iterator.range 0 (facts.compiler-semantic-facts-binding-count snapshot))]
    (when
      (match (facts.compiler-semantic-facts-binding-at snapshot i)
        [(facts.CompilerSemanticBindingLookup.Found row)
          (test.assert-true
            (and
              (>= row.function 0)
              (<
                row.function
                (facts.compiler-semantic-facts-function-count snapshot)))
            "binding retains its function owner")
          (= row.span.start-line 0)]
        [_ true])
      (+= semantic-facts-test-missing-binding-spans 1)))
  (for [i
    (iterator.range 0 (facts.compiler-semantic-facts-function-count snapshot))]
    (match (facts.compiler-semantic-facts-function-at snapshot i)
      [(facts.CompilerSemanticFunctionLookup.Found row)
        (test.assert-true
          (> (string.string-length row.identity.path) 0)
          "function owns its lexical source path")
        (test.assert-true
          (> (string.string-length row.return-type.text) 0)
          "enclosing function has its resolved return type")]
      [_ (test.assert-true false "in-range function")]))
  (match (facts.compiler-semantic-facts-lookup snapshot -1)
    [(facts.CompilerSemanticFactLookup.Missing) unit]
    [_ (test.assert-true false "missing AST id must stay missing")])
  (match (facts.compiler-semantic-facts-expression-at
    snapshot
    (facts.compiler-semantic-facts-expression-count snapshot))
    [(facts.CompilerSemanticFactLookup.Missing) unit]
    [_ (test.assert-true false "past-end expression index")])
  (match (facts.compiler-semantic-facts-binding-at snapshot -1)
    [(facts.CompilerSemanticBindingLookup.Missing) unit]
    [_ (test.assert-true false "negative binding index")])
  (match (facts.compiler-semantic-facts-function-at
    snapshot
    (facts.compiler-semantic-facts-function-count snapshot))
    [(facts.CompilerSemanticFunctionLookup.Missing) unit]
    [_ (test.assert-true false "past-end function index")])
  ;; Mutating a selected owned row cannot mutate the sealed snapshot.
  (when
    (> (facts.compiler-semantic-facts-binding-count snapshot) 0)
    (match (facts.compiler-semantic-facts-binding-at snapshot 0)
      [(facts.CompilerSemanticBindingLookup.Found row)
        (let
          [original : String (string.copy (& row.name))]
          (unsafe
            (ptr-write!
              (ptr-cast (string-data (& row.name)) : (MutPtr u8))
              (cast 88 : u8)))
          (match (facts.compiler-semantic-facts-binding-at snapshot 0)
            [(facts.CompilerSemanticBindingLookup.Found again)
              (test.assert-string-eq
                (& again.name)
                (& original)
                "query strings are deep owned copies")]
            [_ (test.assert-true false "retained binding")]))]
      [_ (test.assert-true false "first binding")])))

(define (semantic-facts-test-source-with-consumer
  [source : String]
  [consumer : (-> i64 (& snapshot facts.CompilerSemanticFacts) unit)]) : bool
  (let
    [owner : arena.Arena (arena.make)]
    [_next-job : unit (check.compiler-check-reset-interns!)]
    [before : i64 tc_api.compiler-typecheck-pipeline-runs]
    [result : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.Source
            "semantic_facts_test.tl"
            source)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          false
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          0
          consumer))]
    (arena.destroy-safe! owner)
    (tc.compiler-typecheck-reset-file-state!)
    (test.assert-i64-eq
      tc_api.compiler-typecheck-pipeline-runs
      (+ before 1)
      "exactly one checked-program pipeline")
    (test.assert-i64-eq
      (tc.tc-job-state-semantic-observer (tc.tc-serial-job-state)).address
      0
      "observer must be unpublished before retirement")
    (test.assert-i64-eq
      tc.tc-semantic-observed-jobs
      0
      "disabled hooks stay disabled after retirement")
    (match result
      [(check.ResultCompilerCheck.Ok _ _) true]
      [(check.ResultCompilerCheck.Err _ _) false])))

(define (semantic-facts-test-source [source : String]) : bool
  (semantic-facts-test-source-with-consumer source semantic-facts-test-consumer))

(test
  semantic-facts-one-checked-walk-and-shadowed-locals
  (test.assert-true
    (semantic-facts-test-source
      "(define (value [x : i64]) : i64 (let [x : i64 (+ x 1)] (let [x : i64 (+ x 2)] x)))")
    "source check")
  (test.assert-true
    (> semantic-facts-test-expression-count 4)
    "typed expression records")
  (test.assert-i64-eq
    semantic-facts-test-binding-count
    3
    "parameter and both lexical bindings are distinct")
  (test.assert-true (>= semantic-facts-test-local-uses 3) "resolved local uses")
  (test.assert-i64-eq semantic-facts-test-function-count 1 "one function owner")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "declaring local tokens")
  (test.assert-true
    (> semantic-facts-test-core-uses 0)
    "resolved core operations")
  (test.assert-i64-eq
    semantic-facts-test-unreliable
    0
    "successful facts are reliable"))

(test
  semantic-facts-nested-initializer-shadow-token
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (let [x : i64 (let [x : i64 42] x)] x))")
    "nested initializer check")
  (test.assert-i64-eq
    semantic-facts-test-binding-count
    2
    "initializer binder and enclosing binder have distinct declarations")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "both declaring tokens survive nested initializer evaluation"))

(test
  semantic-facts-consecutive-jobs-own-their-payloads
  (test.assert-true
    (semantic-facts-test-source "(define (first) : i64 42)")
    "first job")
  (let
    [first : String (string.copy (& semantic-facts-test-owned-type))]
    (test.assert-true
      (semantic-facts-test-source "(define (second) : bool true)")
      "second job")
    (test.assert-string-eq
      first
      "i64"
      "owned payload survives source pools and facts retirement")
    (test.assert-string-eq
      semantic-facts-test-owned-type
      "bool"
      "second job owns distinct facts")
    (test.assert-i64-eq
      semantic-facts-test-function-count
      1
      "no retained prior function")))

(test
  semantic-facts-partial-check-marks-unresolved
  (test.assert-true
    (not
      (semantic-facts-test-source
        "(define (good) : i64 42) (define (bad) : i64 missing) (define (user) : i64 (begin (bad) 42)) (define (poison) : i64 (+ missing 1)) (define (later) : bool true)"))
    "partial result keeps the primary error")
  (test.assert-true
    (>= semantic-facts-test-unresolved 1)
    "unresolved expressions are explicit")
  (test.assert-true
    (> semantic-facts-test-poisoned 0)
    "poison values stay explicit")
  (test.assert-true
    (> semantic-facts-test-dependent 0)
    "checks depending on a failed declaration stay distinct")
  (test.assert-true
    (>= semantic-facts-test-function-count 2)
    "surviving declaration facts")
  (test.assert-true
    (> semantic-facts-test-reliable-bools 0)
    "an unrelated later body remains reliable"))

(test
  semantic-facts-nested-lambda-owner
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (let [f : (-> i64 i64) (lambda ([n : i64]) : i64 n)] (f 42)))")
    "lambda check")
  (test.assert-i64-eq
    semantic-facts-test-function-count
    2
    "lambda has its own function owner"))

(test
  semantic-facts-lambda-capture-retains-the-original-binding
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (let [x : i64 42]
        (let [f : (-> i64) (lambda () : i64 x)] (f))))")
    "capture check")
  (test.assert-true
    (> semantic-facts-test-captured-uses 0)
    "capture refers to the outer declaring token and owner")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "captured aliases do not manufacture declarations"))

(test
  semantic-facts-file-and-package-consumer-handoff
  (load.compiler-load-test-mkdir "target/exp")
  (load.compiler-load-test-mkdir "target/exp/semantic-facts-test")
  (load_tests.compiler-load-write-file-text
    "target/exp/semantic-facts-test/main.tl"
    "(import helper as peer) (define (main) : i64 (peer.shared-value))")
  (load_tests.compiler-load-write-file-text
    "target/exp/semantic-facts-test/helper.tl"
    "(define (shared-value) : i64 42)")
  (let
    [owner : arena.Arena (arena.make)]
    [file : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.File
            "target/exp/semantic-facts-test/main.tl")
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          false
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          0
          semantic-facts-test-consumer))]
    [file-count : i64 semantic-facts-test-expression-count]
    [_retire : unit (arena.destroy-safe! owner)]
    [package-owner : arena.Arena (arena.make)]
    [package : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.PackageEntry
            "target/exp/semantic-facts-test/main.tl"
            "target/exp/semantic-facts-test"
            (load.compiler-pkg-deps-empty)
            false)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle package-owner)))
          false
          false
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          0
          semantic-facts-test-consumer))]
    (arena.destroy-safe! package-owner)
    (test.assert-true
      (match file
        [(check.ResultCompilerCheck.Ok _ _) true]
        [_ false])
      "file check")
    (test.assert-true
      (match package
        [(check.ResultCompilerCheck.Ok _ _) true]
        [_ false])
      "package check")
    (test.assert-true (> file-count 0) "file consumer")
    (test.assert-true
      (> semantic-facts-test-expression-count 0)
      "package consumer")
    (test.assert-true
      (> semantic-facts-test-imported 0)
      "package references retain cross-module declaration identities")))

(test
  semantic-facts-direct-nominal-field-and-variant-identities
  (test.assert-true
    (semantic-facts-test-source
      "(defstruct Boxed (value i64)) (defenum Choice (None) (Some Boxed))
(define (value) : Choice (let [box : Boxed (Boxed 42)] (begin box.value (Choice.Some box))))")
    "nominal check")
  (test.assert-true
    (> semantic-facts-test-nominal-uses 0)
    "direct nominal identity")
  (test.assert-i64-eq
    semantic-facts-test-missing-nominal-spans
    0
    "ordinary nominal declaration tokens are owned")
  (test.assert-true
    (> semantic-facts-test-field-uses 0)
    "dotted field identity")
  (test.assert-true
    (> semantic-facts-test-variant-uses 0)
    "qualified variant identity"))

(test
  semantic-facts-try-and-foreach-context
  (test.assert-true
    (semantic-facts-test-source
      "(defenum Result (Ok i64) (Err i64))
(define (value [r : Result]) : Result (Result.Ok (try r)))")
    "try check")
  (test.assert-true
    (> semantic-facts-test-compatible-try 0)
    "canonical try query")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([i : i64 0 4]) (begin (+ i 1) unit)))")
    "foreach check")
  (test.assert-true
    (> semantic-facts-test-forbidden 0)
    "foreach cannot return or propagate"))

;; Compatible try facts whose operand is a Result carrier with `Ok`/`Err`
;; variants and whose enclosing carrier rebuilds `Err`.
(define semantic-facts-test-result-carriers : i64
  0)

(define (semantic-facts-test-carrier-consumer
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (for [index
    (iterator.range 0 (facts.compiler-semantic-facts-expression-count snapshot))]
    (match (facts.compiler-semantic-facts-expression-at snapshot index)
      [(facts.CompilerSemanticFactLookup.Found fact)
        (match (& fact.try-fact)
          [(facts.CompilerSemanticTryFact.Compatible operand enclosing)
            (when
              (and
                (match (& operand.kind)
                  [(Result) true]
                  [(Option) false])
                (string.eq (ci.intern-str operand.success-variant) "Ok")
                (string.eq (ci.intern-str operand.residual-variant) "Err")
                (string.eq (ci.intern-str enclosing.residual-variant) "Err"))
              (+= semantic-facts-test-result-carriers 1))]
          [_ unit])]
      [(facts.CompilerSemanticFactLookup.Missing) unit])))

(define (semantic-facts-test-propagation-source
  [source : String]
  [propagation-facts : bool]) : bool
  (set! semantic-facts-test-result-carriers 0)
  (let
    [owner : arena.Arena (arena.make)]
    [_next-job : unit (check.compiler-check-reset-interns!)]
    [result : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.Source
            "semantic_facts_propagation_test.tl"
            source)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          ;; The lint's mode: must-use-only plus the candidate ranges. The
          ;; default request records everything but never queries a match.
          propagation-facts
          (if propagation-facts
            ;; One packed range covering the whole source.
            (let
              [ranges : (__tl_dyn-array i64) (__tl_make-array i64 2)]
              (set! (array-ref ranges 1) (* 1048576 1048576))
              ranges)
            (__tl_make-array i64 0))
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          0
          semantic-facts-test-carrier-consumer))]
    (arena.destroy-safe! owner)
    (tc.compiler-typecheck-reset-file-state!)
    (match result
      [(check.ResultCompilerCheck.Ok _ _) true]
      [(check.ResultCompilerCheck.Err _ _) false])))

(test
  semantic-facts-match-scrutinee-try-query-is-opt-in
  (let
    [source : String
      "(defenum Inner (Ok i64) (Err i64))
(defenum Outer (Ok bool) (Err i64))
(define (inner [n : i64]) : Inner (Ok n))
(define (outer [n : i64]) : Outer
  (match (inner n)
    [(Ok v) (Ok (> v 0))]
    [(Err e) (Err e)]))"]
    (test.assert-true
      (semantic-facts-test-propagation-source (string.copy (& source)) false)
      "default check")
    (test.assert-i64-eq
      semantic-facts-test-result-carriers
      0
      "a match scrutinee is not queried by default")
    (test.assert-true
      (semantic-facts-test-propagation-source source true)
      "propagation check")
    (test.assert-true
      (> semantic-facts-test-result-carriers 0)
      "the match scrutinee records its Result carrier against the enclosing return")))

;; The coverage facts of the last coverage check: their count and whether
;; the first fact's root and the coverage table, written
;; `root;Enum:Variant(payload...),...;...`, are the expected ones.
(define semantic-facts-test-coverage-count : i64
  0)
(define semantic-facts-test-coverage-shape-ok : bool
  false)

(define (semantic-facts-test-coverage-consumer
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (set!
    semantic-facts-test-coverage-count
    (facts.compiler-semantic-facts-coverage-count snapshot))
  (when
    (> semantic-facts-test-coverage-count 0)
    (let
      [fact : facts.CompilerSemanticCoverageTable
        (facts.compiler-semantic-facts-coverage-table snapshot)]
      [shape : String
        (string.int->string
          (facts.compiler-semantic-facts-coverage-at snapshot 0).root)]
      (for [index (iterator.range 0 (array-length fact.enums))]
        (let
          [item (& (array-ref fact.enums index))]
          (set!
            shape
            (str_cat.str-cat shape ";" (string.copy (& item.name)) ":"))
          (for [variant (iterator.range 0 (array-length item.variants))]
            (let
              [entry (& (array-ref item.variants variant))]
              (set!
                shape
                (str_cat.str-cat
                  shape
                  (if (= variant 0)
                    ""
                    ",")
                  (string.copy (& entry.name))
                  "("))
              (for [slot (iterator.range 0 (array-length entry.payload))]
                (set!
                  shape
                  (str_cat.str-cat
                    shape
                    (if (= slot 0)
                      ""
                      " ")
                    (string.int->string (array-ref entry.payload slot)))))
              (set! shape (str_cat.str-cat shape ")"))))))
      (set!
        semantic-facts-test-coverage-shape-ok
        (string.eq (& shape) "0;Pair:P(1 1),Empty();Src:Original(),Mated()")))))

;; Check `source` with every position of `line` listed as a scrutinee start,
;; or none.
(define (semantic-facts-test-coverage-source [source : String] [line : i64]) : bool
  (set! semantic-facts-test-coverage-count 0)
  (set! semantic-facts-test-coverage-shape-ok false)
  (let
    [owner : arena.Arena (arena.make)]
    [_next-job : unit (check.compiler-check-reset-interns!)]
    [positions : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [_fill : unit
      (when
        (> line 0)
        (for [column (iterator.range 0 64)]
          (__tl_array-push! positions (+ (* line 1048576) column))))]
    [result : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.Source
            "semantic_facts_coverage_test.tl"
            source)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          ;; The lint's mode: must-use-only plus the scrutinee positions.
          true
          (__tl_make-array i64 0)
          positions
          (__tl_make-array i64 0)
          0
          semantic-facts-test-coverage-consumer))]
    (arena.destroy-safe! owner)
    (tc.compiler-typecheck-reset-file-state!)
    (match result
      [(check.ResultCompilerCheck.Ok _ _) true]
      [(check.ResultCompilerCheck.Err _ _) false])))

(test
  semantic-facts-match-scrutinee-coverage-is-opt-in
  (let
    [source : String
      "(defenum Src (Original) (Mated))
(defenum Pair (P Src Src) (Empty))
(define (f [p : (& p Pair)]) : i64
  (match p
    [(P (Original) _) 1]
    [_ 2]))"]
    (test.assert-true
      (semantic-facts-test-coverage-source (string.copy (& source)) 0)
      "default check")
    (test.assert-i64-eq
      semantic-facts-test-coverage-count
      0
      "no scrutinee coverage is recorded without positions")
    (test.assert-true
      (semantic-facts-test-coverage-source source 4)
      "coverage check")
    (test.assert-i64-eq
      semantic-facts-test-coverage-count
      1
      "the borrowed scrutinee records its enum once")
    (test.assert-true
      semantic-facts-test-coverage-shape-ok
      "the scrutinee enum and its payload enum list their declared variants")))

;; The reborrow facts of the last reborrow check, one per argument span (a
;; borrow checked more than once records a fact per check): how many spans
;; were recorded, how many are redundant, and how many borrow from a `&mut`
;; source.
(define semantic-facts-test-reborrow-count : i64
  0)
(define semantic-facts-test-reborrow-redundant : i64
  0)
(define semantic-facts-test-reborrow-mutable : i64
  0)

(define (semantic-facts-test-reborrow-consumer
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (let
    [seen : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (for [index
      (iterator.range 0 (facts.compiler-semantic-facts-reborrow-count snapshot))]
      (let
        [fact : facts.CompilerSemanticReborrowFact
          (facts.compiler-semantic-facts-reborrow-at snapshot index)]
        [position : i64
          (+
            (* (cast fact.span.start-line : i64) 1048576)
            (cast fact.span.start-col : i64))]
        [repeated : bool false]
        (for [prior (iterator.range 0 (array-length seen))]
          (when (= (array-ref seen prior) position) (set! repeated true)))
        (when
          (not repeated)
          (__tl_array-push! seen position)
          (set!
            semantic-facts-test-reborrow-count
            (+ semantic-facts-test-reborrow-count 1))
          (when
            fact.redundant
            (set!
              semantic-facts-test-reborrow-redundant
              (+ semantic-facts-test-reborrow-redundant 1)))
          (when
            fact.source-mutable
            (set!
              semantic-facts-test-reborrow-mutable
              (+ semantic-facts-test-reborrow-mutable 1))))))))

;; Check `source` in the lint's mode with every position of `lines` listed as
;; a call start, or none.
(define (semantic-facts-test-reborrow-source
  [source : String]
  [lines : (& lines (__tl_dyn-array i64))]) : bool
  (set! semantic-facts-test-reborrow-count 0)
  (set! semantic-facts-test-reborrow-redundant 0)
  (set! semantic-facts-test-reborrow-mutable 0)
  (let
    [owner : arena.Arena (arena.make)]
    [_next-job : unit (check.compiler-check-reset-interns!)]
    [positions : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [_fill : unit
      (for [line-index (iterator.range 0 (array-length lines))]
        (for [column (iterator.range 0 64)]
          (__tl_array-push!
            positions
            (+ (* (array-ref lines line-index) 1048576) column))))]
    [result : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.Source
            "semantic_facts_reborrow_test.tl"
            source)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          ;; The request borrows the facts arena destroyed after it.
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          ;; The lint's mode: must-use-only plus the call positions.
          true
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          positions
          0
          semantic-facts-test-reborrow-consumer))]
    (arena.destroy-safe! owner)
    (tc.compiler-typecheck-reset-file-state!)
    (match result
      [(check.ResultCompilerCheck.Ok _ _) true]
      [(check.ResultCompilerCheck.Err _ _) false])))

(test
  semantic-facts-call-reborrows-are-opt-in
  (let
    [source : String
      "(defstruct H (v i64))
(define (get [h : (& H)]) : i64 h.v)
(define (shared [h : (& a H)] [o : H]) : i64
  (+ (get (& h)) (get (& o))))
(define (bump [x : (&mut i64)]) : unit (set! (deref x) (+ (deref x) 1)))
(define (mutable [r : (&mut a i64)]) : unit
  (bump (&mut r)))"]
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [lines : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (__tl_array-push! lines 4)
    (__tl_array-push! lines 7)
    (test.assert-true
      (semantic-facts-test-reborrow-source (string.copy (& source)) (& none))
      "must-use-only check")
    (test.assert-i64-eq
      semantic-facts-test-reborrow-count
      0
      "no reborrow is recorded without positions")
    (test.assert-true
      (semantic-facts-test-reborrow-source source (& lines))
      "reborrow check")
    (test.assert-i64-eq
      semantic-facts-test-reborrow-count
      3
      "each borrowed name argument of a listed call records its span")
    (test.assert-i64-eq
      semantic-facts-test-reborrow-redundant
      2
      "re-borrows of `&` and `&mut` references are redundant; the owned borrow is needed")
    (test.assert-i64-eq
      semantic-facts-test-reborrow-mutable
      1
      "only the `&mut` re-borrow has a mutable source")))

(test
  semantic-facts-exact-macro-argument-and-synthetic-expansion
  (test.assert-true
    (semantic-facts-test-source
      "(defmacro (wrap [value : Expr]) : Expr `(+ ,value 1))
(define (value [n : i64]) : i64 (wrap n))")
    "macro check")
  (test.assert-true
    (> semantic-facts-test-macro-arguments 0)
    "exact caller argument")
  (test.assert-true
    (> semantic-facts-test-synthetic 0)
    "constructed expansion is synthetic"))

(test
  semantic-facts-pattern-bindings-and-lexical-scopes
  (test.assert-true
    (semantic-facts-test-source
      "(defenum Choice (A i64) (B i64))
(define (value [c : Choice]) : i64 (match c [(Choice.A n) n] [(Choice.B n) n]))")
    "pattern check")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "pattern binding tokens")
  (test.assert-true
    (>= semantic-facts-test-local-uses 3)
    "parameter and distinct arm bindings"))

(test
  semantic-facts-aliases-generated-families-and-annotations
  (test.assert-true
    (semantic-facts-test-source
      "(import stdlib.comptime)
(defmacro (boxes [T : type]) : Module
  `(begin (module boxes) (defstruct Item (value ,T))
    (define (make [n : ,T]) : Item (Item n))))
(import (boxes i64) as first)
(import (boxes i64) as second)
(define (value) : i64 (let [item : first.Item (second.make 42)] item.value))")
    "generated concrete family aliases")
  (test.assert-true
    (> semantic-facts-test-function-uses 0)
    "aliased function identity")
  (test.assert-true
    (> semantic-facts-test-nominal-uses 0)
    "annotated concrete nominal identity")
  (test.assert-true
    (> semantic-facts-test-field-uses 0)
    "concrete family's field identity"))

(test
  semantic-facts-macro-hygiene-preserves-definition-owner
  (test.assert-true
    (semantic-facts-test-source
      "(define (helper) : i64 42)
(defmacro (answer) : Expr `(helper))
(define (value) : i64 (let [helper : i64 7] (answer)))")
    "hygienic reference ignores caller shadow")
  (test.assert-true
    (> semantic-facts-test-function-uses 0)
    "definition-site function identity"))

(test
  semantic-facts-spmd-context-and-lambda-reset
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (spmd-reduce sum ([i : i64 0 4]) 0 i))")
    "SPMD reduction")
  (test.assert-true
    (> semantic-facts-test-forbidden 0)
    "SPMD value forbids early exit")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([i : i64 0 4])
          (let [f : (-> i64) (lambda () : i64 (return 42))] unit)))")
    "lambda within foreach resets early-exit owner")
  (test.assert-i64-eq
    semantic-facts-test-function-count
    2
    "nested lambda owner")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "rechecked foreach bindings retain their source token"))

(test
  semantic-facts-scan-and-compact-context
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (spmd-scan sum ([i : i64 0 4] [prefix : i64 0]) i unit))")
    "scan check")
  (test.assert-true
    (> semantic-facts-test-forbidden 0)
    "scan body forbids early exit")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "scan binder tokens")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (spmd-compact ([i : i64 0 4] [slot : i64 0]) (= i 1) unit))")
    "compact check")
  (test.assert-true
    (> semantic-facts-test-forbidden 0)
    "compact body forbids early exit")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "compact binder tokens"))

(define (semantic-facts-test-consumer-in-owner
  [owner : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle owner))
    (semantic-facts-test-consumer 0 snapshot)))

(define (semantic-facts-test-owned-job [source : String] [generated : bool]) : bool
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: installs the global load session; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-new home))]
        [owner : arena.Arena (arena.make)]
        [checked : bool
          (in-arena
            (unsafe
              (arena.from-raw-handle (array-ref scope.frontend-arena 0)))
            (match (unsafe
              ;; unsafe: the test consumer's globals are read before this arena ends
              ;; unsafe: false positive: the callee stores only into a cell it allocates itself
              ;; unsafe: interned names live in the persistent intern arena, not this one
              (facts.compiler-check-semantic-request
                (facts.CompilerSemanticCheckRequest
                  (check.CompilerSemanticCheckInput.Source
                    "semantic_facts_test.tl"
                    source)
                  (roots.new)
                  (check.compiler-check-language-cfgs)
                  (driver.compiler-driver-state-typecheck (& scope.state))
                  ;; The request borrows the facts arena destroyed after it.
                  (unsafe
                    (arena.from-raw-handle (arena.raw-handle owner)))
                  generated
                  false
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  (arena.raw-handle home)
                  semantic-facts-test-consumer-in-owner)))
              [(check.ResultCompilerCheck.Ok _ _) true]
              [_ false]))]
        [_capture : unit
          (driver.compiler-driver-package-runtime-capture-frontend!
            (&mut scope))]
        (arena.destroy-safe! owner)
        (unsafe
          ;; unsafe: installs global intern state; replaced before this arena ends
          (driver.compiler-driver-package-runtime-scope-release!
            (owned_view.compiler-owned-shared-view scope)))
        (unsafe
          ;; unsafe: installs global intern state; replaced before this arena ends
          (driver.compiler-driver-package-runtime-scope-release! scope))
        checked))))

(test
  semantic-facts-batch-releases-owned-snapshots
  (let
    [index : i64 0]
    [warm-live : i64 0]
    (while (< index 12)
      (test.assert-true
        (semantic-facts-test-owned-job
          "(define (value [x : i64]) : i64 (+ x 1))"
          false)
        "batch entry")
      (+= index 1)
      (when (= index 4) (set! warm-live (profile.alloc-live))))
    (test.assert-true (> warm-live 0) "allocation accounting is active")
    (test.assert-true
      (< (- (profile.alloc-live) warm-live) 1048576)
      "retired snapshots and pools do not accumulate between entries")))

(test
  semantic-facts-checked-generated-source-provenance
  (test.assert-true
    (semantic-facts-test-owned-job "(define (value) : i64 42)" true)
    "physical generated source")
  (test.assert-true
    (> semantic-facts-test-generated 0)
    "checked-in generated source has its own provenance"))

(test
  semantic-facts-invalid-source-publishes-an-empty-snapshot
  (test.assert-true
    (not (semantic-facts-test-owned-job "(define (" false))
    "syntax error is preserved")
  (test.assert-i64-eq
    semantic-facts-test-expression-count
    0
    "no typed expressions")
  (test.assert-i64-eq semantic-facts-test-function-count 0 "no function owners"))

(test
  semantic-facts-synthetic-binding-does-not-borrow-a-source-token
  (test.assert-true
    (semantic-facts-test-source
      "(defmacro (wrapped) : Expr `(let [x : i64 42] x))
(define (value) : i64 (let [x : i64 (wrapped)] x))")
    "generated binding check")
  (test.assert-true
    (> semantic-facts-test-synthetic 0)
    "generated expression provenance")
  (test.assert-i64-eq
    semantic-facts-test-binding-count
    2
    "source and generated declarations")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    1
    "only the generated binder lacks a source token"))

(test
  semantic-facts-spmd-initializer-operands-forbid-early-exit
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([lane-probe : i64 0 4]) (let [x : i64 (+ lane-probe 1)] unit)))")
    "foreach initializer check")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "foreach operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "foreach operands forbid early exit")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (spmd-reduce sum ([lane-probe : i64 0 4]) 0 (let [x : i64 (+ lane-probe 1)] x)))")
    "reduce initializer check")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "reduce operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "reduce operands forbid early exit")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (spmd-scan sum ([lane-probe : i64 0 4] [prefix : i64 0]) (let [x : i64 (+ lane-probe 1)] x) unit))")
    "scan initializer check")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "scan operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "scan operands forbid early exit")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : i64 (spmd-compact ([lane-probe : i64 0 4] [slot : i64 0]) (= lane-probe 1) unit))")
    "compact initializer check")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "compact operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "compact operands forbid early exit")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([lane-probe : i64 0 4]) (let [f : (-> i64) (lambda () : i64 (return lane-probe))] unit)))")
    "capturing lambda inside foreach")
  (test.assert-true
    (> semantic-facts-test-allowed-lane-operands 0)
    "lambda operands reset early-exit scope"))

(test
  semantic-facts-rank2-foreach-coordinates
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([lane-probe : i64 0 2] [x : i64 0 4]) (let [v : i64 (+ lane-probe x)] unit)))")
    "rank-2 foreach check, outer coordinate")
  (test.assert-true
    (> semantic-facts-test-forbidden 0)
    "rank-2 foreach cannot return or propagate")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "outer coordinate operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "outer coordinate operands forbid early exit")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "both rank-2 coordinates retain their source token")
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([y : i64 0 2] [lane-probe : i64 0 4]) (let [v : i64 (+ y lane-probe)] unit)))")
    "rank-2 foreach check, inner coordinate")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "inner coordinate operands were observed")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "inner coordinate operands forbid early exit")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "the inner coordinate retains its source token"))

(test
  semantic-facts-spmd-error-restores-the-next-function-scope
  (test.assert-true
    (not
      (semantic-facts-test-source
        "(define (bad) : unit (foreach ([lane-probe : i64 0 4]) (let [x : i64 (+ lane-probe 1)] (return unit)))) (define (after [lane-probe : i64]) : i64 (return lane-probe))"))
    "SPMD early return is rejected")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "failed SPMD operands retain their context")
  (test.assert-true
    (> semantic-facts-test-allowed-lane-operands 0)
    "later function restores the ordinary return scope"))

(test
  semantic-facts-foreach-active-lane-keeps-its-binding-and-policy
  (test.assert-true
    (semantic-facts-test-source
      "(define (value) : unit (foreach ([i : i64 0 4]) (let [v : i64 (+ i 1)] (foreach-active [lane-probe : i64] (let [x : i64 (+ lane-probe (lane-value v))] unit)))))")
    "foreach-active and lane-value check")
  (test.assert-true
    (> semantic-facts-test-forbidden-lane-operands 0)
    "lane references retain their resolved binder and forbidden early-exit policy")
  (test.assert-i64-eq
    semantic-facts-test-allowed-lane-operands
    0
    "active-lane operands forbid early exit")
  (test.assert-i64-eq
    semantic-facts-test-missing-binding-spans
    0
    "active-lane binder has its physical token"))

(test
  semantic-facts-binding-maps-grow-through-capture-and-spmd-imports
  (let
    [source : String
      "(define growth-probe : i64 99)\n(define (previous) : i64 (let [growth-probe : i64 7] growth-probe))\n(define (value) : i64 (let\n"]
    (for [i (iterator.range 0 64)]
      (set!
        source
        (str_cat.str-cat
          source
          "[pad-"
          (string.int->string i)
          " : i64 "
          (string.int->string i)
          "]\n")))
    (set! semantic-facts-test-growth-line 68)
    (set!
      source
      (str_cat.str-cat
        source
        "[growth-probe : i64 42]\n"
        "[f : (-> i64) (lambda () : i64 growth-probe)]\n"
        "(begin (foreach ([i : i64 0 4]) (let [sum : i64 (+ growth-probe i)] unit)) (+ (f) growth-probe))))"))
    (test.assert-true
      (semantic-facts-test-source source)
      "large environment checks")
    (test.assert-true
      (> semantic-facts-test-binding-count 64)
      "binding maps cross their initial capacity")
    (test.assert-true
      (> semantic-facts-test-persistent-binding-count 32)
      "materialized binding descriptors keep every entry and grow")
    (test.assert-true
      (>= semantic-facts-test-growth-uses 4)
      "references include the earlier function, capture and SPMD import")
    (test.assert-i64-eq
      semantic-facts-test-growth-mismatches
      0
      "every reference keeps its actual declaring token and function")
    (set! semantic-facts-test-growth-line -1)))

(test
  semantic-facts-nested-jobs-keep-the-disabled-guard-balanced
  (with-scratch
    (let
      [outer : tc.TcJobState (tc.tc-job-state-new)]
      [inner : tc.TcJobState (tc.tc-job-state-new)]
      [observer : tc.TcSemanticObserver
        (facts.compiler-semantic-fact-recorder-observer
          (facts.compiler-semantic-fact-recorder-new
            (&
              (__tl_make-array
                (facts.CompilerSemanticFactSource
                  "nested.tl"
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  false)))
            false))]
      (tc.tc-job-state-set-semantic-observer! outer observer)
      (tc.tc-job-state-set-semantic-observer! inner (tc.TcSemanticObserver 0))
      (tc.tc-job-state-set-semantic-observer! outer observer)
      (test.assert-i64-eq
        tc.tc-semantic-observed-jobs
        1
        "ordinary nested jobs and repeated installation preserve the outer observer")
      (tc.tc-job-state-set-semantic-observer! inner observer)
      (test.assert-i64-eq tc.tc-semantic-observed-jobs 2 "two observed jobs")
      (tc.tc-job-state-set-semantic-observer! outer (tc.TcSemanticObserver 0))
      (test.assert-i64-eq
        tc.tc-semantic-observed-jobs
        1
        "retiring one job preserves the other")
      (tc.tc-job-state-set-semantic-observer! inner (tc.TcSemanticObserver 0))
      (test.assert-i64-eq
        tc.tc-semantic-observed-jobs
        0
        "all retired jobs restore the disabled path"))))

(test
  semantic-facts-value-use-and-report-expression
  (test.assert-true
    (semantic-facts-test-source
      "(defstruct Marked (:must-use) (value i64))
(define (value [flag : bool]) : Marked
  (ann (ann (if flag (Marked 1) (Marked 2)) : Marked) : Marked)
  (let [_ignored (Marked 3)] unit)
  (Marked 4))")
    "source check")
  (test.assert-i64-eq
    semantic-facts-test-discarded-marked
    1
    "one canonical discard")
  (test.assert-i64-eq semantic-facts-test-discarded-line 3 "outer wrapper span")
  (test.assert-i64-eq semantic-facts-test-returned-marked 1 "function tail")
  (test.assert-true
    (semantic-facts-test-source "(define (value) : i64 1)")
    "next job check")
  (test.assert-i64-eq
    semantic-facts-test-discarded-marked
    0
    "no cross-job discards")
  (test.assert-i64-eq
    semantic-facts-test-returned-marked
    0
    "no cross-job returns"))

(define (semantic-facts-test-use-code
  [use : (& facts.CompilerSemanticValueUse)]) : i64
  (match use
    [(Returned) 1]
    [(Discarded) 2]
    [(Unreliable) 3]
    [(Consumed) 4]))

(define (semantic-facts-test-has-use?
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]
  [line : i64]
  [type-name : (& type-name str)]
  [expected : facts.CompilerSemanticValueUse]) : bool
  (for [index
    (iterator.range 0 (facts.compiler-semantic-facts-expression-count snapshot))]
    (match (facts.compiler-semantic-facts-expression-at snapshot index)
      [(facts.CompilerSemanticFactLookup.Found fact)
        (when
          (and
            (= fact.expression fact.report-expression)
            (= (cast fact.span.start-line : i64) line)
            (string.eq (& fact.resolved-type.text) type-name))
          (return
            (=
              (semantic-facts-test-use-code (& fact.value-use))
              (semantic-facts-test-use-code (& expected)))))]
      [_ unit]))
  false)

(define (semantic-facts-test-return-uses
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 3 "i64" (Returned))
    "compatible named tail")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 6 "unit" (Returned))
    "compatible lambda tail")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 8 "Marked" (Discarded))
    "named discard survives recovery")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 9 "bool" (Unreliable))
    "incompatible named tail")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 12 "Marked" (Discarded))
    "lambda discard survives recovery")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 13 "bool" (Unreliable))
    "incompatible lambda tail")
  (test.assert-true
    (semantic-facts-test-has-use? snapshot 16 "Marked" (Unreliable))
    "required unit is not a discard"))

(test
  semantic-facts-return-compatibility-in-recovered-bodies
  (test.assert-true
    (not
      (semantic-facts-test-source-with-consumer
        "(defstruct Marked (:must-use) (value i64))
(define (good) : i64
  7)
(define (make-unit) : (-> unit)
  (lambda () : unit
    unit))
(define (bad) : i64
  (Marked 9)
  true)
(define (make-bad) : (-> i64)
  (lambda () : i64
    (Marked 3)
    false))
(define (required-unit) : unit
  (while true
    (Marked 4)))"
        semantic-facts-test-return-uses))
    "the mismatched returns and loop are rejected"))

(test
  semantic-facts-inline-tests-share-the-unsafe-fallback-check
  (let
    [source : String
      "(defstruct Marked (:must-use) (value i64))
(defmacro (identity [value : Expr]) : Expr value)
(define (runtime) : unit (unsafe (identity unit)))
(test first-test (unsafe (identity unit)) (Marked 1) unit)
(test second-test (unsafe (identity unit)) (Marked 2) unit)
(test bad-tail (Marked 3))"]
    [cfgs
      (parser.compiler-cfg-enable
        (lint_driver.selfhost-lint-language-cfgs
          (& (lint_driver.selfhost-lint-default-invocation true)))
        "test")]
    [before : i64 tc_api.compiler-typecheck-pipeline-runs]
    [with-fallback : lint_core.LintFindings
      (lint_driver.selfhost-lint-typed-findings-for-baseline
        (& "combined_inline_check.tl")
        (& source)
        (compiler_check_core.CompilerCheckEntry.Text (string.copy (& source)))
        (& (roots.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        cfgs
        true
        true
        0
        false
        (lint_manual_result.manual-result-scan-disabled)
        (lint_match_coverage.coverage-scan-disabled)
        (lint_reborrow.reborrow-scan-disabled))]
    [combined-runs : i64 (- tc_api.compiler-typecheck-pipeline-runs before)]
    [without-fallback : lint_core.LintFindings
      (lint_driver.selfhost-lint-typed-findings-for-baseline
        (& "combined_inline_check.tl")
        (& source)
        (compiler_check_core.CompilerCheckEntry.Text (string.copy (& source)))
        (& (roots.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        cfgs
        false
        true
        0
        false
        (lint_manual_result.manual-result-scan-disabled)
        (lint_match_coverage.coverage-scan-disabled)
        (lint_reborrow.reborrow-scan-disabled))]
    (test.assert-i64-eq combined-runs 1 "one shared pipeline")
    (test.assert-i64-eq
      (- tc_api.compiler-typecheck-pipeline-runs before)
      2
      "one more pipeline with unsafe tracking disabled")
    (test.assert-i64-eq
      (lint_core.lint-findings-count with-fallback)
      3
      "one runtime unsafe finding and two test discards")
    (test.assert-i64-eq
      (lint_core.lint-findings-count without-fallback)
      2
      "the same two test discards with unsafe tracking disabled")))

(define semantic-facts-parity-signature : String
  "")
(define semantic-facts-parity-count : i64
  0)
(define semantic-facts-parity-propagate-count : i64
  0)
(define semantic-facts-parity-result-count : i64
  0)

(define (semantic-facts-parity-provenance-tag
  [prov : (& facts.CompilerSemanticFactProvenance)]) : String
  (match prov
    [(Source) "source"]
    [(CheckedGenerated) "generated"]
    [(MacroArgument) "macro-arg"]
    [(Synthetic) "synthetic"]
    [(Unknown) "unknown"]))

(define (semantic-facts-parity-must-use-tag
  [kind : (& facts.CompilerSemanticMustUse)]) : String
  (match kind
    [(Unmarked) "unmarked"]
    [(Marked) "marked"]
    [(Result) "result"]
    [(Propagate) "propagate"]))

(define (semantic-facts-parity-str-lt? [left : (& str)] [right : (& str)]) : bool
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    [limit : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    (for [i (iterator.range 0 limit)]
      (let
        [lc : u32 (cast (string.char-at left i) : u32)]
        [rc : u32 (cast (string.char-at right i) : u32)]
        (when (< lc rc) (return true))
        (when (> lc rc) (return false))))
    (< left-len right-len)))

(define (semantic-facts-parity-collect-consumer
  [_context : i64]
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
  (let
    [entries : (__tl_dyn-array String) (__tl_make-array String 0)]
    [out : String ""]
    (set! semantic-facts-parity-count 0)
    (set! semantic-facts-parity-propagate-count 0)
    (set! semantic-facts-parity-result-count 0)
    (for [index
      (iterator.range
        0
        (facts.compiler-semantic-facts-expression-count snapshot))]
      (match (facts.compiler-semantic-facts-expression-at snapshot index)
        [(facts.CompilerSemanticFactLookup.Found fact)
          (when
            (and
              (= fact.expression fact.report-expression)
              (facts.compiler-semantic-fact-editable? (& fact))
              (match (& fact.value-use)
                [(Discarded) true]
                [_ false])
              (match (& fact.must-use)
                [(Unmarked) false]
                [_ true]))
            (+= semantic-facts-parity-count 1)
            (match (& fact.must-use)
              [(Propagate) (+= semantic-facts-parity-propagate-count 1)]
              [(Result) (+= semantic-facts-parity-result-count 1)]
              [_ unit])
            (__tl_array-push!
              entries
              (str_cat.str-cat
                (string.copy (& fact.path))
                ":"
                (string.int->string (cast fact.span.start-line : i64))
                ":"
                (string.int->string (cast fact.span.start-col : i64))
                "-"
                (string.int->string (cast fact.span.end-line : i64))
                ":"
                (string.int->string (cast fact.span.end-col : i64))
                ":"
                (semantic-facts-parity-provenance-tag (& fact.provenance))
                ":"
                (semantic-facts-parity-must-use-tag (& fact.must-use))
                ":"
                (string.copy (& fact.must-use-type))
                "\n")))]
        [_ unit]))
    ;; Insertion-sort lines so comparison is independent of recording order.
    (let
      [n : i64 (array-length entries)]
      (for [i (iterator.range 1 n)]
        (let
          [j : i64 i]
          (while (and
            (> j 0)
            (semantic-facts-parity-str-lt?
              (& (array-ref entries j))
              (& (array-ref entries (- j 1)))))
            (let
              [a : String (string.copy (& (array-ref entries (- j 1))))]
              [b : String (string.copy (& (array-ref entries j)))]
              (set! (array-ref entries (- j 1)) b)
              (set! (array-ref entries j) a)
              (-= j 1)))))
      (for [i (iterator.range 0 n)]
        (set! out (str_cat.str-cat out (string.copy (& (array-ref entries i))))))
      (set! semantic-facts-parity-signature out))))

(define (semantic-facts-parity-run-mode
  [source : String]
  [must-use-only? : bool]) : bool
  (let
    [owner : arena.Arena (arena.make)]
    [_next-job : unit (check.compiler-check-reset-interns!)]
    [result : check.ResultCompilerCheck
      (facts.compiler-check-semantic-request
        (facts.CompilerSemanticCheckRequest
          (check.CompilerSemanticCheckInput.Source
            "semantic_facts_parity.tl"
            source)
          (roots.new)
          (check.compiler-check-language-cfgs)
          (tc.tc-serial-job-state)
          (unsafe
            (arena.from-raw-handle (arena.raw-handle owner)))
          false
          must-use-only?
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          (__tl_make-array i64 0)
          0
          semantic-facts-parity-collect-consumer))]
    (arena.destroy-safe! owner)
    (tc.compiler-typecheck-reset-file-state!)
    (test.assert-i64-eq
      tc.tc-semantic-observed-jobs
      0
      "observed jobs counter returns to zero")
    (test.assert-i64-eq
      tc.tc-semantic-expression-observed-jobs
      0
      "expression-observed jobs counter returns to zero")
    (match result
      [(check.ResultCompilerCheck.Ok _ _) true]
      [(check.ResultCompilerCheck.Err _ _) false])))

(define (semantic-facts-assert-discard-only-parity
  [source : (& str)]
  [expect-ok? : bool]
  [expect-count : i64]
  [label : (& str)]) : unit
  (let
    [full-ok? : bool
      (semantic-facts-parity-run-mode (string.copy source) false)]
    [full-sig : String (string.copy (& semantic-facts-parity-signature))]
    [full-count : i64 semantic-facts-parity-count]
    [fast-ok? : bool (semantic-facts-parity-run-mode (string.copy source) true)]
    [fast-sig : String (string.copy (& semantic-facts-parity-signature))]
    [fast-count : i64 semantic-facts-parity-count]
    (test.assert-true (= full-ok? expect-ok?) (string.copy label))
    (test.assert-true (= fast-ok? expect-ok?) (string.copy label))
    (test.assert-i64-eq full-count expect-count (string.copy label))
    (test.assert-i64-eq fast-count expect-count (string.copy label))
    (test.assert-string-eq fast-sig full-sig (string.copy label))))

(test
  semantic-facts-discard-only-parity-source-ann-and-macros
  (semantic-facts-assert-discard-only-parity
    "(defstruct Marked (:must-use) (value i64))
(defstruct Plain (value i64))
(defmacro (id [x : Expr]) : Expr x)
(defmacro (fwd [x : Expr]) : Expr `(id ,x))
(defmacro (ann-id [x : Expr]) : Expr `(ann ,x : Marked))
(defmacro (drop-arg [x : Expr]) : Expr `(begin ,x unit))
(defmacro (synth-drop) : Expr `(begin (Marked 99) unit))
(define (run [flag : bool]) : Marked
  (Marked 1)
  (Plain 2)
  (ann (ann (if flag (Marked 3) (Marked 4)) : Marked) : Marked)
  (ann (id (Marked 5)) : Marked)
  (id (Marked 6))
  (fwd (Marked 7))
  (ann-id (Marked 8))
  (drop-arg (Marked 9))
  (synth-drop)
  (let [_keep (Marked 10)] unit)
  (Marked 11))"
    true
    7
    "source, ann, id/fwd/ann-id/drop-arg macro arguments and synthetic suppression match full mode"))

(test
  semantic-facts-discard-only-parity-while-post-diverge-top-level-and-recovery
  (semantic-facts-assert-discard-only-parity
    "(defstruct Marked (:must-use) (value i64))
(define top-val : i64
  (begin
    (Marked 1)
    7))
(define (post-diverge) : unit
  (return unit)
  (Marked 2)
  unit)"
    true
    1
    "top-level def discard is reported and post-diverge capture discard is suppressed identically")
  (semantic-facts-assert-discard-only-parity
    "(defstruct Marked (:must-use) (value i64))
(define (bad-while) : unit
  (while true
    (Marked 1)
    unit))
(define (bad-recovery) : i64
  (Marked 2)
  true)
(define (bad-lambda) : (-> i64)
  (lambda () : i64
    (Marked 3)
    false))"
    false
    2
    "while unit-each and recovered function/lambda discards match full mode"))

(test
  semantic-facts-discard-only-parity-spmd-and-lambda-in-spmd
  (let
    [source : String
      "(defenum Res (:must-use) (Ok i64) (Err i64))
(define (ok-res [v : i64]) : Res (Res.Ok v))
(define (spmd-cases [r : Res]) : Res
  (ok-res 1)
  (foreach ([i : i64 (begin (ok-res 2) 0) 4])
    (begin
      (ok-res 3)
      (let [f : (-> Res) (lambda () : Res (ok-res 4) (Res.Ok i))] unit)
      unit))
  (foreach ([r2 : i64 0 2] [c2 : i64 0 2])
    (begin
      (ok-res 5)
      unit))
  (spmd-scan sum ([i : i64 0 4] [p : i64 0]) i (begin (ok-res 6) unit))
  (let [_n : i64 (spmd-compact ([i : i64 0 4] [s : i64 0]) (begin r (= i 1)) (begin (ok-res 8) unit))] unit)
  (Res.Ok 0))"]
    (semantic-facts-assert-discard-only-parity
      (& source)
      true
      8
      "SPMD and lambda-in-SPMD Propagate vs Result parity")
    (test.assert-i64-eq
      semantic-facts-parity-propagate-count
      3
      "direct body, foreach bound, and lambda-in-SPMD allow early exit (Propagate)")
    (test.assert-i64-eq
      semantic-facts-parity-result-count
      5
      "foreach, foreach2, scan body, compact keep/body forbid early exit (Result)")))

(test
  semantic-facts-nested-full-and-discard-only-jobs-stay-balanced
  (with-scratch
    (let
      [outer : tc.TcJobState (tc.tc-job-state-new)]
      [inner : tc.TcJobState (tc.tc-job-state-new)]
      [discard-recorder : facts.CompilerSemanticFactRecorder
        (facts.compiler-semantic-fact-recorder-new
          (&
            (__tl_make-array
              (facts.CompilerSemanticFactSource
                "discard.tl"
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                false)))
          true)]
      [discard-observer : tc.TcSemanticObserver
        (facts.compiler-semantic-fact-recorder-observer discard-recorder)]
      [full-recorder : facts.CompilerSemanticFactRecorder
        (facts.compiler-semantic-fact-recorder-new
          (&
            (__tl_make-array
              (facts.CompilerSemanticFactSource
                "full.tl"
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                false)))
          false)]
      [full-observer : tc.TcSemanticObserver
        (facts.compiler-semantic-fact-recorder-observer full-recorder)]
      [cov-pos : (__tl_dyn-array i64) (__tl_make-array i64 1)]
      (set! (array-ref cov-pos 0) 1048577)
      (let
        [cov-recorder : facts.CompilerSemanticFactRecorder
          (facts.compiler-semantic-fact-recorder-new
            (&
              (__tl_make-array
                (facts.CompilerSemanticFactSource
                  "cov.tl"
                  (__tl_make-array i64 0)
                  cov-pos
                  (__tl_make-array i64 0)
                  false)))
            true)]
        [cov-observer : tc.TcSemanticObserver
          (facts.compiler-semantic-fact-recorder-observer cov-recorder)]
        (test.assert-true
          (tc.tc-semantic-observer-discard-only? discard-observer)
          "must-use-only with no propagation/coverage is discard-only")
        (test.assert-true
          (not (tc.tc-semantic-observer-discard-only? full-observer))
          "full recorder is not discard-only")
        (test.assert-true
          (not (tc.tc-semantic-observer-discard-only? cov-observer))
          "coverage positions clear discard-only")
        (tc.tc-job-state-set-semantic-observer! outer discard-observer)
        (test.assert-i64-eq
          tc.tc-semantic-observed-jobs
          1
          "outer discard-only observed")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          0
          "outer discard-only leaves expression-observed at zero")
        (tc.tc-job-state-set-semantic-observer! inner full-observer)
        (test.assert-i64-eq
          tc.tc-semantic-observed-jobs
          2
          "nested full observed")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          1
          "nested full increments expression-observed")
        (tc.tc-job-state-set-semantic-observer! outer cov-observer)
        (test.assert-i64-eq
          tc.tc-semantic-observed-jobs
          2
          "in-place replacement keeps observed")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          2
          "replacing discard-only with coverage observer increments expression-observed")
        (tc.tc-job-state-set-semantic-observer! inner discard-observer)
        (test.assert-i64-eq
          tc.tc-semantic-observed-jobs
          2
          "in-place downgrade keeps observed")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          1
          "replacing full with discard-only decrements expression-observed")
        (tc.tc-job-state-set-semantic-observer! outer (tc.TcSemanticObserver 0))
        (test.assert-i64-eq tc.tc-semantic-observed-jobs 1 "outer retired")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          0
          "expression-observed returns to zero while inner discard-only stays active")
        (tc.tc-job-state-set-semantic-observer! inner (tc.TcSemanticObserver 0))
        (test.assert-i64-eq tc.tc-semantic-observed-jobs 0 "both retired")
        (test.assert-i64-eq
          tc.tc-semantic-expression-observed-jobs
          0
          "expression-observed stays zero")))))

(test
  semantic-facts-each-source-keeps-its-generated-provenance
  (with-scratch
    (let
      [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
      [recorder : facts.CompilerSemanticFactRecorder
        (facts.compiler-semantic-fact-recorder-new
          (&
            (__tl_make-array
              (facts.CompilerSemanticFactSource
                "entry.tl"
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                false)
              (facts.CompilerSemanticFactSource
                "generated.tl"
                (__tl_make-array i64 0)
                (__tl_make-array i64 0)
                none
                true)))
          true)]
      [slot : (__tl_dyn-array facts.CompilerSemanticFactRecorderData)
        (facts.compiler-semantic-fact-recorder-slot recorder)]
      (facts.compiler-semantic-fact-recorder-activate!
        (&mut (array-ref slot 0))
        1)
      (test.assert-true
        (match (array-ref slot 0).source-provenance
          [(CheckedGenerated) true]
          [_ false])
        "a generated non-entry source records checked-generated facts")
      (test.assert-true
        (string.eq (& (array-ref slot 0).request-path) "generated.tl")
        "activation switches the requested path")
      (facts.compiler-semantic-fact-recorder-activate!
        (&mut (array-ref slot 0))
        0)
      (test.assert-true
        (match (array-ref slot 0).source-provenance
          [(Source) true]
          [_ false])
        "the entry source records source facts again"))))