;; A stdlib sysroot archive must define each generated-instance function under
;; the symbol a program hydrates from `stdlib.tli` (#11097). Hydration names
;; every function of a stdlib module after the module's one recorded source
;; path. `x509_trust_windows` adds `sort!` to `stdlib.vector.generated.String`,
;; which an earlier module of its closure created, so the sysroot must lower
;; `sort!` under that module's path, not under `x509_trust_windows`.
(import compiler_cfg_core as cfg_core)
(import compiler_diagnostic as diag)
(import compiler_ir_types as ir)
(import compiler_load as load)
(import compiler_lower as lower)
(import compiler_target_cfg_core as target_cfg)
(import compiler_tli_extract as extract)
(import compiler_tli_hydrate as hydrate)
(import compiler_tli_types as tli)
(import compiler_typecheck_api as api)
(import compiler_typecheck_core as tc)
(import compiler_ast_types as ast)
(import sym_i64_env as sym_env)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as strings)

(define (owner-test-function-defined?
  [program : (& ir.CompilerIrProgram)]
  [symbol : (& str)]) : bool
  (match program
    [(ir.CompilerIrProgram.Program _ fns _ _)
      (for [index (iterator.range 0 fns.len)]
        (match (& (array-ref fns.slots index))
          [(ir.CompilerIrFunction.Function name _ _ _ _ _ _)
            (when
              (string.eq
                (&
                  (hydrate.tli-hydrate-archive-user-symbol
                    (& (ir.compiler-ir-symbol-text name))))
                symbol)
              (return true))]))
      false]))

(define (owner-test-sort-symbol [bundle : (& tli.TliBundle)]) : String
  (let
    [found : String ""]
    (for [index (iterator.range 0 (array-length bundle.modules))]
      (when
        (string.eq
          (& (array-ref bundle.modules index).name)
          "stdlib.vector.generated.String")
        (for [fn-index
          (iterator.range
            0
            (array-length (array-ref bundle.modules index).functions))]
          (when
            (string.eq
              (&
                (array-ref (array-ref bundle.modules index).functions fn-index).name)
              "sort!")
            (set!
              found
              (hydrate.tli-hydrate-archive-fn-symbol-with-mode
                true
                (& (array-ref bundle.modules index).source-path)
                (&
                  (array-ref
                    (array-ref bundle.modules index).functions
                    fn-index))))))))
    (when
      (string.eq (& found) "")
      (io.panic "owner test: no stdlib.vector.generated.String/sort! row"))
    found))

(test
  sysroot-generated-instance-symbol-matches-hydrated-owner
  (api.compiler-typecheck-reset-load-session!)
  (let
    [path : String "stdlib/x509_trust_windows.tl"]
    [cfgs : sym_env.SymI64Env
      (target_cfg.compiler-target-enable-linux-cfgs
        (cfg_core.compiler-cfg-empty))]
    [roots : strings.Vec (strings.new)]
    [stdlib-roots : strings.Vec (strings.new)]
    [sources : (__tl_dyn-array extract.TliSource)
      (__tl_make-array
        (extract.TliSource
          (load.compiler-load-canonical-module-id-from-path (& path))
          (string.copy (& path))
          (extract.tli-extract-sha256 (byte_buf.str-as-bytes ""))))]
    ;; As in the sysroot builder, `stdlib/` sources are the stdlib provider.
    [_stdlib-root : unit
      (begin
        (strings.push-ref! (&mut stdlib-roots) "stdlib")
        (load.compiler-load-session-state-note-configured-stdlib-roots!
          (& load.compiler-load-active-session-state)
          (& stdlib-roots)))]
    [request : api.TypecheckRequest
      (match (load.compiler-load-core-macro-prelude-with-roots-cfg
        (sym_env.sym-i64-empty)
        (& roots)
        cfgs)
        [(Ok prelude prelude-paths _ seen)
          (match (load.compiler-load-stdlib-prelude-file-with-roots-cfg
            (& path)
            seen
            (& roots)
            cfgs)
            [(Ok decls paths _ _)
              (api.typecheck-request-serial
                (ast.AstProgram.Program
                  (box
                    (load.compiler-load-decl-list-append (& prelude) (& decls))))
                (load.compiler-load-decl-path-list-append
                  (& prelude-paths)
                  (& paths))
                roots
                (& (load.compiler-load-dirname (& path)))
                cfgs
                (tc.tc-prefix-default-cache-scope))]
            [(Err failure)
              (io.panic
                (diag.compiler-diagnostic-render (& (__tl-box-place failure))))])]
        [(Err failure)
          (io.panic
            (diag.compiler-diagnostic-render (& (__tl-box-place failure))))])]
    [cfg-digest : (Array u8 32)
      (extract.tli-extract-stdlib-cfg-digest request.cfgs)]
    [records : (__tl_dyn-array extract.TliExtractModule)
      (extract.tli-extract-open-modules (& request) (& sources))]
    [job : tc.TcJobState request.job-state]
    [let-facts : tc.TcCheckedLetBindingFactState
      (tc.tc-job-state-checked-let-binding-facts job)]
    (set! request.retain-global-call-effects true)
    (tc.tc-checked-let-binding-facts-begin! let-facts false)
    (match (extract.tli-typecheck-for-extract-and-lower request)
      [(or (Partial diagnostics _ _ _) (Err diagnostics))
        (io.panic
          (diag.compiler-diagnostic-render
            (&
              (diag.compiler-diagnostic-list-first
                (& (__tl-box-place diagnostics))))))]
      [(Ok _ ctx env typed-paths)
        (tc.tc-checked-let-binding-facts-freeze! let-facts)
        (let
          [checked-paths : ast.AstDeclPathList
            (extract.tli-extract-stdlib-owner-paths ctx (& typed-paths))]
          [all-sources : (__tl_dyn-array extract.TliSource)
            (extract.tli-extract-add-generated-sources
              ctx
              (& checked-paths)
              (& sources))]
          [bundle : tli.TliBundle
            (extract.tli-extract-checked
              ctx
              env
              (& checked-paths)
              (& all-sources)
              (extract.tli-extract-extend-records records (& all-sources))
              (& cfg-digest)
              tli.tli-is-stdlib-bundle
              "test"
              "x86_64-unknown-linux-gnu")]
          [expected : String (owner-test-sort-symbol (& bundle))]
          [lower-state : lower.CompilerLowerState
            (lower.compiler-lower-state-new)]
          [checked-program : ast.AstProgram (tc.tc-context-program ctx)]
          (tc.tc-global-call-effects-finish! job)
          (lower.compiler-lower-state-enable-module-ownership! lower-state true)
          (unsafe
            (ast.ast-node-pool-context-install! (tc.tc-context-pools ctx)))
          (let
            [names : lower.LowerNameEnv
              (match (& checked-program)
                [(ast.AstProgram.Program decls-box)
                  (lower.lower-name-env-from-decls-with-state
                    lower-state
                    (& (deref decls-box))
                    (& checked-paths)
                    ""
                    lower.LowerNameEnv.Nil)])]
            (match (lower.lower-compiler-program-checked-with-names-mode
              lower-state
              ctx
              (tc.tc-env-with-cache env)
              checked-program
              checked-paths
              ""
              names
              (lower.CompilerLowerMode.LinuxScalar))
              [(Err diag-box)
                (io.panic
                  (diag.compiler-diagnostic-render
                    (& (__tl-box-place diag-box))))]
              [(Ok program _ owner)
                (tc.tc-checked-let-binding-facts-finish! let-facts)
                (test.assert-true
                  (owner-test-function-defined? (& program) (& expected))
                  (string.copy (& expected)))
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))])))])))