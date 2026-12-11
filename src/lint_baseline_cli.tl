(import stdlib.arena)
(import cli_event_core as events)
(import stdlib.fs)
(import lint_config_core as config)
(import compiler_ir_types as ir)
(import stdlib.hash)
(import stdlib.io)
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.str_cat_runtime as cat)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import stdlib.hashmap)
(import (hashmap.hashmap String String) as hints)
(import (hashmap.hashmap i64 i64) as ids)
(import compiler_ast_types as ast)
(import compiler_load as load)
(import compiler_semantic_lint_facts as facts)
(import lint_core)
(import cli_option_core as cli)
(import lint_policy_core as lint_policy)
(import lint_result_core as lint_result)
(import lint_baseline_core as baseline)
(import lint_baseline_identity as identity)

(defstruct Options
  (path String)
  (generate bool)
  (root String)
  (package String)
  (ratchet String)
  (generated strings.Vec))

(define (options) : Options
  (Options "" false "" "" "" (strings.new)))

(define (option! [config : (&mut Options)] [args : (&mut cli.CliArgs)]) : bool
  (cond
    [(or
      (string.eq (& args.name) "--baseline")
      (string.eq (& args.name) "--generate-baseline"))
      (unless
        (string.eq (& config.path) "")
        (cli.cli-args-fail! args "lint: specify one baseline mode"))
      (set! config.generate (string.eq (& args.name) "--generate-baseline"))
      (set! config.path (cli.cli-args-value args))
      (when
        (string.eq (& config.path) "")
        (cli.cli-args-fail! args "lint: baseline path must be nonempty"))]
    [(string.eq (& args.name) "--baseline-root")
      (set! config.root (cli.cli-args-value args))]
    [(string.eq (& args.name) "--baseline-package")
      (set! config.package (cli.cli-args-value args))]
    [(string.eq (& args.name) "--baseline-ratchet")
      (set! config.ratchet (cli.cli-args-value args))
      (unless
        (or
          (string.eq (& config.ratchet) "stale")
          (string.eq (& config.ratchet) "report"))
        (cli.cli-args-fail!
          args
          "lint: --baseline-ratchet expects report or stale"))]
    [(string.eq (& args.name) "--baseline-generated")
      (let
        [path (cli.cli-args-value args)]
        (unless
          (baseline.valid-path? (& path))
          (cli.cli-args-fail!
            args
            "lint: --baseline-generated expects a canonical package-relative path"))
        (strings.push-ref! (&mut config.generated) path))]
    [else (return false)])
  true)

(define (validate-override! [options : (& Options)] [args : (&mut cli.CliArgs)]) : unit
  (when
    (and options.generate (not (string.eq (& options.ratchet) "")))
    (cli.cli-args-fail! args "lint: --baseline-ratchet requires --baseline")))

(define (override [options : (& Options)]) : config.CliBaseline
  (config.CliBaseline
    (if (string.eq (& options.path) "")
      Inherit
      (Select
        (if options.generate
          Generate
          Check)
        (string.copy (& options.path))))
    (cond
      [(string.eq (& options.ratchet) "stale") Stale]
      [(string.eq (& options.ratchet) "report") Report]
      [else Unspecified])))

(defenum Snapshot
  (:must-use)
  (Missing)
  (Bytes String)
  (Error))

(define (snapshot [path : (& str)]) : Snapshot
  (match (io.file-open path OpenRead)
    [(ErrIoFile error)
      (match error
        [(IoNotFound _) Missing]
        [_ Error])]
    [(OkIoFile handle)
      (let
        [out (text_buf.empty)]
        [size : i64 0]
        [ok true]
        [done false]
        (while (and ok (not done))
          (match (io.file-read-chunk (& handle) 32768)
            [(ErrIoRead _) (set! ok false)]
            [(OkIoRead chunk)
              (+= size (byte_buf.len (& chunk.bytes)))
              (set! done chunk.eof)
              (if (> size baseline.max-bytes)
                (set! ok false)
                (set!
                  out
                  (text_buf.append out (byte_buf.to-string chunk.bytes))))]))
        (match (io.file-close handle)
          [(ErrIoUnit _) (set! ok false)]
          [_ unit])
        (if ok
          (Bytes (text_buf.render out))
          Error))]))

(defstruct Artifact
  (path String)
  (package String)
  (generate bool)
  (strict bool)
  (generated strings.Vec))

(defstruct Run
  (config Artifact)
  (initial Snapshot)
  (old strings.Vec)
  (current baseline.Census)
  (bindings identity.Paths)
  (owner i64)
  (seen hints.Map)
  (paths strings.Vec)
  (path-error bool)
  ;; Inputs whose typecheck failed: syntax findings still match, but their
  ;; semantic findings are absent from this census (as with --check).
  (semantic-skipped strings.Vec))

(defenum Prepared
  (:must-use)
  (Ok Run)
  (Err String))

(define (prepare
  [options : Options]
  [resolved : (& config.ResolvedLintConfig)]
  [cwd : (& str)]
  [root : (& str)]) : Prepared
  (let
    [config
      (Artifact
        (string.copy (& resolved.baseline.bound-path))
        (string.copy (& resolved.package))
        (match resolved.baseline.mode
          [(Generate) true]
          [_ false])
        (match resolved.baseline.mode
          [(Ratchet) true]
          [_ false])
        options.generated)]
    [bindings
      (identity.paths
        cwd
        (if (string.eq (& options.root) "")
          (string.copy root)
          (string.copy (& options.root)))
        (ir.CompilerDebugPathRemap
          (string.copy (& resolved.remap.from))
          (string.copy (& resolved.remap.to))))]
    [old (strings.new)]
    [initial (snapshot (& config.path))]
    (unless
      (baseline.valid-package? (& config.package))
      (return (Err "invalid package identity")))
    (match (& initial)
      [(Error) (return (Err "baseline read failed or byte limit exceeded"))]
      [(Missing) (unless config.generate (return (Err "missing baseline")))]
      [(Bytes data)
        (match (baseline.decode data (& config.package))
          [(Invalid reason) (return (Err reason))]
          [(Valid rows) (unless config.generate (set! old rows))])])
    (Ok
      (Run
        config
        initial
        old
        (baseline.new)
        bindings
        (arena.raw-handle (arena.current))
        (hints.new)
        (strings.new)
        false
        (strings.new)))))

(defstruct File
  (source identity.Indexed)
  (semantic hints.Map)
  (sites hints.Map)
  (witnesses hints.Map)
  (generated bool)
  (paths identity.Paths))

(define (source-stamp [text : (& str)]) : String
  (cat.str-cat
    (string.int->string (string-length text))
    "/"
    (string.int->string (hash.string-key text))))

(define (file [address : i64] [path : (& str)] [source : (& str)]) : File
  (when
    (= address 0)
    (return
      (File
        identity.Indexed.Invalid
        (hints.new)
        (hints.new)
        (hints.new)
        false
        (identity.paths "." "." (ir.CompilerDebugPathRemap "" "")))))
  (let
    [run
      (unsafe
        (int->ptr (cast address : u64) : (MutPtr Run)))]
    [state
      (unsafe
        (ptr-read (ptr-cast run : (Ptr Run))))]
    [relative (identity.relative-path (& state.bindings) path)]
    [generated false]
    (unsafe
      (for [i (iterator.range 0 state.config.generated.len)]
        (when
          (string.eq
            (& relative)
            (& (array-ref state.config.generated.slots i)))
          (set! generated true)))
      (in-arena
        (arena.from-raw-handle state.owner)
        (when
          (or
            (string.eq (& relative) "")
            (match (hints.get-borrowed (& state.seen) (& relative))
              [(LookupFound _) true]
              [_ false]))
          (set! state.path-error true))
        (strings.push-ref!
          (&mut state.paths)
          (cli.compiler-invocation-path path (& state.bindings.cwd)))
        (hints.insert-ref!
          (&mut state.seen)
          (string.copy (& relative))
          (source-stamp source))))
    (unsafe
      (set! (deref run).path-error state.path-error)
      (set! (deref run).seen state.seen)
      (set! (deref run).paths state.paths))
    (File
      (identity.index-source relative source)
      (hints.new)
      (hints.new)
      (hints.new)
      generated
      state.bindings)))

(define (semantic-skipped! [address : i64] [path : (& str)]) : unit
  (when (= address 0) (return unit))
  (let
    [run
      (unsafe
        (int->ptr (cast address : u64) : (MutPtr Run)))]
    [state
      (unsafe
        (ptr-read (ptr-cast run : (Ptr Run))))]
    (unsafe
      (in-arena
        (arena.from-raw-handle state.owner)
        (strings.push-ref!
          (&mut state.semantic-skipped)
          (identity.relative-path (& state.bindings) path)))
      (set! (deref run).semantic-skipped state.semantic-skipped))))

(define (site [span : (& ast.AstSourceSpan)] [rule : (& str)]) : String
  (cat.str-cat
    (string.copy rule)
    "/"
    (string.int->string (cast span.start-line : i64))
    "/"
    (string.int->string (cast span.start-col : i64))))

(define (same-resolution?
  [a : (& facts.CompilerSemanticFactIdentity)]
  [b : (& facts.CompilerSemanticFactIdentity)]) : bool
  (and
    (= a.handle b.handle)
    (= a.local b.local)
    (= a.function b.function)
    (= a.scope b.scope)
    (string.eq (& a.name) (& b.name))
    (string.eq (& a.path) (& b.path))))

;; Transparent wrappers share a report expression with the checked operand.
;; Its row supplies the resolution while the outer row owns diagnostic
;; provenance. All indices in this join retire with the snapshot.
;; The reliable resolution of each reported expression of `path`, or of every
;; source when `path` is empty: expressions are unique within one check.
(define (resolutions
  [snapshot : (& facts.CompilerSemanticFacts)]
  [path : (& str)]
  [active : bool]) : ids.Map
  (let
    [map (ids.new)]
    (when
      active
      (for [i
        (iterator.range
          0
          (facts.compiler-semantic-facts-expression-count snapshot))]
        (match (facts.compiler-semantic-facts-expression-at snapshot i)
          [(Found row)
            (when
              (and
                (or (string.eq path "") (string.eq (& row.path) path))
                (match (& row.reliability)
                  [(Reliable) true]
                  [_ false])
                (match (& row.resolved-value.kind)
                  [(None) false]
                  [_ true]))
              (let
                [prior
                  (ids.lookup-value-or
                    (ids.get (& map) row.report-expression)
                    -1)]
                (cond
                  [(= prior -1)
                    (ids.insert-ref! (&mut map) row.report-expression i)]
                  [(>= prior 0)
                    (match (facts.compiler-semantic-facts-expression-at
                      snapshot
                      prior)
                      [(Found other)
                        (unless
                          (same-resolution?
                            (& other.resolved-value)
                            (& row.resolved-value))
                          (ids.insert-ref! (&mut map) row.report-expression -2))]
                      [_ unit])]
                  [else unit])))]
          [_ unit])))
    map))

(define (witness! [map : (&mut hints.Map)] [key : (& str)] [id : String]) : unit
  (unless
    (string.eq key "")
    (match (hints.get-borrowed map key)
      [(LookupFound prior)
        (unless
          (string.eq (& prior) (& id))
          (hints.insert-ref! map (string.copy key) ""))]
      [_ (hints.insert-ref! map (string.copy key) id)])))

(define (local-form
  [source : (& identity.Source)]
  [value : (& facts.CompilerSemanticFactIdentity)]) : String
  (let
    [i
      (identity.offset-token source value.span.start-line value.span.start-col)]
    (if (< i 0)
      ""
      (identity.binding-form source i))))

;; Snapshot-local function and binding indices only witness uniqueness.
;; Include every declaration, even when only one of two binders is discarded.
(define (binding-slot
  [value : (& facts.CompilerSemanticFactIdentity)]
  [form : (& str)]) : String
  (cat.str-cat
    (string.int->string value.function)
    "/"
    (identity.frame (& value.name))
    (string.copy form)))

(define (binding-candidates
  [address : i64]
  [snapshot : (& facts.CompilerSemanticFacts)]
  [path : (& str)]) : hints.Map
  (let
    [map (hints.new)]
    (when
      (!= address 0)
      (let
        [file
          (unsafe
            (ptr-read (int->ptr (cast address : u64) : (Ptr File))))]
        (match (& file.source)
          [(Ok source)
            (for [i
              (iterator.range
                0
                (facts.compiler-semantic-facts-binding-count snapshot))]
              (match (facts.compiler-semantic-facts-binding-at snapshot i)
                [(Found value)
                  (when
                    (string.eq (& value.path) path)
                    (witness!
                      (&mut map)
                      (binding-slot (& value) (local-form source (& value)))
                      (string.int->string value.local)))]
                [_ unit]))]
          [_ unit])))
    map))

(define (resolved-key
  [candidates : (& hints.Map)]
  [source : (& identity.Source)]
  [rule : (& str)]
  [fact : (& facts.CompilerSemanticExpressionFact)]
  [owner : (& str)]
  [paths : (& identity.Paths)]
  [value : (& facts.CompilerSemanticFactIdentity)]) : String
  (let
    [form : String ""]
    (when
      (match (& value.kind)
        [(or (Local) (Parameter)) true]
        [_ false])
      (unless (string.eq (& value.path) (& fact.path)) (return ""))
      (set! form (local-form source value))
      (when (string.eq (& form) "") (return ""))
      (unless
        (match (hints.get-borrowed candidates (binding-slot value (& form)))
          [(LookupFound witness)
            (string.eq (& witness) (string.int->string value.local))]
          [_ false])
        (return "")))
    (identity.semantic-key source rule fact owner paths value (& form))))

(define (semantic!
  [file : (&mut File)]
  [snapshot : (& facts.CompilerSemanticFacts)]
  [fact : (& facts.CompilerSemanticExpressionFact)]
  [resolutions : (& ids.Map)]
  [candidates : (& hints.Map)]) : unit
  (match (& file.source)
    [(Ok source)
      (let
        [rule (lint_core.lint-rule-unused-must-use-value-id)]
        [slot (site fact.span (& rule))]
        [key
          (match (hints.get-borrowed (& file.semantic) (& slot))
            [(LookupFound _) ""]
            [_
              (match (facts.compiler-semantic-facts-function-at
                snapshot
                fact.function)
                [(Found function)
                  (let
                    [index
                      (ids.lookup-value-or
                        (ids.get resolutions fact.report-expression)
                        -1)]
                    (if (= index -2)
                      ""
                      (match (facts.compiler-semantic-facts-expression-at
                        snapshot
                        index)
                        [(Found operand)
                          (resolved-key
                            candidates
                            source
                            (& rule)
                            fact
                            (& function.identity.name)
                            (& file.paths)
                            (& operand.resolved-value))]
                        [_
                          (resolved-key
                            candidates
                            source
                            (& rule)
                            fact
                            (& function.identity.name)
                            (& file.paths)
                            (& fact.resolved-value))])))]
                [_ ""])])]
        (hints.insert-ref! (&mut file.semantic) slot key))]
    [_ unit]))

(define (finding-site [finding : (& lint_core.LintFinding)]) : String
  (cat.str-cat
    (site finding.span (& finding.rule-id))
    "/"
    (string.copy (& finding.subject))))

(define (note-site! [file : (&mut File)] [finding : (& lint_core.LintFinding)]) : unit
  (let
    [slot (finding-site finding)]
    [candidate
      (match (hints.get-borrowed (& file.sites) (& slot))
        [(LookupFound _) ""]
        [_
          (if (string.eq
            (& finding.rule-id)
            (lint_core.lint-rule-unused-must-use-value-id))
            (match (hints.get-borrowed
              (& file.semantic)
              (& (site finding.span (& finding.rule-id))))
              [(LookupFound value) value]
              [_ ""])
            (match (& file.source)
              [(Ok source)
                (identity.source-key
                  source
                  (& finding.rule-id)
                  (ast.clone-ast-source-span (& finding.span))
                  (if file.generated
                    "checked-generated"
                    "editable-source")
                  (& finding.subject))]
              [_ ""]))])]
    (when
      (string.eq (& finding.rule-id) "unused-variable")
      (witness! (&mut file.witnesses) (& candidate) (string.copy (& slot))))
    (hints.insert-ref! (&mut file.sites) slot candidate)))

(define (item-position [item : (& lint_policy.LintPolicyResolvedFinding)]) : i64
  (+
    (* (cast item.finding.span.start-line : i64) 2147483648)
    (cast item.finding.span.start-col : i64)))

;: The census identity of one composed item of a file whose sites are noted,
;: or "" when it has none.
(define (item-key
  [file : (& File)]
  [item : (& lint_policy.LintPolicyResolvedFinding)]) : String
  (let
    [candidate
      (match (hints.get-borrowed
        (& file.sites)
        (& (finding-site (& item.finding))))
        [(LookupFound value) value]
        [_ ""])]
    (match (hints.get-borrowed (& file.witnesses) (& candidate))
      [(LookupFound witness)
        (if (string.eq (& witness) "")
          ""
          candidate)]
      [_ candidate])))

(define (collect!
  [address : i64]
  [file : (& File)]
  [item : (& lint_policy.LintPolicyResolvedFinding)]) : unit
  (let
    [run
      (unsafe
        (int->ptr (cast address : u64) : (MutPtr Run)))]
    [state
      (unsafe
        (ptr-read (ptr-cast run : (Ptr Run))))]
    [slot (finding-site (& item.finding))]
    [rank (lint_result.lint-result-level-rank item)]
    [position (item-position item)]
    [key (item-key file item)]
    (when
      (string.eq (& key) "")
      (cli.cli-tool-write-report
        (cat.str-cat "ambiguous-or-unbaselineable " slot "\n")))
    (unsafe
      (in-arena
        (arena.from-raw-handle state.owner)
        (baseline.record!
          (&mut state.current)
          (string.copy (& key))
          rank
          position))
      (set! (deref run).current state.current))))

(define (error-status [reason : (& str)]) : i64
  (events.report-error
    (cat.str-cat "lint baseline: " (string.copy reason) "\n"))
  2)

(define (unchanged? [initial : (& Snapshot)] [path : (& str)]) : bool
  (match (snapshot path)
    [(Missing)
      (match initial
        [(Missing) true]
        [_ false])]
    [(Bytes current)
      (match initial
        [(Bytes old) (string.eq old (& current))]
        [_ false])]
    [(Error) false]))

(define (sources-current? [run : (& Run)]) : bool
  (for [i (iterator.range 0 run.paths.len)]
    (let
      [ok
        (with-scratch
          (let
            [path (string.copy (& (array-ref run.paths.slots i)))]
            [relative (identity.relative-path (& run.bindings) (& path))]
            (match (hints.get-borrowed (& run.seen) (& relative))
              [(LookupFound stamp)
                (let
                  [size (fs.file-size (& path))]
                  (and
                    (>= size 0)
                    (stamp-size-matches? (& stamp) size)
                    (match (io.try-read-file (& path))
                      [(OkIoBytes data)
                        (string.eq
                          (& stamp)
                          (source-stamp (& (byte_buf.to-string data))))]
                      [_ false])))]
              [_ false])))]
      (unless ok (return false))))
  true)

(define (stamp-size-matches? [stamp : (& str)] [size : i64]) : bool
  (let
    [end (string.index-of-byte stamp 0 (cast '/' : u8))]
    (and
      (> end 0)
      (string.eq (string.substring stamp 0 end) (string.int->string size)))))

(define (publish-staged [run : (& Run)] [path : (& str)]) : bool
  (let
    [lock (cat.str-cat (string.copy (& run.config.path)) ".lint-baseline.lock")]
    (match (fs.try-mkdir (& lock))
      [(ErrIoUnit _) false]
      [(OkIoUnit)
        (let
          [ok
            (and
              (unchanged? (& run.initial) (& run.config.path))
              (= (fs.rename-status path (& run.config.path)) 0))]
          (match (fs.try-remove-dir (& lock))
            [(OkIoUnit) ok]
            [_ false]))])))

(define (publish [run : (& Run)] [artifact : String]) : bool
  (let
    [dir (load.compiler-load-dirname (& run.config.path))]
    (match (fs.try-create-temp-dir-in
      (if (string.eq (& dir) "")
        "."
        dir)
      ".lint-baseline")
      [(ErrIoString _) false]
      [(OkIoString stage)
        (let
          [path (fs.path-join (& stage) "baseline")]
          [buf (byte_buf.from-string artifact)]
          [ok
            (and
              (= (io.write-file-status (& path) (byte_buf.as-bytes (& buf))) 0)
              (publish-staged run (& path)))]
          (fs.try-remove-file-if-exists (& path))
          (fs.try-remove-dir (& stage))
          ok)])))

(define (finish [run : (&mut Run)] [status : i64]) : i64
  (unless (= status 0) (return status))
  (when
    run.path-error
    (return (error-status "duplicate or out-of-root source path")))
  (unless
    (sources-current? run)
    (return (error-status "lint source changed during analysis")))
  (match (baseline.evaluate
    (&mut run.current)
    (& run.old)
    (& run.config.package)
    run.config.generate
    run.config.strict)
    [(Err message) (error-status (& message))]
    [(Ok result)
      (for [i (iterator.range 0 result.reports.len)]
        (cli.cli-tool-write-report
          (string.copy (& (array-ref result.reports.slots i)))))
      (for [i (iterator.range 0 run.semantic-skipped.len)]
        (cli.cli-tool-write-report
          (cat.str-cat
            "semantic-skipped "
            (string.copy (& (array-ref run.semantic-skipped.slots i)))
            "\n")))
      (cli.cli-tool-write-report
        (cat.str-cat
          "lint baseline: new="
          (string.int->string result.fresh)
          " matched-debt="
          (string.int->string result.matched)
          " stale="
          (string.int->string result.stale)
          " ambiguous-or-unbaselineable="
          (string.int->string result.ambiguous)
          " semantic-skipped="
          (string.int->string run.semantic-skipped.len)
          "\n"))
      (cond
        [result.failed 1]
        [(and run.config.generate (not (publish run result.artifact)))
          (error-status "baseline publication failed or input changed")]
        [else 0])]))

(define (file-storage [address : i64] [path : (& str)] [source : (& str)]) : (__tl_dyn-array
    File)
  (if (= address 0)
    (__tl_make-array File 0)
    (__tl_make-array (file address path source))))

(define (generated? [address : i64]) : bool
  (and
    (!= address 0)
    (unsafe
      (deref (int->ptr (cast address : u64) : (Ptr File))).generated)))

;; The synchronous semantic callback borrows the active file until it returns.
;; Only framed identity bytes allocated in the file arena survive the callback.
(define (record-semantic!
  [address : i64]
  [snapshot : (& facts.CompilerSemanticFacts)]
  [fact : (& facts.CompilerSemanticExpressionFact)]
  [resolutions : (& ids.Map)]
  [candidates : (& hints.Map)]) : unit
  (let
    [ptr
      (unsafe
        (int->ptr (cast address : u64) : (MutPtr File)))]
    [state
      (unsafe
        (ptr-read (ptr-cast ptr : (Ptr File))))]
    (semantic! (&mut state) snapshot fact resolutions candidates)
    (unsafe
      (set! (deref ptr).semantic state.semantic))))

;: Note the sites of every finding of one composed file result. Site
;: witnesses span the whole file, so every site is noted, once, before any
;: identity is chosen.
(define (note-sites! [file : (&mut File)] [items : (& lint_result.LintResult)]) : unit
  (for [i (iterator.range 0 items.len)]
    (note-site! file (& (array-ref items.items i).finding))))

;: For each item of one composed file result whose sites are noted, whether it
;: is recorded debt of the loaded baseline. Rows are consumed in source order
;: per identity, as `evaluate` consumes them; a forbidden finding is never debt.
(define (recorded-flags
  [address : i64]
  [file : (& File)]
  [items : (& lint_result.LintResult)]) : (__tl_dyn-array bool)
  (let
    [state
      (unsafe
        (ptr-read
          (ptr-cast (int->ptr (cast address : u64) : (MutPtr Run)) : (Ptr Run))))]
    [keys (strings.new)]
    [flags (__tl_make-array bool items.len)]
    (for [i (iterator.range 0 items.len)]
      (strings.push-ref!
        (&mut keys)
        (item-key file (& (array-ref items.items i)))))
    (for [i (iterator.range 0 items.len)]
      (let
        [rank
          (lint_result.lint-result-level-rank (& (array-ref items.items i)))]
        [at (item-position (& (array-ref items.items i)))]
        [earlier : i64 0]
        [recorded : i64 0]
        (when
          (and
            (> rank 0)
            (< rank 3)
            (not (string.eq (& (array-ref keys.slots i)) "")))
          (for [j (iterator.range 0 items.len)]
            (when
              (and
                (>
                  (lint_result.lint-result-level-rank
                    (& (array-ref items.items j)))
                  0)
                (string.eq
                  (& (array-ref keys.slots i))
                  (& (array-ref keys.slots j)))
                (or
                  (< (item-position (& (array-ref items.items j))) at)
                  (and
                    (= (item-position (& (array-ref items.items j))) at)
                    (< j i))))
              (+= earlier 1)))
          (for [j (iterator.range 0 state.old.len)]
            (when
              (string.eq
                (& (array-ref keys.slots i))
                (& (array-ref state.old.slots j)))
              (+= recorded 1))))
        (set! (array-ref flags i) (< earlier recorded))))
    flags))

;: The machine `baseline` classification of item `index` given its file
;: result's `flags`, or "" when no baseline is active (`flags` is empty).
(define (classification [flags : (& (__tl_dyn-array bool))] [index : i64]) : String
  (cond
    [(= (array-length (deref flags)) 0) ""]
    [(array-ref (deref flags) index) "recorded"]
    [else "new"]))

;: The findings of one composed file result that are not recorded debt of the
;: loaded baseline.
(define (unrecorded
  [address : i64]
  [file : (&mut File)]
  [items : (& lint_result.LintResult)]) : lint_core.LintFindings
  (note-sites! file items)
  (let
    [flags (recorded-flags address file items)]
    [out (lint_core.lint-findings-empty)]
    (for [i (iterator.range 0 items.len)]
      (unless
        (array-ref flags i)
        (set!
          out
          (lint_core.lint-findings-add
            (lint_core.clone-lint-finding (& (array-ref items.items i).finding))
            out))))
    out))

;: Record every enabled finding of one composed file result, whose sites are
;: noted, in the run census under its canonical baseline identity.
(define (attach!
  [address : i64]
  [file : (&mut File)]
  [items : (& lint_result.LintResult)]) : unit
  (when
    (> items.len baseline.max-rows)
    (let
      [run
        (unsafe
          (int->ptr (cast address : u64) : (MutPtr Run)))]
      (unsafe
        (set! (deref run).current.overflow true)))
    (return unit))
  (for [i (iterator.range 0 items.len)]
    (collect! address file (& (array-ref items.items i)))))