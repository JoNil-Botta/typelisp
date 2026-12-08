;; Source-owned package export lifetime checks on both CI hosts.
(import compiler_backend_state as be_state)
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import build_cli_core as build)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_driver_core as driver)
(import compiler_intern as ci)
(import compiler_load as load)
(import compiler_parse_core as parse)
(import compiler_typecheck_core as tc)
(import compiler_tlci_native_producer as producer)
(import package_source_core as source_set)
(import tlci_core as tlci)

(define export-test-identity : String
  "1111111111111111111111111111111111111111")

(define (export-test-manifest) : load.CompilerPkgManifest
  (load.CompilerPkgManifest
    (string.copy "capture")
    (string.copy "0.1.0")
    (CompilerPkgKindLib)
    (string.copy "src/macros.tl")
    (load.compiler-pkg-deps-empty)
    (load.compiler-pkg-link-empty)
    (load.compiler-pkg-settings-empty)
    ""
    ""
    ""
    (load.compiler-pkg-unread-lock)))

(define (export-test-sources [manifest : load.CompilerPkgManifest]) : source_set.PackageSourceSet
  (let
    [sources : strings.Vec (strings.new)]
    (strings.push-ref! (&mut sources) (string.copy "pkg/src/macros.tl"))
    (source_set.PackageSourceSet
      (string.copy "pkg/typelisp.pkg")
      (string.copy "pkg")
      manifest
      sources)))

(define (export-test-paths [decls : (& ast.AstDeclList)]) : ast.AstDeclPathList
  (match (ast.ast-decl-list-step decls)
    [(Nil) (ast.ast-decl-path-list-new)]
    [(Cons _ rest)
      (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
        (string.copy "pkg/src/macros.tl")
        -1
        -1
        (export-test-paths rest))]))

(define (export-test-capture [source : String]) : build.ResultBuildPackageTlciExports
  (export-test-capture-with-mode source (Scalar)))

(define (export-test-capture-with-mode
  [source : String]
  [mode : be_state.CompilerBackendMode]) : build.ResultBuildPackageTlciExports
  (let
    [home : arena.Arena (arena.current)]
    [home-pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [home-interns : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [home-builtins : cbi.CompilerBuiltinIdsState (cbi.state-capture)]
    (with-scratch
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities-in-arena
            1
            1
            (arena.tl_arena_current))]
        [interns : ci.InternCompatState (ci.intern-compat-state-new)]
        [_install : unit
          (begin
            (unsafe
              ;; Restore home-pools before releasing this scratch arena.
              (ast.ast-node-pool-context-install! pools))
            (unsafe
              ;; unsafe: installs global intern state; replaced before this arena ends
              (ci.intern-compat-state-install! interns))
            (tc.compiler-typecheck-reset-intern-owned-state!)
            (unsafe
              ;; unsafe: resets global analysis state; it holds no allocation of this arena
              (driver.compiler-driver-reset-analysis-state!)))]
        [result : build.ResultBuildPackageTlciExports
          (match (unsafe
            ;; unsafe: resets the global origin capture; it keeps no allocation of this arena
            (parse.parse-ast-source (& source)))
            [(Err _) (in-arena home (Err (string.copy "fixture parse failed")))]
            [(Ok program)
              (match program
                [(Program decls-box)
                  (let
                    [decls : ast.AstDeclList (deref decls-box)]
                    [manifest : load.CompilerPkgManifest (export-test-manifest)]
                    [sources : source_set.PackageSourceSet
                      (export-test-sources manifest)]
                    [paths : ast.AstDeclPathList (export-test-paths decls)]
                    [context : producer.TlciNativeSourceContext
                      (producer.tlci-native-source-context-new
                        (ast.ast-node-pool-context-capture-active)
                        (ci.intern-compat-state-capture-active))]
                    (in-arena
                      home
                      (unsafe
                        ;; unsafe: the native report strings are read before this arena ends
                        (build.build-package-tlci-capture-exports
                          (& context)
                          (& sources.manifest)
                          (& (strings.new))
                          mode
                          decls
                          paths
                          (& sources.manifest-dir)
                          (& sources.sources)))))])])]
        [retired-pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [intern-arena : i64 (ci.intern-persistent-arena-handle)]
        (unsafe
          ;; unsafe: resets a global cache; it keeps no allocation of this arena
          (load.compiler-load-session-reset-pools!))
        (unsafe
          ;; unsafe: releases the global token buffers; they keep no allocation of this arena
          (load.compiler-load-transfer-frontend-handoff!))
        (in-arena
          home
          (unsafe
            ;; unsafe: installs global intern state; replaced before this arena ends
            (ci.intern-compat-state-install! home-interns))
          (unsafe
            (ast.ast-node-pool-context-install! home-pools))
          (tc.compiler-typecheck-reset-intern-owned-state!)
          (unsafe
            ;; unsafe: resets global analysis state; it holds no allocation of this arena
            (driver.compiler-driver-reset-analysis-state!))
          (cbi.state-install! (& home-builtins)))
        (ast.ast-node-pool-context-destroy-storage! retired-pools)
        (unsafe
          ;; The opaque interner owns this arena; its active state has been
          ;; restored above. This test intentionally invalidates all of its
          ;; names, which must not be reachable from the retained export DTO.
          ;; lint-allow: raw-arena-op
          (arena.tl_arena_destroy intern-arena))
        result))))

(define (export-test-reuse!) : unit
  (with-scratch
    (let
      [slots : (__tl_dyn-array i64) (__tl_make-array i64 1048576)]
      [index : i64 0]
      (while (< index (array-length slots))
        (set! (array-ref slots index) 7797)
        (+= index 1)))))

(define (export-test-names-copy [names : (& (__tl_dyn-array String))]) : (__tl_dyn-array
    String)
  (let
    [count : i64 (array-length names)]
    [copy : (__tl_dyn-array String) (__tl_make-array String count)]
    [index : i64 0]
    (while (< index count)
      (set! (array-ref copy index) (string.copy (& (array-ref names index))))
      (+= index 1))
    copy))

(define (export-test-emit-ok?
  [metadata : String]
  [names : (__tl_dyn-array String)]
  [source : String]
  [windows-target : bool]) : bool
  (match (producer.embedded-native-emit-package-source
    metadata
    (string.copy (& export-test-identity))
    windows-target
    (tlci.tlci-empty-bytes)
    names
    source)
    [(Err _) false]
    [(Ok bytes) (> (array-length bytes) 0)]))

(test
  package-export-metadata-survives-frontend-retirement
  (let
    [exports : build.ResultBuildPackageTlciExports
      (export-test-capture "(module capture.macros)\n(define answer : i64 42)")]
    (export-test-reuse!)
    (match exports
      [(Err message) (io.panic message)]
      [(Ok metadata names source _)
        (unless
          (and
            (= (array-length names) 0)
            (string.eq source "")
            (string.eq
              metadata
              (tlci.tlci-metadata-emit
                (& (tlci.tlci-make-metadata "v1" "capture" "0.1.0")))))
          (io.panic "retired package metadata changed"))])))

(test
  package-export-native-source-survives-frontend-retirement
  (let
    [exports : build.ResultBuildPackageTlciExports
      (export-test-capture
        "(module capture.macros)\n(defmacro (wrap [value : Expr]) : Expr `(identity ,value))\n(defmacro (unsupported [value : Expr]) : Expr (match value [(comptime.Expr.If c t e) c] [_ value]))")]
    (export-test-reuse!)
    (match exports
      [(Err message) (io.panic message)]
      [(Ok metadata names source _)
        (unless
          (and
            (= (array-length names) 2)
            (string.eq (array-ref names 0) "capture.macros/unsupported")
            (string.eq (array-ref names 1) "capture.macros/wrap")
            (export-test-emit-ok?
              (string.copy (& metadata))
              (export-test-names-copy (& names))
              (string.copy (& source))
              false)
            (export-test-emit-ok? metadata names source true))
          (io.panic "captured native source retained frontend references"))])))

(test
  package-export-callable-metadata-survives-frontend-retirement
  (let
    [exports : build.ResultBuildPackageTlciExports
      (export-test-capture
        "(module capture.macros)\n(define (helper [x : i64] [scale : i64]) (:spmd-callable (specialization (lanes 8) (args varying uniform) (result varying) (index-param 0))) : i64 (+ x scale))")]
    (export-test-reuse!)
    (match exports
      [(Err message) (io.panic message)]
      [(Ok metadata names source _)
        (unless
          (and
            (= (array-length names) 0)
            (string.eq source "")
            (match (tlci.tlci-metadata-parse (& metadata))
              [(Err _) false]
              [(Ok parsed)
                (and
                  (string.eq parsed.version "v2")
                  (= (tlci.tlci-spmd-callables-len parsed.spmd-callables) 1)
                  (let
                    [callable : tlci.TlciSpmdCallable
                      (tlci.tlci-spmd-callables-ref parsed.spmd-callables 0)]
                    (and
                      (string.eq callable.name "capture.macros/helper")
                      (string.eq callable.signature "(-> i64 i64 i64)")
                      (=
                        (tlci.tlci-spmd-specializations-len
                          callable.specializations)
                        1)
                      (let
                        [specialization : tlci.TlciSpmdSpecialization
                          (tlci.tlci-spmd-specializations-ref
                            callable.specializations
                            0)]
                        (and
                          (string.eq specialization.backend "scalar")
                          (= specialization.lanes 1)
                          (string.eq specialization.args "vu")
                          (= specialization.index-param 0))))))]))
          (io.panic "retired callable metadata lost its resolved signature"))])))

(test
  package-export-error-survives-capture-and-frontend-retirement
  (let
    [exports : build.ResultBuildPackageTlciExports
      (export-test-capture-with-mode
        "(module capture.macros)\n(define (helper [x : i64]) (:spmd-callable (specialization (lanes 8) (args varying) (result varying) (index-param 0))) : i64 x)"
        (Avx2))]
    (export-test-reuse!)
    (match exports
      [(Err message)
        (unless
          (string.eq
            message
            "build: :spmd-callable is not supported with --backend-mode avx2")
          (io.panic "retired package export diagnostic changed"))]
      [_ (io.panic "unsupported package export unexpectedly captured")])))