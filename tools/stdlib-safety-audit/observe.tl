;; One checked input per process. Session-local declaration keys are used only
;; while its final body is being observed. Only rendered identities leave it.
(import cost)
(import table)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as builtin)
(import compiler_check_core as check)
(import compiler_cfg_core as cfg_core)
(import compiler_diagnostic as diag)
(import compiler_intern as intern)
(import compiler_load as load)
(import compiler_parse_core as parser)
(import compiler_symbols as symbols)
(import compiler_target_cfg_core as targets)
(import compiler_typecheck_core as tc)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)

(define owner-name : i64
  -1)
(define owner-module : i64
  -1)
(define owner-kind : i64
  0)

;; Unresolved call sites are numbered in check order within their owner, so
;; a site's identity does not depend on the lines of a macro's source file.
(define owner-unresolved : i64
  0)

(define (kind-name) : String
  (cond
    [(= owner-kind 0) "function"]
    [(= owner-kind 1) "extern"]
    [(= owner-kind 2) "macro"]
    [(= owner-kind 3) "value"]
    [(= owner-kind 4) "struct"]
    [(= owner-kind 5) "enum"]
    [(= owner-kind 6) "dispatch"]
    [else (io.panic "invalid kind")]))

(define (field [value : (& value str)]) : String
  (when
    (or
      (string.contains value "\t")
      (string.contains value "\n")
      (string.contains value "\r"))
    (io.panic "proof-ledger: invalid control character in identity"))
  (string.copy value))

(define (name-of [name : i64] [module-id : i64]) : String
  (field (& (tc.macro-decl-name-display name module-id))))

(define (owner) : String
  (cat.str-cat (kind-name) ":" (name-of owner-name owner-module)))

(define (call
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [head : i64]
  [count : i64]) : unit
  (let
    [raw
      (tc.macro-expression-probe-name-id
        ctx
        env
        (tc.tc-expr-var-name-id
          (tc.tc-context-expr-segment-bases ctx)
          (tc.tc-context-expr-get ctx head)))]
    (when
      (>= raw 0)
      (let
        [info (tc.tc-call-builtin-name ctx env raw count)]
        ;; A dotted import can receive a builtin helper signature during
        ;; typechecking while lowering calls the resolved stdlib declaration.
        [imported-helper?
          (and
            (> info.arm 0)
            (!= info.name-id info.lookup-id)
            (tc.tc-stdlib-string-qualified-helper-id?
              (tc.tc-context-structural-session ctx)
              info.lookup-id
              (tc.tc-qualified-name-base-id info.lookup-id)
              ""))]
        ;; Bare string helpers can select a primitive in expression lowering
        ;; or a declaration in direct tail-call lowering. A checked signature
        ;; alone cannot choose between them.
        [bare-helper?
          (and
            (> info.arm 0)
            (= info.name-id info.lookup-id)
            (tc.tc-stdlib-string-exported-helper-base-id? info.name-id))]
        [declared
          (if (or imported-helper? bare-helper?)
            (tc.tc-selected-call-declared-function ctx env raw)
            info.declared)]
        (when
          (and
            (< declared 0)
            (tc.tc-selected-call-constructor? ctx env raw (& info)))
          (return unit))
        (when
          (>= declared 0)
          (let
            [table (tc.tc-context-symbols ctx)]
            (match (symbols.compiler-symbols-decl-at-index table declared)
              [(Ok decl)
                (match decl
                  [(or (DefFn _ name _ _ _ _) (Extern _ name _ _ _))
                    (io.print
                      "{}\t{}\t{}:{}\n"
                      (if bare-helper?
                        "unresolved-call"
                        "call")
                      (owner)
                      (match decl
                        [(Extern _ _ _ _ _) "extern"]
                        [_ "function"])
                      (name-of
                        name
                        (symbols.compiler-symbols-owner-module-id-at-index-or
                          table
                          declared
                          -1)))]
                  [_
                    (io.panic "proof-ledger: invalid resolved call declaration")])]
              [(Err message) (io.panic message)]))
          (unless bare-helper? (return unit)))
        (when
          (and
            (> info.arm 0)
            (not imported-helper?)
            (not
              (and bare-helper? (tc.tc-declared-name-unresolved? ctx env raw))))
          (io.print "operation\t{}\tsurface:{}\n" (owner) (field (& info.name)))
          (return unit))))
    (+= owner-unresolved 1)
    (io.print "unresolved-call\t{}\tunknown#{}\n" (owner) owner-unresolved)))

(define (declaration
  [ctx : tc.TcContext]
  [key : i64]
  [slot : i64]
  [path : String]
  [decl : ast.AstDecl]) : unit
  (set! owner-name -1)
  (set! owner-module (tc.tc-context-module-id ctx))
  (set! owner-unresolved 0)
  (let
    [kind : i64
      (match (ast.ast-decl-unwrapped (& decl))
        [(DefFn _ name _ _ _ _)
          (set! owner-name name)
          0]
        [(Extern _ name _ _ _)
          (set! owner-name name)
          1]
        [(DefMacro _ name _ _ _)
          (set! owner-name name)
          2]
        [(Def _ name _ _)
          (set! owner-name name)
          3]
        [(or (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _))
          (set! owner-name name)
          4]
        [(or (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _))
          (set! owner-name name)
          5]
        [(DefDispatch _ name _)
          (set! owner-name name)
          6]
        [_ (return unit)])]
    (set! owner-kind kind)
    (match (ast.ast-decl-unwrapped (& decl))
      [(Extern _ _ _ meta _)
        (let
          [symbol (ast.ast-extern-metadata-symbol (& (deref meta)))]
          (io.print "extern-link\t{}\t{}\n" (owner) (field (& symbol))))]
      [_ unit])
    (let
      [span
        (match (parser.compiler-parse-decl-origin-span-key-slot key slot)
          [(Some origin) origin]
          [(None)
            (match (parser.compiler-parse-decl-body-span (& decl))
              [(Some origin) origin]
              [(None) (ast.ast-decl-span-fallback)])])]
      (io.print
        "decl\t{}\t{}\t{}\t{}\t{}\t{}"
        (owner)
        (kind-name)
        (field (& path))
        span.start-line
        span.start-col
        (match decl
          [(Unsafe _) "unsafe"]
          [_ "ordinary"]))
      (match (ast.ast-decl-generated-meta (& decl))
        [(Some generator item _ specialization)
          (io.print
            "\t{}\t{}\t{}\n"
            (field (& generator))
            (field (& item))
            (field (& specialization)))]
        [(No) (io.print "\t-\t-\t-\n")]))))

(define (observe!
  [source-route : i64]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [event : tc.TcSemanticEvent]) : unit
  (cost.charge!)
  (match event
    [(Declaration key slot path decl)
      (when
        (and
          (= source-route 1)
          (or
            (load.compiler-load-tli-active?)
            (load.compiler-load-session-state-embedded-stdlib-source-used?
              (& (load.compiler-load-serial-test-session-state)))))
        (io.panic "proof-ledger: coverage requires local stdlib source"))
      (declaration ctx key slot path decl)]
    [(Expression id _ poisoned)
      (when
        (and (>= owner-name 0) (not poisoned))
        (let
          [expr (tc.tc-context-expr-get ctx id)]
          (match (& expr)
            [(Call head args) (call ctx env head args.len)]
            [_
              (let
                ;; Macro reflection uses builder names for some checked AST
                ;; variants. Record the operation selected by the parser.
                [surface
                  (match (& expr)
                    [(Replace _ _) (intern.intern "replace!")]
                    [(Unary (Neg) _) (intern.intern "neg")]
                    [_ (tc.macro-expr-uniform-head-id (& expr))])]
                (when
                  (>= surface 0)
                  (io.print
                    "operation\t{}\tsurface:{}\n"
                    (owner)
                    (field (& (intern.intern-str surface))))))])))]
    [_ unit]))

;; Keep the ordered expansion frames around the normal checked expression
;; facts. An unnamed frame marks a substituted operand. These events describe
;; emitted syntax only. CTFE and native-template body dispatch are separate.
(define trace-input : String
  "")
(define trace-owner? : bool
  false)
(define trace-depth : i64
  0)

(define (expansion-trace!
  [address : i64]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [event : tc.TcSemanticEvent]) : unit
  (match event
    [(Declaration key slot path decl)
      (set! trace-owner? (string.eq (& path) (& trace-input)))
      (when
        trace-owner?
        (declaration ctx key slot path decl)
        (set! trace-owner? (>= owner-name 0)))]
    [(ExpansionEnter path name inner)
      (when
        trace-owner?
        (+= trace-depth 1)
        (let
          [origin
            (if (>= path 0)
              (intern.intern-str path)
              "-")]
          [template
            (if (>= name 0)
              (intern.intern-str name)
              "-")]
          (match (tc.tc-expr-id-maybe-span (tc.tc-context-expr-bases ctx) inner)
            [(Some span)
              (io.print
                "enter\t{}\t{}\t{}\t{}\t{}\t{}\n"
                (owner)
                trace-depth
                (field (& origin))
                (field (& template))
                span.start-line
                span.start-col)]
            [(No)
              (io.print
                "enter\t{}\t{}\t{}\t{}\t-\t-\n"
                (owner)
                trace-depth
                (field (& origin))
                (field (& template)))])))]
    [(ExpansionLeave)
      (when
        trace-owner?
        (when (<= trace-depth 0) (io.panic "proof-ledger: expansion underflow"))
        (io.print "leave\t{}\n" trace-depth)
        (-= trace-depth 1))]
    [(Expression _ _ _)
      (when
        (and trace-owner? (> trace-depth 0))
        (observe! address ctx env event))]
    [_ unit]))

(define (finished [_unused : i64]) : unit
  unit)

(define (coverage-input [path : String]) : check.CompilerSemanticCheckInput
  (let
    [paths (table.lines path)]
    [count (strings.len (& paths))]
    [source : String ""]
    (unless
      (and (> count 0) (<= count 8))
      (io.panic "proof-ledger: coverage batch requires 1 to 8 module paths"))
    (for [i (iterator.range 0 count)]
      (let
        [file (strings.get (& paths) i "")]
        [module-name
          (load.compiler-load-canonical-module-id-from-path (& file))]
        (set!
          source
          (cat.str-cat
            source
            "(import "
            module-name
            " as _coverage-"
            (string.int->string i)
            ")\n"))))
    (check.CompilerSemanticCheckInput.Source "stdlib-coverage.tl" source)))

(define (main) : i64
  (cost.start! 1048576)
  (unless
    (>= (io.arg-count) 3)
    (io.panic
      "usage: observe INPUT TARGET [--expanded-body|--coverage-modules|--eager] [CFG...]"))
  (builtin.compiler-builtin-initialize-for-parse!)
  (let
    [target
      (cond
        [(string.eq (io.arg 2) "linux") targets.CompilerTargetCfg.Linux]
        [(string.eq (io.arg 2) "windows") targets.CompilerTargetCfg.Windows]
        [else (io.panic "unknown target")])]
    [cfgs (targets.compiler-target-cfgs target (cfg_core.compiler-cfg-empty))]
    [roots (strings.new)]
    [i : i64 3]
    [trace? (and (< i (io.arg-count)) (string.eq (io.arg i) "--expanded-body"))]
    [modules?
      (and (< i (io.arg-count)) (string.eq (io.arg i) "--coverage-modules"))]
    [eager?
      (or modules? (and (< i (io.arg-count)) (string.eq (io.arg i) "--eager")))]
    (when trace? (set! trace-input (io.arg 1)) (+= i 1))
    (when
      eager?
      (load.compiler-load-session-state-lazy-import-mode-set-enabled!
        (load.compiler-load-serial-test-session-state)
        false)
      (+= i 1))
    (while (< i (io.arg-count))
      (set! cfgs (cfg_core.compiler-cfg-enable cfgs (io.arg i)))
      (+= i 1))
    (strings.push-ref! (&mut roots) "stdlib")
    (match (check.compiler-check-observed-request
      (check.CompilerObservedCheckRequest
        (if modules?
          (coverage-input (io.arg 1))
          (check.CompilerSemanticCheckInput.File (io.arg 1)))
        roots
        cfgs
        (tc.tc-serial-job-state)
        (check.CompilerCheckObservation
          (cond
            [trace? (tc.tc-semantic-observer-new 0 expansion-trace!)]
            [eager? (tc.tc-semantic-observer-new 1 observe!)]
            [else (tc.tc-semantic-observer-new 0 observe!)])
          false
          0
          finished)))
      [(Ok _ _)
        (unless
          (= trace-depth 0)
          (io.panic "proof-ledger: incomplete expansion frame"))
        (cost.report "observe" (* 1024 1048576))
        0]
      [(Err diagnostics _)
        (let
          [first (diag.compiler-diagnostic-list-first (& (deref diagnostics)))]
          (io.eprint "{}\n" (diag.compiler-diagnostic-render (& first))))
        1])))