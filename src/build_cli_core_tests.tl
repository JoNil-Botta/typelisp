(import native_tool_config_core as native_tools)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_assemble_linux_x64 as linux_asm)
(import package_profile_core as pkg_profile)
(import package_policy_core as pkg_policy)

;; build_cli_core_tests.tl - White-box tests for package builds: paths and
;; artifact status, assembly, preflight, the package graph and
;; scheduler, TLCI callables, rollback and commit, and worker arguments.
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(cfg test (import stdlib.fs))
(cfg test (import git_checkout_inventory_core as inventory))
(cfg test (import git_checkout_inventory_tests as inventory_tests))
(cfg test (import git_object_core as git))
(cfg test (import package_cache_core as cache))
(cfg test (import doc_test))
(cfg
  test
  (import (vector.vector doc_test.DocTestExample core) as doc_example_vec))
(cfg test (import (vector.vector doc_test.DocTestError core) as doc_error_vec))
(cfg test (import test_cli_core))
(cfg test (import check_cli_core))
(cfg test (import stdlib.byte_buf))
(import stdlib.io)
(import stdlib.process)
(cfg test (import stdlib.process_runtime))
(import stdlib.string)
(cfg test (import stdlib.str_cat_runtime as str_cat))
(import stdlib.hashmap)
(import stdlib.vector)
(cfg test (import compiler_builtin_ids as cbi))
(import (hashmap.hashmap String i64) as build_string_i64_map)
(import (vector.vector String) as cli_svec)
(import build_run_core)
(import build_run_core_tests as build_run_tests)
(cfg test (import cli_event_core as events))
(cfg test (import compiler_ast_types as ast))
(import compiler_load as load)
(cfg test (import compiler_intern as ci))
(cfg test (import compiler_lower as lower))
(import compiler_diagnostic)
(import package_lock_core)
(import package_dep_core)
(import (vector.vector package_lock_core.PackageLockEntry core) as package_lock_entry_vec)
(cfg test (import compiler_parse_core))
(cfg test (import sym_i64_env))
(cfg test (import tlci_core as tlci))
(cfg test (import compiler_tlci_native_producer))
(import build_cli_core as build)

(cfg
  test
  ;; Serial fixture/tool boundary: freeze the parsed source owners before the
  ;; pure producer call. Production package builds pass their driver owners.
  (define (build-package-test-source-context) : compiler_tlci_native_producer.TlciNativeSourceContext
    (compiler_tlci_native_producer.tlci-native-source-context-new
      (ast.ast-node-pool-context-capture-active)
      (ci.intern-compat-state-capture-active))))

(test
  build-package-profile-opt-level-smoke
  (unless
    (and
      (= (pkg_profile.package-profile-opt-level (& (Release))) 2)
      (= (pkg_profile.package-profile-opt-level (& (Dev))) 0)
      (=
        (pkg_profile.package-profile-opt-level
          (& (pkg_profile.package-default-profile)))
        0))
    (io.panic "build package profile opt-level smoke failed")))

(test
  build-package-path-layout-smoke
  (unless
    (and
      (string.eq
        (build.build-package-output-dir-profile "root/app" "pkg" (Release))
        "root/app/target/release")
      (string.eq
        (build.build-package-asm-path-profile "root/app" "pkg" (Dev))
        "root/app/target/dev/pkg.s")
      (string.eq
        (build.build-package-bin-path-profile
          "root/app"
          "pkg"
          (Release)
          (Windows))
        "root/app/target/release/pkg.exe")
      (string.eq
        (build.build-package-lib-path-profile
          "root/app"
          "pkg"
          (Release)
          (Linux))
        "root/app/target/release/libpkg.a")
      (string.eq
        (build.build-package-tlci-path-profile "root/app" "pkg" (Dev))
        "root/app/target/dev/pkg.tlci")
      (string.eq
        (build.build-package-host-tlci-artifact-path
          (build.build-package-artifact-paths
            "root/app"
            "pkg"
            (CompilerPkgKindBin)
            (Dev)
            (Windows)))
        ""))
    (io.panic "build package path layout smoke failed")))

(cfg
  test
  (define (build-package-artifact-status-smoke-ok?) : bool
    (and
      (not (build.build-package-artifact-state-dirty? (& (Clean))))
      (build.build-package-artifact-state-dirty? (& (Missing)))
      (build.build-package-artifact-state-dirty? (& (Stale "metadata changed")))
      (string.eq
        (build.build-package-artifact-state-render (Stale "metadata changed"))
        "metadata changed"))))

(cfg
  test
  (test
    build-package-artifact-status-smoke
    (unless
      (build-package-artifact-status-smoke-ok?)
      (io.panic "build package artifact status smoke failed"))))

(test
  build-package-final-assembly-invalid-fixups
  (let
    [fixtures
      (array
        ".text\n.rva target\n"
        ".text\n.long missing_a-missing_b\n"
        ".text\n.p2align -1\n")]
    (for [text (& fixtures)]
      (match (linux_asm.assemble-linux-x64 text)
        [(Err _) unit]
        [(Ok _) (io.panic "invalid package assembly was serialized")]))))

(cfg
  test
  (test
    build-package-runtime-source-identity
    (let
      [first
        (build.build-package-runtime-compilation-transcript
          (CompilerPkgKindBin)
          Linux
          (Dev)
          Avx2
          2
          true
          "producer"
          "source 1:a\n")]
      [second
        (build.build-package-runtime-compilation-transcript
          (CompilerPkgKindBin)
          Linux
          (Dev)
          Avx2
          2
          true
          "producer"
          "source 1:b\n")]
      (unless
        (and
          (string.contains (& first) "source 1:a\n")
          (string.contains (& second) "source 1:b\n")
          (not (string.eq (& first) (& second))))
        (io.panic
          "package source identity did not distinguish the runtime inputs")))))

(cfg
  test
  (test
    build-package-runtime-assembly-identity
    (let
      [elf
        (build.build-package-runtime-compilation-transcript
          (CompilerPkgKindBin)
          Linux
          (Dev)
          Scalar
          0
          false
          "producer"
          "")]
      [coff
        (build.build-package-runtime-compilation-transcript
          (CompilerPkgKindLib)
          Windows
          (Release)
          Avx512
          2
          true
          "producer"
          "")]
      (unless
        (and
          (string.contains (& elf) "assembler 21:typelisp-linux-x86_64\n")
          (string.contains (& coff) "assembler 23:typelisp-windows-x86_64\n"))
        (io.panic "package runtime inputs lost the assembler identity")))))

(cfg
  test
  (test
    build-package-runtime-compilation-identity-table
    (for [index (iterator.range 0 64)]
      (let
        [windows? : bool (= (% index 2) 1)]
        [lib? : bool (= (% (/ index 2) 2) 1)]
        [debug? : bool (= (% (/ index 4) 2) 1)]
        [mode-index : i64 (% (/ index 8) 4)]
        [release? : bool (= (% (/ index 32) 2) 1)]
        [mode : be_state.CompilerBackendMode
          (cond
            [(= mode-index 0) Scalar]
            [(= mode-index 1) Sse2]
            [(= mode-index 2) Avx2]
            [else Avx512])]
        [transcript
          (build.build-package-runtime-compilation-transcript
            (if lib?
              (CompilerPkgKindLib)
              (CompilerPkgKindBin))
            (if windows?
              Windows
              Linux)
            (if release?
              (Release)
              (Dev))
            mode
            2
            debug?
            "producer"
            "")]
        (unless
          (and
            (string.contains
              (& transcript)
              (if windows?
                "target 14:windows-x86_64"
                "target 12:linux-x86_64"))
            (string.contains
              (& transcript)
              (if lib?
                "kind 3:lib"
                "kind 3:bin"))
            (string.contains
              (& transcript)
              (if debug?
                "debug 4:true"
                "debug 5:false"))
            (string.contains
              (& transcript)
              (if release?
                "profile 7:release"
                "profile 3:dev"))
            (string.contains
              (& transcript)
              (cond
                [(= mode-index 0) "backend 6:scalar"]
                [(= mode-index 1) "backend 4:sse2"]
                [(= mode-index 2) "backend 4:avx2"]
                [else "backend 6:avx512"])))
          (io.panic "package runtime inputs lost compilation settings"))))))

(define (build-package-graph-node-tlci-path
  [node : build.BuildPackageGraphNode]
  [profile : pkg_profile.PackageProfile]) : String
  (let
    [manifest-path : String node.manifest-path]
    [manifest : load.CompilerPkgManifest node.manifest]
    [manifest-dir : String (load.compiler-load-dirname manifest-path)]
    (build.build-package-tlci-path-profile manifest-dir manifest.name profile)))

(define (build-package-graph-tlci-paths
  [nodes : (& build.BuildPackageGraphNodeVec)]
  [profile : pkg_profile.PackageProfile]) : process.ProcessStringList
  (let
    [count : i64 (build.build-package-graph-node-vec-len nodes)]
    [paths : process.ProcessStringList (process.args-empty)]
    (for [index (iterator.range 0 count)]
      (set!
        paths
        (process.args-append
          paths
          (process.args-single
            (build-package-graph-node-tlci-path
              (build.build-package-graph-node-vec-at nodes index)
              profile)))))
    paths))

(define (build-package-graph-test-manifest [name : String]) : load.CompilerPkgManifest
  (load.CompilerPkgManifest
    name
    "0.1.0"
    (CompilerPkgKindLib)
    "src/lib.tl"
    (load.compiler-pkg-deps-empty)
    (load.compiler-pkg-link-empty)
    (load.compiler-pkg-settings-empty)
    ""
    ""
    ""
    (load.compiler-pkg-unread-lock)))

(define (build-package-graph-test-manifest-with-deps
  [name : String]
  [deps : load.CompilerPkgDepList]) : load.CompilerPkgManifest
  (load.CompilerPkgManifest
    name
    "0.1.0"
    (CompilerPkgKindLib)
    "src/lib.tl"
    (load.compiler-pkg-deps-from-list deps)
    (load.compiler-pkg-link-empty)
    (load.compiler-pkg-settings-empty)
    ""
    ""
    ""
    (load.compiler-pkg-unread-lock)))

(define (build-package-graph-test-node [manifest-path : String] [name : String]) : build.BuildPackageGraphNode
  (build.BuildPackageGraphNode
    manifest-path
    (build-package-graph-test-manifest name)
    (Local)
    true))

(define (build-package-graph-test-link-arg-target
  [node : build.BuildPackageGraphNode]
  [target : be_state.CompilerBackendTarget]) : process.ProcessStringList
  (process.args-single
    (build.build-package-runtime-artifact-path
      (&
        (build.build-package-graph-node-artifact-paths
          (& node)
          (Release)
          target)))))

(define (build-package-graph-test-link-arg
  [node : (& node build.BuildPackageGraphNode)]) : process.ProcessStringList
  (let
    [node : build.BuildPackageGraphNode
      (owned_view.compiler-owned-reference-shared-view node)]
    (build-package-graph-test-link-arg-target node (Linux))))

;; The dependency archives of `nodes`' link inputs for `target`.
(define (build-package-graph-test-archives
  [nodes : (& build.BuildPackageGraphNodeVec)]
  [target : be_state.CompilerBackendTarget]) : process.ProcessStringList
  (match (build.build-package-graph-link-inputs
    false
    true
    nodes
    (Release)
    target)
    [(Ok inputs) (build_run_core.source-tool-link-inputs-archives inputs)]
    [(Err _) (process.args-single "error")]))

(define (build-package-graph-test-tlci-arg
  [node : (& node build.BuildPackageGraphNode)]) : process.ProcessStringList
  (let
    [node : build.BuildPackageGraphNode
      (owned_view.compiler-owned-reference-shared-view node)]
    (process.args-single (build-package-graph-node-tlci-path node (Release)))))

(cfg
  test
  (define (build-package-graph-artifact-paths-smoke-ok?) : bool
    (let
      [bin-manifest : load.CompilerPkgManifest
        (load.CompilerPkgManifest
          "app"
          "0.1.0"
          (CompilerPkgKindBin)
          "src/main.tl"
          (load.compiler-pkg-deps-empty)
          (load.compiler-pkg-link-empty)
          (load.compiler-pkg-settings-empty)
          ""
          ""
          ""
          (load.compiler-pkg-unread-lock))]
      [bin-node : build.BuildPackageGraphNode
        (build.BuildPackageGraphNode
          "root/app/typelisp.pkg"
          bin-manifest
          (Local)
          true)]
      [dep-node : build.BuildPackageGraphNode
        (build-package-graph-test-node "root/dep/typelisp.pkg" "dep")]
      [bin-artifacts : build.BuildPackageArtifactPaths
        (build.build-package-graph-node-artifact-paths
          (& bin-node)
          (Dev)
          (Windows))]
      [dep-artifacts : build.BuildPackageArtifactPaths
        (build.build-package-graph-node-artifact-paths
          (& dep-node)
          (Release)
          (Linux))]
      (and
        (string.eq
          (build.build-package-runtime-artifact-path (& bin-artifacts))
          "root/app/target/dev/app.exe")
        (string.eq
          (build.build-package-host-tlci-artifact-path bin-artifacts)
          "")
        (string.eq
          (build.build-package-runtime-artifact-path (& dep-artifacts))
          "root/dep/target/release/libdep.a")
        (string.eq
          (build.build-package-host-tlci-artifact-path dep-artifacts)
          "root/dep/target/release/dep.tlci")))))

(test
  build-package-graph-vector-smoke
  (unless
    (and
      (let
        [first : build.BuildPackageGraphNode
          (build-package-graph-test-node "root/first/typelisp.pkg" "first")]
        [second : build.BuildPackageGraphNode
          (build-package-graph-test-node "root/second/typelisp.pkg" "second")]
        [third : build.BuildPackageGraphNode
          (build-package-graph-test-node "root/third/typelisp.pkg" "third")]
        [nodes : build.BuildPackageGraphNodeVec
          (build.build-package-graph-node-vec-push
            (build.build-package-graph-node-vec-push
              (build.build-package-graph-node-vec-push
                (build.build-package-graph-node-vec-with-capacity 1)
                (& first))
              (& second))
            (& third))]
        [libs : process.ProcessStringList
          (build-package-graph-test-archives (& nodes) (Linux))]
        [windows-libs : process.ProcessStringList
          (build-package-graph-test-archives (& nodes) (Windows))]
        [tlcis : process.ProcessStringList
          (build-package-graph-tlci-paths (& nodes) (Release))]
        [catalog-deps : load.CompilerPkgDepList
          (build.build-package-graph-catalog-deps
            (& nodes)
            "root"
            (load.compiler-pkg-dep-list-empty))]
        [direct-catalog-deps : load.CompilerPkgDepList
          (load.compiler-pkg-dep-list-push
            (&
              (load.compiler-pkg-dep-list-push
                (& (load.compiler-pkg-dep-list-empty))
                (load.CompilerPkgDep
                  "first-a"
                  "first"
                  (package_dep_core.package-dep-activation-default))))
            (load.CompilerPkgDep
              "first-b"
              "first/."
              (package_dep_core.package-dep-activation-default)))]
        [merged-catalog-deps : load.CompilerPkgDepList
          (build.build-package-graph-catalog-deps
            (& nodes)
            "root"
            direct-catalog-deps)]
        [expected : process.ProcessStringList
          (process.args-append
            (process.args-append
              (build-package-graph-test-link-arg third)
              (build-package-graph-test-link-arg second))
            (build-package-graph-test-link-arg first))]
        [expected-tlcis : process.ProcessStringList
          (process.args-append
            (process.args-append
              (build-package-graph-test-tlci-arg first)
              (build-package-graph-test-tlci-arg second))
            (build-package-graph-test-tlci-arg third))]
        [expected-windows : process.ProcessStringList
          (process.args-append
            (process.args-append
              (build-package-graph-test-link-arg-target third (Windows))
              (build-package-graph-test-link-arg-target second (Windows)))
            (build-package-graph-test-link-arg-target first (Windows)))]
        (and
          (= (build.build-package-graph-node-vec-len nodes) 3)
          (string.eq
            (__tl-project-field
              (build.build-package-graph-node-vec-at nodes 0)
              manifest-path)
            "root/first/typelisp.pkg")
          (build_run_tests.source-tool-string-list-eq? libs expected)
          (build_run_tests.source-tool-string-list-eq?
            windows-libs
            expected-windows)
          (build_run_tests.source-tool-string-list-eq? tlcis expected-tlcis)
          (= (load.compiler-pkg-dep-list-count catalog-deps) 3)
          (string.eq
            (load.compiler-pkg-dep-list-at catalog-deps 0).alias
            "first")
          (load.compiler-load-absolute-path?
            (load.compiler-pkg-dep-list-at catalog-deps 0).path)
          (= (load.compiler-pkg-dep-list-count merged-catalog-deps) 4)
          (string.eq
            (load.compiler-pkg-dep-list-at merged-catalog-deps 0).alias
            "first-a")
          (string.eq
            (load.compiler-pkg-dep-list-at merged-catalog-deps 1).alias
            "first-b")
          (string.eq
            (load.compiler-pkg-dep-list-at merged-catalog-deps 2).alias
            "second")))
      (let
        [dep : load.CompilerPkgDep
          (load.CompilerPkgDep
            "dep"
            "../dep"
            (package_dep_core.package-dep-activation-default))]
        [deps : load.CompilerPkgDepList
          (load.compiler-pkg-dep-list-push
            (& (load.compiler-pkg-dep-list-empty))
            dep)]
        [node : build.BuildPackageGraphNode
          (build.BuildPackageGraphNode
            "root/app/typelisp.pkg"
            (build-package-graph-test-manifest-with-deps "app" deps)
            (Local)
            true)]
        [nodes : build.BuildPackageGraphNodeVec
          (build.build-package-graph-node-vec-push
            (build.build-package-graph-node-vec-with-capacity 4)
            (& node))]
        [options : cli_option.CliCompileOptions
          (cli_option.cli-compile-options)]
        (set! options.target (target_cfg.CompilerTargetCfg.Linux))
        (set! options.opt-level 0)
        (match (build.build-package-schedule-pass
          (& (native_tools.bindings (& (native_tools.capture ".")) Linux))
          (& nodes)
          (build_string_i64_map.with-capacity 4)
          (& (build_string_i64_map.with-capacity 4))
          (& options)
          false)
          [(Err _) false]
          [(Ok pass)
            (let
              [ok : bool
                (and
                  (build.build-package-graph-worker-list-empty?
                    (& pass.workers))
                  (not
                    (build.build-package-node-scheduled?
                      pass.scheduled
                      "root/app/typelisp.pkg")))]
              (build.cleanup-build-package-schedule-pass pass)
              ok)]))
      (let
        [dep : load.CompilerPkgDep
          (load.CompilerPkgDep
            "runtime"
            "../runtime"
            (package_dep_core.package-dep-activation-default))]
        [deps : load.CompilerPkgDepList
          (load.compiler-pkg-dep-list-push
            (& (load.compiler-pkg-dep-list-empty))
            dep)]
        [resolve-manifest : load.CompilerPkgManifest
          (build-package-graph-test-manifest-with-deps
            "layer"
            (load.clone-compiler-pkg-dep-list (& deps)))]
        [graph-node : build.BuildPackageGraphNode
          (build.BuildPackageGraphNode
            "acquired/layer/typelisp.pkg"
            (build-package-graph-test-manifest-with-deps "layer" deps)
            (Local)
            true)]
        [state : build.BuildPackageGraphState
          (build.BuildPackageGraphState
            (build_string_i64_map.with-capacity 4)
            (build.build-package-graph-node-vec-with-capacity 4))]
        [paths : cli_option.CompilerInvocationPaths
          (cli_option.compiler-invocation-paths)]
        [_locked : String
          (pkg_policy.package-policy-option!
            (&mut paths.package-policy)
            "--locked")]
        (and
          (match (build.build-package-resolve-manifest-deps
            (&mut paths)
            "unreadable/typelisp.pkg"
            (& resolve-manifest)
            (package_dep_core.PackageDepContext.TestContext)
            (target_cfg.CompilerTargetCfg.Linux))
            [(Err (PackageFailure diag))
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-message
                  (& (deref diag)))
                "build: library package `layer` cannot declare normal dependency `runtime`; declare `runtime` directly in the consuming application, remove or combine the library dependency, or use `link` for native libraries")]
            [_ false])
          (match (build.build-package-graph-add-node graph-node state)
            [(Err (PackageFailure diag))
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-message
                  (& (deref diag)))
                "build: acquired manifest at acquired/layer/typelisp.pkg: library package `layer` cannot declare normal dependency `runtime`; declare `runtime` directly in the consuming application, remove or combine the library dependency, or use `link` for native libraries")]
            [_ false]))))
    (io.panic "build package graph vector smoke failed")))

(cfg
  test
  (test
    build-package-graph-artifact-paths-smoke
    (unless
      (build-package-graph-artifact-paths-smoke-ok?)
      (io.panic "build package graph artifact paths smoke failed"))))

(cfg
  test
  (define (build-package-tlci-callable-smoke-ok?) : bool
    (let
      [first-classes : ast.AstSpmdParamClassList
        (ast.ast-spmd-param-class-list-new)]
      [second-classes : ast.AstSpmdParamClassList
        (ast.ast-spmd-param-class-list-new)]
      [specializations : ast.AstSpmdSpecializationList
        (ast.ast-spmd-specialization-list-new)]
      [helper-id : i64 (ci.intern-generated-canonical-name "helper")]
      [x-id : i64 (ci.intern-generated-canonical-name "x")]
      [scale-id : i64 (ci.intern-generated-canonical-name "scale")]
      (ast.ast-spmd-param-class-list-push (&mut first-classes) Varying)
      (ast.ast-spmd-param-class-list-push (&mut first-classes) Uniform)
      (ast.ast-spmd-param-class-list-push (&mut second-classes) Uniform)
      (ast.ast-spmd-param-class-list-push (&mut second-classes) Varying)
      (ast.ast-spmd-specialization-list-push
        (&mut specializations)
        (ast.AstSpmdSpecialization 8 (box first-classes) Varying 0))
      (ast.ast-spmd-specialization-list-push
        (&mut specializations)
        (ast.AstSpmdSpecialization 8 (box second-classes) Varying 1))
      (let
        [callable : tlci.TlciSpmdCallable
          (build.build-package-tlci-callable
            "pkg"
            "pkg"
            helper-id
            (&
              (ast.ast-param-cons
                (& (ast.ast-param-id x-id (I64) false))
                (&
                  (ast.ast-param-cons
                    (& (ast.ast-param-id scale-id (I64) false))
                    (& (ast.ast-param-list-new))))))
            (& (I64))
            specializations
            (Scalar))]
        [ordinary-metadata : tlci.TlciMetadata
          (build.build-package-tlci-metadata
            (& (build-package-graph-test-manifest "pkg"))
            (tlci.tlci-spmd-callables-empty))]
        [emitted : tlci.TlciSpmdSpecializations callable.specializations]
        (and
          (string.eq ordinary-metadata.version "v1")
          (= (tlci.tlci-spmd-callables-len ordinary-metadata.spmd-callables) 0)
          (string.eq callable.name "pkg/helper")
          (string.eq callable.signature "(-> i64 i64 i64)")
          (= (tlci.tlci-spmd-specializations-len emitted) 2)
          (let
            [item : tlci.TlciSpmdSpecialization
              (tlci.tlci-spmd-specializations-ref emitted 0)]
            [next : tlci.TlciSpmdSpecialization
              (tlci.tlci-spmd-specializations-ref emitted 1)]
            (and
              (string.eq item.abi "spmd-call-v1")
              (string.eq item.backend "scalar")
              (= item.lanes 1)
              (string.eq item.args "uv")
              (string.eq item.result "v")
              (= item.index-param 1)
              (string.eq
                item.symbol
                (be_state.compiler-backend-user-symbol-uncached
                  (ci.intern-str
                    (ci.intern-generated-canonical-name
                      (lower.lower-spmd-package-symbol
                        "pkg"
                        "pkg/helper"
                        "(-> i64 i64 i64)"
                        (I64)
                        Scalar
                        1
                        "uv"
                        "v"
                        1)))))
              (string.eq next.args "vu")
              (= next.index-param 0))))))))

(cfg
  test
  (define (build-package-tlci-scalar-collapse-smoke-ok?) : bool
    (let
      [first-classes : ast.AstSpmdParamClassList
        (ast.ast-spmd-param-class-list-new)]
      [second-classes : ast.AstSpmdParamClassList
        (ast.ast-spmd-param-class-list-new)]
      [specializations : ast.AstSpmdSpecializationList
        (ast.ast-spmd-specialization-list-new)]
      [helper-id : i64 (ci.intern-generated-canonical-name "helper")]
      [x-id : i64 (ci.intern-generated-canonical-name "x")]
      (ast.ast-spmd-param-class-list-push (&mut first-classes) Uniform)
      (ast.ast-spmd-param-class-list-push (&mut second-classes) Uniform)
      (ast.ast-spmd-specialization-list-push
        (&mut specializations)
        (ast.AstSpmdSpecialization 8 (box first-classes) Uniform -1))
      (ast.ast-spmd-specialization-list-push
        (&mut specializations)
        (ast.AstSpmdSpecialization 16 (box second-classes) Uniform -1))
      (let
        [callable : tlci.TlciSpmdCallable
          (build.build-package-tlci-callable
            "pkg"
            "pkg"
            helper-id
            (&
              (ast.ast-param-cons
                (& (ast.ast-param-id x-id (I64) false))
                (& (ast.ast-param-list-new))))
            (& (I64))
            specializations
            (Scalar))]
        [emitted : tlci.TlciSpmdSpecializations callable.specializations]
        (and
          (= (tlci.tlci-spmd-specializations-len emitted) 1)
          (let
            [item : tlci.TlciSpmdSpecialization
              (tlci.tlci-spmd-specializations-ref emitted 0)]
            (and
              (= item.lanes 1)
              (string.eq item.args "u")
              (string.eq item.result "u")
              (= item.index-param -1))))))))

(cfg
  test
  (test
    build-package-tlci-callable-smoke
    (unless
      (and
        (build-package-tlci-callable-smoke-ok?)
        (build-package-tlci-scalar-collapse-smoke-ok?))
      (io.panic "build package TLCI callable smoke failed"))))

(cfg
  test
  (define (build-package-tlci-macro-capture-smoke-ok?) : bool
    (let
      [source : String
        "(module z.macros)\n(defmacro (wrap [value : Expr]) : Expr `(identity ,value))\n(module dep.macros)\n(defmacro (foreign [value : Expr]) : Expr `(foreign ,value))\n(module a.macros)\n(defmacro (fold [items : Expr ...]) : bool (comptime.expr-list-fold-if items (comptime.expr-bool true) (comptime.expr-bool false) true))\n"]
      (match (compiler_parse_core.parse-ast-source (& source))
        [(Err _) false]
        [(Ok program)
          (match program
            [(Program decls-box)
              (let
                [decls : ast.AstDeclList (deref decls-box)]
                [paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
                [sources : cli_svec.Vec (cli_svec.new)]
                [_add-source : unit
                  (cli_svec.push-ref! (&mut sources) "pkg/src/macros.tl")]
                [owned-sources : build_string_i64_map.Map
                  (build.build-package-tlci-source-map (& sources))]
                [names : cli_svec.Vec (cli_svec.new)]
                [captures : compiler_tlci_native_producer.TlciNativeMacroCaptures
                  (compiler_tlci_native_producer.tlci-native-macro-captures-new)]
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "pkg/src/macros.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "pkg/src/macros.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "dep/src/lib.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "dep/src/lib.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "pkg/src/macros.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (ast.ast-decl-path-list-push-with-owner-id
                  (&mut paths)
                  "pkg/src/macros.tl"
                  cbi.compiler-builtin-id-fix-empty)
                (build.build-package-tlci-collect-macros-into!
                  (& (build-package-test-source-context))
                  (& decls)
                  paths
                  ""
                  ""
                  "pkg"
                  ""
                  (& (cli_svec.new))
                  owned-sources
                  (&mut names)
                  (&mut captures))
                (let
                  [collector : build.BuildPackageTlciMacroCollector
                    (build.build-package-tlci-finish-macro-collector
                      (&mut names)
                      captures)]
                  [catalog : (__tl_dyn-array String) collector.names]
                  [_source : String
                    (compiler_tlci_native_producer.embedded-native-source
                      (& (build-package-test-source-context))
                      (& catalog)
                      (& collector.captures))]
                  (and
                    (= (array-length catalog) 2)
                    (string.eq (array-ref catalog 0) "a.macros/fold")
                    (string.eq (array-ref catalog 1) "z.macros/wrap")
                    (= collector.captures.len 2)
                    (>=
                      (compiler_tlci_native_producer.tlci-native-macro-capture-slot
                        (& collector.captures)
                        "a.macros/fold")
                      0)
                    (>=
                      (compiler_tlci_native_producer.tlci-native-macro-capture-slot
                        (& collector.captures)
                        "z.macros/wrap")
                      0)
                    (<
                      (compiler_tlci_native_producer.tlci-native-macro-capture-slot
                        (& collector.captures)
                        "dep.macros/foreign")
                      0)
                    (=
                      (array-ref
                        compiler_tlci_native_producer.embedded-stdlib-tlci-native-report-count
                        0)
                      2))))])]))))

(cfg
  test
  (test
    build-package-tlci-macro-capture
    (unless
      (build-package-tlci-macro-capture-smoke-ok?)
      (io.panic "build package tlci macro capture smoke failed"))))

(cfg
  test
  (define (build-package-rollback-test-expect-ok
    [result : io.ResultIoUnit]
    [context : String]) : unit
    (match result
      [(OkIoUnit) unit]
      [(ErrIoUnit error)
        (io.panic (str_cat.str-cat context ": " (io.error-message error)))])))

(cfg
  test
  (define (build-package-rollback-test-temp [label : String]) : String
    (match (fs.try-create-temp-dir (& label))
      [(OkIoString path) path]
      [(ErrIoString error)
        (io.panic
          (str_cat.str-cat
            "build package rollback test temp: "
            (io.error-message error)))])))

(cfg
  test
  (define (build-package-rollback-test-path
    [root : (& root str)]
    [name : String]) : String
    (fs.path-join root (& name))))

(cfg
  test
  (define (build-package-rollback-test-stage [root : (& root str)]) : build.BuildPackageStagePaths
    (let
      [name : String "stage"]
      [dir : String (fs.path-join root (& name))]
      (build-package-rollback-test-expect-ok
        (fs.try-mkdir (& dir))
        "build package rollback test mkdir stage")
      (build.BuildPackageStagePaths
        (owned_view.compiler-owned-shared-view dir)
        (build-package-rollback-test-path dir "a")
        (build-package-rollback-test-path dir "o")
        (build-package-rollback-test-path dir "r")
        (build-package-rollback-test-path dir "f")
        (build-package-rollback-test-path dir "i")
        (build-package-rollback-test-path dir "t")
        (build-package-rollback-test-path dir "l")))))

(cfg
  test
  (define (build-package-rollback-test-write
    [path : (& path str)]
    [text : String]) : unit
    (build-package-rollback-test-expect-ok
      (io.try-write-file path (byte_buf.str-as-bytes (& text)))
      "build package rollback test write")))

(cfg
  test
  (define (build-package-rollback-test-path-exists? [path : (& path str)]) : bool
    (match (io.try-file-exists? path)
      [(OkIoBool exists) exists]
      [(ErrIoBool _) false])))

(cfg
  test
  (define (build-package-rollback-test-restored-at?
    [rollback : (& rollback build.BuildPackageRollbackDisposition)]
    [index : i64]
    [backup-path : (& backup-path str)]
    [final-path : (& final-path str)]) : bool
    (if (>= index rollback.len)
      false
      (match (owned_view.compiler-owned-array-element-shared-view
        rollback.backups
        index)
        [(Restored backup final)
          (and (string.eq backup backup-path) (string.eq final final-path))]
        [_ false]))))

(cfg
  test
  (define (build-package-rollback-test-retained-at?
    [rollback : (& rollback build.BuildPackageRollbackDisposition)]
    [index : i64]
    [backup-path : (& backup-path str)]
    [final-path : (& final-path str)]) : bool
    (if (>= index rollback.len)
      false
      (match (owned_view.compiler-owned-array-element-shared-view
        rollback.backups
        index)
        [(Retained backup final error)
          (and
            (string.eq backup backup-path)
            (string.eq final final-path)
            (> (string.string-length error) 0))]
        [_ false]))))

(cfg
  test
  (define (build-package-rollback-test-clean
    [root : String]
    [stage : build.BuildPackageStagePaths]
    [final-a : String]
    [final-b : String]) : unit
    (build.build-package-clean-stage (& stage))
    (fs.try-remove-file-if-exists (& final-a))
    (fs.try-remove-file-if-exists (& final-b))
    (fs.try-remove-dir-if-exists (& final-a))
    (fs.try-remove-dir-if-exists (& final-b))
    (let
      [stage-dir : String stage.dir]
      (fs.try-remove-dir-if-exists (& stage-dir)))
    (fs.try-remove-dir-if-exists (& root))
    unit))

(cfg
  test
  (define (build-package-rollback-partial-restore-test-ok?) : bool
    (let
      [root : String
        (build-package-rollback-test-temp "typelisp build rollback partial")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage root)]
      [final-a : String (build-package-rollback-test-path root "final-a")]
      [final-b : String (build-package-rollback-test-path root "final-b")]
      [backup-a : String
        (str_cat.str-cat
          (owned_view.compiler-owned-shared-view stage.asm)
          ".previous")]
      [backup-b : String
        (str_cat.str-cat
          (owned_view.compiler-owned-shared-view stage.obj)
          ".previous")]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-add
            (build.build-package-commit-plan-new)
            (& final-a)
            (& stage.asm))
          (& final-b)
          (& stage.obj))]
      (build-package-rollback-test-write backup-a "old-a")
      (build-package-rollback-test-write backup-b "old-b")
      (build-package-rollback-test-expect-ok
        (fs.try-mkdir (& final-b))
        "build package rollback test mkdir restore collision")
      (build.build-package-commit-plan-set-had-old! (&mut plan) 0)
      (build.build-package-commit-plan-set-had-old! (&mut plan) 1)
      (let
        [rollback : build.BuildPackageRollbackDisposition
          (build.build-package-commit-plan-rollback plan 0 2)]
        [diagnostic : String
          (build.build-package-commit-error-message
            "primary commit error"
            (& rollback)
            (& stage.dir))]
        (build.build-package-clean-stage-after-rollback stage (& rollback))
        (build.build-package-clean-stage-after-rollback stage (& rollback))
        (let
          [primary-needle : String "primary commit error"]
          [restore-needle : String
            "rollback failed to restore previous package artifact"]
          [stage-needle : String "retained package artifact recovery stage"]
          [ok : bool
            (and
              (= rollback.len 2)
              (build-package-rollback-test-retained-at?
                rollback
                0
                backup-b
                final-b)
              (build-package-rollback-test-restored-at?
                rollback
                1
                backup-a
                final-a)
              (build.build-package-rollback-recovery-required? (& rollback))
              (build.build-package-file-text-eq? (& final-a) "old-a")
              (build.build-package-file-text-eq? (& backup-b) "old-b")
              (build-package-rollback-test-path-exists? stage.dir)
              (string.eq
                (string.substring
                  (& diagnostic)
                  0
                  (string.string-length primary-needle))
                primary-needle)
              (string.contains (& diagnostic) (& restore-needle))
              (string.contains (& diagnostic) (& stage-needle)))]
          (build-package-rollback-test-clean root stage final-a final-b)
          ok)))))

(cfg
  test
  (define (build-package-rollback-complete-test-ok?) : bool
    (let
      [root : String
        (build-package-rollback-test-temp "typelisp build rollback complete")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage root)]
      [final : String (build-package-rollback-test-path root "final")]
      [unused : String (build-package-rollback-test-path root "unused")]
      [backup : String
        (str_cat.str-cat
          (owned_view.compiler-owned-shared-view stage.asm)
          ".previous")]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-new)
          (& final)
          (& stage.asm))]
      (build-package-rollback-test-write final "new")
      (build-package-rollback-test-write backup "old")
      (build.build-package-commit-plan-set-had-old! (&mut plan) 0)
      (let
        [rollback : build.BuildPackageRollbackDisposition
          (build.build-package-commit-plan-rollback plan 1 1)]
        (build.build-package-clean-stage-after-rollback stage (& rollback))
        (let
          [ok : bool
            (and
              (= rollback.len 1)
              (= (string.string-length rollback.errors) 0)
              (not
                (build.build-package-rollback-recovery-required? (& rollback)))
              (build-package-rollback-test-restored-at? rollback 0 backup final)
              (build.build-package-file-text-eq? (& final) "old")
              (not (build-package-rollback-test-path-exists? backup))
              (not (build-package-rollback-test-path-exists? stage.dir)))]
          (build-package-rollback-test-clean root stage final unused)
          ok)))))

(cfg
  test
  (define (build-package-rollback-remove-failure-test-ok?) : bool
    (let
      [root : String
        (build-package-rollback-test-temp "typelisp build rollback remove")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage root)]
      ;; Empty paths are explicitly invalid on both hosts, so this injects a
      ;; deterministic removal failure without relying on directory unlink
      ;; differences between Linux and Windows.
      [final : String ""]
      [unused : String (build-package-rollback-test-path root "unused")]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-new)
          (& final)
          (& stage.asm))]
      [rollback : build.BuildPackageRollbackDisposition
        (build.build-package-commit-plan-rollback plan 1 0)]
      (build.build-package-clean-stage-after-rollback stage (& rollback))
      (let
        [needle : String "rollback failed to remove installed package artifact"]
        [invalid-needle : String "io: invalid path"]
        [ok : bool
          (and
            (= rollback.len 0)
            (> (string.string-length rollback.errors) 0)
            (string.contains (& rollback.errors) (& needle))
            (string.contains (& rollback.errors) (& invalid-needle))
            (not (build.build-package-rollback-recovery-required? (& rollback)))
            (not (build-package-rollback-test-path-exists? stage.dir)))]
        (build-package-rollback-test-clean root stage final unused)
        ok))))

(cfg
  test
  (define (build-package-commit-preflight-test-ok?) : bool
    (let
      [root : String
        (build-package-rollback-test-temp "typelisp build commit preflight")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage root)]
      [final : String (build-package-rollback-test-path root "final")]
      [unused : String (build-package-rollback-test-path root "unused")]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-new)
          (& final)
          (& stage.asm))]
      (match (build.build-package-commit-plan-run-checked plan fs.try-rename -1)
        [(Ok)
          (build-package-rollback-test-clean root stage final unused)
          false]
        [(Err message rollback)
          (build.build-package-clean-stage-after-rollback stage (& rollback))
          (let
            [needle : String
              "staged package artifact is missing or non-regular"]
            [ok : bool
              (and
                (= rollback.len 0)
                (= (string.string-length rollback.errors) 0)
                (string.contains (& message) (& needle))
                (not (build-package-rollback-test-path-exists? stage.dir)))]
            (build-package-rollback-test-clean root stage final unused)
            ok)]))))

(cfg
  test
  (define (build-package-commit-success-cleanup-test-ok?) : bool
    (let
      [root : String
        (build-package-rollback-test-temp "typelisp build commit success")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage root)]
      [final : String (build-package-rollback-test-path root "final")]
      [unused : String (build-package-rollback-test-path root "unused")]
      [backup : String
        (str_cat.str-cat
          (owned_view.compiler-owned-shared-view stage.asm)
          ".previous")]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-new)
          (& final)
          (& stage.asm))]
      (build-package-rollback-test-write final "old")
      (build-package-rollback-test-write stage.asm "new")
      (match (build.build-package-commit-plan-run-checked plan fs.try-rename -1)
        [(Err _ rollback)
          (build.build-package-clean-stage-after-rollback stage (& rollback))
          (build-package-rollback-test-clean root stage final unused)
          false]
        [(Ok)
          (build.build-package-clean-stage (& stage))
          (let
            [ok : bool
              (and
                (build.build-package-file-text-eq? (& final) "new")
                (not (build-package-rollback-test-path-exists? backup))
                (not (build-package-rollback-test-path-exists? stage.dir)))]
            (build-package-rollback-test-clean root stage final unused)
            ok)]))))

(cfg
  test
  (define (build-package-archive-test-rename-interrupted
    [from : (& str)]
    [to : (& str)]) : io.ResultIoUnit
    (let
      [name : String (fs.basename from)]
      (if (string.eq (& name) "f")
        (let
          [root : String (fs.dirname to)]
          [archive : String (fs.path-join (& root) "libsample.a")]
          [tlci : String (fs.path-join (& root) "sample.tlci")]
          (unless
            (and
              (build.build-package-file-text-eq? (& archive) "replacement")
              (not (build-package-rollback-test-path-exists? (& tlci))))
            (io.panic
              "archive or TLCI retirement did not precede the fingerprint"))
          (ErrIoUnit (IoInterrupted (string.copy to))))
        (fs.try-rename from to)))))

(cfg
  test
  (define (build-package-archive-commit-interrupted-test!) : unit
    (let
      [root : String
        (build-package-rollback-test-temp
          "typelisp archive commit interruption")]
      [stage : build.BuildPackageStagePaths
        (build-package-rollback-test-stage (& root))]
      [archive : String (fs.path-join (& root) "libsample.a")]
      [assembly : String (fs.path-join (& root) "sample.s")]
      [tli : String (fs.path-join (& root) "sample.tli")]
      [tlci : String (fs.path-join (& root) "sample.tlci")]
      [fingerprint : String
        (fs.path-join (& root) "libsample.a.runtime-inputs")]
      [finals : (Array String 5)
        (array
          (string.copy (& assembly))
          (string.copy (& tli))
          (string.copy (& archive))
          (string.copy (& tlci))
          (string.copy (& fingerprint)))]
      [staged : (Array String 5)
        (array
          (string.copy (& stage.asm))
          (string.copy (& stage.tli))
          (string.copy (& stage.artifact))
          (string.copy (& stage.tlci))
          (string.copy (& stage.fingerprint)))]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-new)]
      (for [i (iterator.range 0 5)]
        (let
          [final-path (& (array-ref finals i))]
          [staged-path (& (array-ref staged i))]
          (build-package-rollback-test-write final-path "previous")
          (if (= i 3)
            (set!
              plan
              (build.build-package-commit-plan-add-tlci
                plan
                final-path
                staged-path
                false
                false))
            (begin
              (build-package-rollback-test-write staged-path "replacement")
              (set!
                plan
                (build.build-package-commit-plan-add
                  plan
                  (& final-path)
                  (& staged-path)))))))
      (match (build.build-package-commit-plan-run-checked
        plan
        build-package-archive-test-rename-interrupted
        -1)
        [(Ok) (io.panic "interrupted archive commit succeeded")]
        [(Err message rollback)
          (unless
            (and
              (string.contains (& message) "io: interrupted")
              (= rollback.len 5)
              (string.eq (& rollback.errors) ""))
            (io.panic message))
          (build.build-package-clean-stage-after-rollback
            (& stage)
            (& rollback))])
      (when
        (build-package-rollback-test-path-exists? (& stage.dir))
        (io.panic "archive rollback left a private stage"))
      (for [path (& finals)]
        (unless
          (build.build-package-file-text-eq? (& path) "previous")
          (io.panic "archive rollback did not restore the previous generation"))
        (build-package-rollback-test-expect-ok
          (fs.try-remove-file path)
          "remove restored file"))
      (build-package-rollback-test-expect-ok
        (fs.try-remove-dir (& root))
        "remove archive test directory"))))

(cfg
  test
  (define (build-package-debug-test-rename-interrupted
    [from : (& str)]
    [to : (& str)]) : io.ResultIoUnit
    (if (string.eq (fs.basename from) "r.exe")
      (ErrIoUnit (IoInterrupted (string.copy to)))
      (fs.try-rename from to))))

(cfg
  test
  (test
    build-package-debug-pair-rollback
    (let
      [root : String (build-package-rollback-test-temp "typelisp debug pair")]
      [exe : String (fs.path-join (& root) "sample.exe")]
      [pdb : String (build.build-package-pdb-path (& exe))]
      [stage : build.BuildPackageStagePaths
        (match (build.build-package-stage-paths-with-tli
          (string.copy (& root))
          ""
          ""
          (& exe)
          ""
          ""
          "")
          [(Ok paths) paths]
          [(Err message) (io.panic message)])]
      [staged-pdb : String
        (build.build-package-staged-pdb-path (& stage.artifact))]
      [plan : build.BuildPackageCommitPlan
        (build.build-package-commit-plan-add
          (build.build-package-commit-plan-add
            (build.build-package-commit-plan-new)
            (& pdb)
            (& staged-pdb))
          (& exe)
          (& stage.artifact))]
      (build-package-rollback-test-write (& exe) "old image")
      (build-package-rollback-test-write (& pdb) "old symbols")
      (build-package-rollback-test-write (& stage.artifact) "new image")
      (build-package-rollback-test-write (& staged-pdb) "new symbols")
      (match (build.build-package-commit-plan-run-checked
        plan
        build-package-debug-test-rename-interrupted
        -1)
        [(Ok) (io.panic "interrupted debug pair commit succeeded")]
        [(Err message rollback)
          (unless
            (and
              (string.contains (& message) "io: interrupted")
              (= rollback.len 2)
              (string.eq (& rollback.errors) ""))
            (io.panic message))
          (build.build-package-clean-stage-after-rollback
            (& stage)
            (& rollback))])
      (unless
        (and
          (build.build-package-file-text-eq? (& exe) "old image")
          (build.build-package-file-text-eq? (& pdb) "old symbols")
          (not (build-package-rollback-test-path-exists? (& stage.dir))))
        (io.panic "debug pair rollback did not restore the previous generation"))
      (build-package-rollback-test-clean root stage exe pdb))))

(cfg
  test
  (test
    build-package-commit-rollback-recovery
    (unless
      (build-package-rollback-partial-restore-test-ok?)
      (io.panic "build package rollback partial restore test failed"))
    (unless
      (build-package-rollback-complete-test-ok?)
      (io.panic "build package rollback complete test failed"))
    (unless
      (build-package-rollback-remove-failure-test-ok?)
      (io.panic "build package rollback removal failure test failed"))
    (unless
      (build-package-commit-preflight-test-ok?)
      (io.panic "build package commit preflight test failed"))
    (unless
      (build-package-commit-success-cleanup-test-ok?)
      (io.panic "build package commit success cleanup test failed"))
    (build-package-archive-commit-interrupted-test!)))

(test
  build-package-worker-resolved-deps-args-smoke
  (unless
    (let
      [remote : load.CompilerPkgDep
        (load.CompilerPkgDep
          "remote"
          "target/typelisp/git-deps/remote"
          (package_dep_core.package-dep-activation-default))]
      [local : load.CompilerPkgDep
        (load.CompilerPkgDep
          "local"
          "../local"
          (package_dep_core.package-dep-activation-default))]
      [deps : load.CompilerPkgDepList
        (load.compiler-pkg-dep-list-push
          (&
            (load.compiler-pkg-dep-list-push
              (& (load.compiler-pkg-dep-list-empty))
              remote))
          local)]
      [actual : process.ProcessStringList
        (build_run_core.source-tool-worker-append-resolved-deps
          (process.args-empty)
          (& deps)
          0)]
      [expected0 : process.ProcessStringList
        (build_run_core.source-tool-args-append
          (process.args-empty)
          "--resolved-dep")]
      [expected1 : process.ProcessStringList
        (build_run_core.source-tool-args-append expected0 "remote")]
      [expected2 : process.ProcessStringList
        (build_run_core.source-tool-args-append
          (build_run_core.source-tool-args-append
            (build_run_core.source-tool-args-append
              expected1
              "target/typelisp/git-deps/remote")
            "normal")
          "all")]
      [expected3 : process.ProcessStringList
        (build_run_core.source-tool-args-append expected2 "--resolved-dep")]
      [expected4 : process.ProcessStringList
        (build_run_core.source-tool-args-append expected3 "local")]
      [expected : process.ProcessStringList
        (build_run_core.source-tool-args-append
          (build_run_core.source-tool-args-append
            (build_run_core.source-tool-args-append expected4 "../local")
            "normal")
          "all")]
      (build_run_tests.source-tool-string-list-eq? actual expected))
    (io.panic "build package worker resolved deps args smoke failed")))

(cfg
  test
  (define (build-package-schedule-test-child-slot-state [slot : i64]) : i64
    ;; The registry retains an exited child until it is reaped. Inspect its
    ;; slot in this single-threaded test so a fast child cannot mask a leak.
    (unsafe
      (process_runtime.process-runtime-child-registry-ref
        process_runtime.process-runtime-child-registry-states
        slot))))

(cfg
  test
  (test
    build-package-worker-start-error-drains-started-child
    (build-package-rollback-test-expect-ok
      (fs.try-mkdir-if-missing "target")
      "create target directory")
    (build-package-rollback-test-expect-ok
      (fs.try-mkdir-if-missing "target/exp")
      "create experiment directory")
    (let
      [root : String
        (match (fs.try-create-temp-dir-in "target/exp" "package-worker-start")
          [(OkIoString path) path]
          [(ErrIoString error) (io.panic (io.error-message error))])]
      [artifact : String (fs.path-join (& root) "worker.done")]
      [command : process.ProcessCommand
        (cfg
          windows
          (process.command
            "C:\\Windows\\System32\\cmd.exe"
            (process.args-cons
              "/D"
              (process.args-cons
                "/C"
                (process.args-single "echo finished>worker.done"))))
          (process.command
            "/bin/sh"
            (process.args-cons
              "-c"
              (process.args-single "printf finished > worker.done"))))]
      [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
      [nodes : build.BuildPackageGraphNodeVec
        (build.build-package-graph-node-vec-push
          (build.build-package-graph-node-vec-with-capacity 1)
          (& (build-package-graph-test-node "second/typelisp.pkg" "second")))]
      ;; Reject worker two before spawning, independently of the host tools.
      (set! options.paths.executable "")
      (match (process.start
        (process.command-with-cwd command (string.copy (& root))))
        [(ErrProcessChild error) (io.panic (process.error-message error))]
        [(OkProcessChild child)
          (let
            [slot : i64
              (%
                (deref child.authority)
                process_runtime.process-runtime-child-registry-capacity)]
            [worker : build.BuildPackageGraphWorker
              (build.BuildPackageGraphWorker
                (build-package-graph-test-node "first/typelisp.pkg" "first")
                (build.BuildPackageArtifactPaths
                  (string.copy (& artifact))
                  ""
                  "")
                child)]
            (unless
              (= (build-package-schedule-test-child-slot-state slot) 1)
              (io.panic "package scheduler test expected an issued child"))
            (match (build.build-package-schedule-pass-with
              (& (native_tools.empty-bindings))
              (& nodes)
              (build_string_i64_map.new)
              (& (build_string_i64_map.new))
              (& options)
              (More worker (box (Empty)))
              0
              1
              1
              false)
              [(Ok _)
                (io.panic "package scheduler accepted the invalid worker")]
              [(Err failure)
                (let
                  [message : String
                    (build.build-package-render-failure failure)]
                  (unless
                    (string.eq
                      message
                      "build: failed to start package dependency `second`: process: executable path is empty")
                    (io.panic message)))])
            (unless
              (= (build-package-schedule-test-child-slot-state slot) 0)
              (io.panic "package scheduler returned with an unreaped worker"))
            (match (io.try-read-file (& artifact))
              [(ErrIoBytes _)
                (io.panic
                  "package scheduler returned before the worker wrote its artifact")]
              [(OkIoBytes data)
                (unless
                  (string.eq
                    (string.trim
                      (&
                        (byte_buf.bytes-to-string (byte_buf.as-bytes (& data)))))
                    "finished")
                  (io.panic "package worker artifact was incomplete"))])
            (build-package-rollback-test-expect-ok
              (fs.try-remove-file (& artifact))
              "remove worker artifact")
            (build-package-rollback-test-expect-ok
              (fs.try-remove-dir (& root))
              "remove worker directory"))]))))

;; A `(link ...)` scope with at most one value per field ("" omits it).
(cfg
  test
  (define (build-package-graph-test-link-set
    [library : String]
    [search-path : String]
    [arg : String]) : load.CompilerPkgLinkSet
    (let
      [libraries : fs.FsStringVector (fs.string-vector-new)]
      [search-paths : fs.FsStringVector (fs.string-vector-new)]
      [args : fs.FsStringVector (fs.string-vector-new)]
      (if (> (string.string-length library) 0)
        (fs.string-vector-push! (&mut libraries) library)
        unit)
      (if (> (string.string-length search-path) 0)
        (fs.string-vector-push! (&mut search-paths) search-path)
        unit)
      (if (> (string.string-length arg) 0)
        (fs.string-vector-push! (&mut args) arg)
        unit)
      (load.CompilerPkgLinkSet libraries search-paths args))))

(cfg
  test
  (define (build-package-graph-test-link-node
    [manifest-path : String]
    [name : String]
    [link : load.CompilerPkgLink]
    [provenance : build.BuildPackageSourceProvenance]) : build.BuildPackageGraphNode
    (build.BuildPackageGraphNode
      manifest-path
      (load.CompilerPkgManifest
        name
        "0.1.0"
        (CompilerPkgKindLib)
        "src/lib.tl"
        (load.compiler-pkg-deps-empty)
        link
        (load.compiler-pkg-settings-empty)
        ""
        ""
        ""
        (load.compiler-pkg-unread-lock))
      provenance
      true)))

;; wa and wb each export `m` for every target, their own vendored library and
;; search path, and one raw argument.
(cfg
  test
  (define (build-package-graph-test-wrapper
    [dir : String]
    [name : String]
    [linux-library : String]
    [windows-library : String]) : build.BuildPackageGraphNode
    (build-package-graph-test-link-node
      (str_cat.str-cat dir "/typelisp.pkg")
      name
      (load.CompilerPkgLink
        (build-package-graph-test-link-set "m" "vendor" "-Wl,--as-needed")
        (build-package-graph-test-link-set linux-library "" "")
        (build-package-graph-test-link-set windows-library "" ""))
      (Local))))

(cfg
  test
  (define (build-package-graph-test-link-inputs
    [nodes : build.BuildPackageGraphNodeVec]
    [target : be_state.CompilerBackendTarget]) : build_run_core.SourceToolLinkInputs
    (match (build.build-package-graph-link-inputs
      false
      true
      (& nodes)
      (Release)
      target)
      [(Ok inputs) inputs]
      [(Err _)
        (build_run_core.source-tool-link-inputs-add-lib
          (build_run_core.source-tool-link-inputs-empty)
          "error")])))

(cfg
  test
  (define (build-package-graph-test-link-error
    [node : build.BuildPackageGraphNode]) : String
    (match (build.build-package-graph-link-inputs
      false
      true
      (&
        (build.build-package-graph-node-vec-push
          (build.build-package-graph-node-vec-with-capacity 1)
          (& node)))
      (Release)
      (Linux))
      [(Ok _) ""]
      [(Err failure) (build.build-package-render-failure failure)])))

(cfg
  test
  (define (build-package-graph-test-fetched-wrapper
    [linux-search-path : String]) : build.BuildPackageGraphNode
    (build-package-graph-test-link-node
      (str_cat.str-cat (fs.current-dir) "/typelisp.pkg")
      "fetched"
      (load.CompilerPkgLink
        (build-package-graph-test-link-set "" "" "")
        (build-package-graph-test-link-set "" linux-search-path "")
        (build-package-graph-test-link-set "" "" ""))
      (Fetched "fetched" (fs.current-dir) (events.CacheRemote "" false)))))

;; A direct dependency's `(link ...)` section reaches the binary's link (#6982):
;; archives, then libraries and search paths merged once across wrappers, raw
;; arguments kept per wrapper, the target's scope only, relative search paths
;; anchored at the declaring manifest, and every declaration's origin.
(test
  build-package-graph-link-propagation
  (let
    [nodes : build.BuildPackageGraphNodeVec
      (build.build-package-graph-node-vec-push
        (build.build-package-graph-node-vec-push
          (build.build-package-graph-node-vec-with-capacity 2)
          (& (build-package-graph-test-wrapper "root/wa" "wa" "a1" "a1win")))
        (& (build-package-graph-test-wrapper "root/wb" "wb" "b1" "")))]
    [linux : build_run_core.SourceToolLinkInputs
      (build-package-graph-test-link-inputs
        (owned_view.compiler-owned-shared-view nodes)
        (Linux))]
    [windows : build_run_core.SourceToolLinkInputs
      (build-package-graph-test-link-inputs
        (owned_view.compiler-owned-shared-view nodes)
        (Windows))]
    [origins : build_run_core.SourceToolLinkOrigins
      (build_run_core.source-tool-link-inputs-origins (& linux))]
    [expected-libs : process.ProcessStringList
      (process.args-cons
        "m"
        (process.args-cons "b1" (process.args-single "a1")))]
    (unless
      (and
        (build_run_tests.source-tool-string-list-eq?
          (build_run_core.source-tool-link-inputs-libs (& linux))
          expected-libs)
        (build_run_tests.source-tool-string-list-eq?
          (build_run_core.source-tool-link-inputs-search-dirs (& linux))
          (process.args-cons
            "root/wb/vendor"
            (process.args-single "root/wa/vendor")))
        (build_run_tests.source-tool-string-list-eq?
          (build_run_core.source-tool-link-inputs-raw-args (& linux))
          (process.args-cons
            "-Wl,--as-needed"
            (process.args-single "-Wl,--as-needed")))
        (build_run_tests.source-tool-string-list-eq?
          (build_run_core.source-tool-link-inputs-archives (& linux))
          (process.args-cons
            "root/wb/target/release/libwb.a"
            (process.args-single "root/wa/target/release/libwa.a")))
        (build_run_tests.source-tool-string-list-eq?
          (build_run_core.source-tool-link-inputs-libs (& windows))
          (process.args-cons "m" (process.args-single "a1win")))
        (= (process.args-count origins.kinds) 10)
        (string.eq (process.args-ref origins.kinds 0) "archive")
        (string.eq
          (process.args-ref origins.declared-by 0)
          "package `wb` (root/wb/typelisp.pkg)")
        (string.eq (process.args-ref origins.values 4) "b1")
        (string.eq
          (process.args-ref origins.declared-by 4)
          "package `wb` (root/wb/typelisp.pkg) field `linux-libraries`")
        (string.eq (process.args-ref origins.values 2) "root/wb/vendor"))
      (io.panic "build: dependency link propagation smoke failed"))))

(cfg
  test
  (define (build-package-source-membership-test?
    [fixture : (& str)]
    [empty-blob : (& str)]) : bool
    (let
      [paths (cli_option.compiler-invocation-paths)]
      [root (fs.path-join (& paths.cwd) "source-fixture")]
      [id (inventory_tests.git-inventory-test-from-hex empty-blob)]
      [records
        (match (inventory.git-inventory-decode
          (& (inventory_tests.git-inventory-test-from-hex fixture)))
          [(Ok value) value]
          [(Err _) (return false)])]
      (cache.package-source-inputs-add!
        (&mut paths.fetched-sources)
        (& root)
        "unit"
        (& records))
      (let
        [state (load.compiler-load-session-state-new-with-paths true (& paths))]
        (and
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture/dir/plain")
            [(Tracked blob)
              (string.eq (& blob) (& (array-ref records.entries 1).object-id))]
            [_ false])
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture/run")
            [(Tracked blob)
              (string.eq (& blob) (& (array-ref records.entries 2).object-id))]
            [_ false])
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture/dir")
            [(Untracked) true]
            [_ false])
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture/Dir/plain")
            [(Untracked) true]
            [_ false])
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture/target/example.tl")
            [(Untracked) true]
            [_ false])
          (match (load.compiler-load-fetched-source
            (& state.invocation-paths)
            "source-fixture-other/src/lib.tl")
            [(OutsideCheckout) true]
            [_ false])
          (match (load.compiler-load-check-source-blob (& id) "unit" "")
            [(OkIoString _) true]
            [_ false])
          (match (load.compiler-load-check-source-blob (& id) "unit" "abc")
            [(ErrIoString _) true]
            [_ false]))))))

(test
  build-package-graph-fetched-source-membership
  (unless
    (and
      (build-package-source-membership-test?
        (& inventory_tests.git-inventory-sha1-mixed)
        "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")
      (build-package-source-membership-test?
        (& inventory_tests.git-inventory-sha256-mixed)
        "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813"))
    (io.panic "fetched source membership mismatch")))

(test
  build-package-graph-authenticated-manifest
  (let
    [path "tests/spmd/package_callable/typelisp.pkg"]
    [id
      (inventory_tests.git-inventory-test-from-hex
        "5e9cfd53094a18bbaac268a12c8389a1a1e6c262")]
    (match (build.build-package-read-fetched-manifest (& path) (& id) "library")
      [(Ok manifest)
        (unless
          (and
            (string.eq (& manifest.name) "spmd_fixture")
            (cache.package-source-blob-matches? (& id) (& manifest.source-text)))
          (io.panic "graph did not retain the admitted manifest"))]
      [(Err _) (io.panic "committed fixture manifest was not admitted")])))

(cfg
  test
  (define (build-package-load-include-snapshot
    [importer : (& str)]
    [form : (& str)]) : load.ResultCompilerLoadWithPaths
    (load.compiler-load-source-with-paths
      importer
      form
      (sym_i64_env.sym-i64-empty))))

(cfg
  test
  (define (build-package-source-snapshot-check
    [path : (& str)]
    [importer : (& str)]
    [history-importer : (& str)]
    [dictionary : (& str)]) : i64
    (let
      [include-form
        "(define earlier : i64 1)\n  (include-str contents \"nested/../lib.tl\")\n"]
      [lzss-form "  (include-str-lzss contents \"lib.tl\")\n"]
      [admitted
        (match (load.compiler-load-try-read-optional-file-text path)
          [(OkIoString text) text]
          [(ErrIoString _) (return 1)])]
      (unless
        (and
          (match (doc_test.doc-test-discover-package-file path)
            [(Readable found) found]
            [(Unreadable) false])
          (match (doc_test.doc-test-extract-package-file-text
            (string.copy path))
            [(Extraction examples errors)
              (and
                (= (doc_example_vec.len (& examples)) 1)
                (= (doc_error_vec.len (& errors)) 0))]))
        (return 2))
      (match (build-package-load-include-snapshot importer (& include-form))
        [(Ok _ _ _ _) unit]
        [(Err _) (return 4)])
      (unless
        (match (test_cli_core.tltest-discover-inline-tests path)
          [(Readable found) found]
          [(Unreadable) false])
        (return 6))
      (unless
        (match (build-package-load-include-snapshot importer (& lzss-form))
          [(Ok _ _ _ _) true]
          [(Err _) false])
        (return 8))
      (unless
        (match (build-package-load-include-snapshot
          history-importer
          (& lzss-form))
          [(Ok _ _ _ _) false]
          [(Err boxed)
            (let
              [diag (& (__tl-box-place boxed))]
              (and
                (string.eq
                  (compiler_diagnostic.compiler-diagnostic-code-or-empty diag)
                  "E0302")
                (string.eq
                  (compiler_diagnostic.compiler-diagnostic-path diag)
                  history-importer)
                (= (compiler_diagnostic.compiler-diagnostic-col diag) 3)
                (string.contains (& diag.message) dictionary)))])
        (return 10))
      (io.write-file (string.copy dictionary) (byte_buf.str-as-bytes "abc"))
      (unless
        (match (build-package-load-include-snapshot
          history-importer
          (& lzss-form))
          [(Ok _ _ _ _) true]
          [(Err _) false])
        (return 7))
      (io.write-file
        (string.copy path)
        (byte_buf.str-as-bytes "(define (answer) : i64 43)\n"))
      (unless
        (and
          (match (test_cli_core.tltest-discover-inline-tests path)
            [(Unreadable) true]
            [_ false])
          (match (doc_test.doc-test-discover-package-file path)
            [(Unreadable) true]
            [_ false])
          (match (doc_test.doc-test-extract-package-file-text
            (string.copy path))
            [(Extraction examples errors)
              (and
                (= (doc_example_vec.len (& examples)) 0)
                (= (doc_error_vec.len (& errors)) 1))])
          (match (doc_test.doc-test-extract-source admitted)
            [(Extraction examples errors)
              (and
                (= (doc_example_vec.len (& examples)) 1)
                (= (doc_error_vec.len (& errors)) 0))]))
        (return 3))
      (match (build-package-load-include-snapshot importer (& include-form))
        [(Err boxed)
          (let
            [diag (& (__tl-box-place boxed))]
            (if (and
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-code-or-empty diag)
                "E0302")
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-path diag)
                importer)
              (= (compiler_diagnostic.compiler-diagnostic-line diag) 2)
              (= (compiler_diagnostic.compiler-diagnostic-col diag) 3)
              (string.eq
                (& diag.message)
                (str_cat.str-cat
                  "compiler-load: cannot read include-str nested/../lib.tl from "
                  (string.copy importer)
                  " (resolved "
                  (string.copy path)
                  ")")))
              0
              5))]
        [_ 5]))))

(test
  check-package-inline-discovery-lost-source
  (let
    [first "target/exp/check-inline-discovery/first.tl"]
    [later "target/exp/check-inline-discovery/later.tl"]
    [sources (cli_svec.new)]
    (load.compiler-load-test-mkdir "target/exp")
    (load.compiler-load-test-mkdir "target/exp/check-inline-discovery")
    (io.write-file
      (string.copy (& first))
      (byte_buf.str-as-bytes "(test first unit)"))
    (io.write-file
      (string.copy (& later))
      (byte_buf.str-as-bytes "(define value : i64 42)"))
    (cli_svec.push-ref! (&mut sources) first)
    (cli_svec.push-ref! (&mut sources) (string.copy (& later)))
    (match (check_cli_core.selfhost-check-package-inline-sources (& sources))
      [(Readable files)
        (unless
          (= (cli_svec.len (& files)) 1)
          (io.panic "expected one test source"))]
      [(Unreadable _) (io.panic "both sources must start readable")])
    (match (fs.try-remove-file (& later))
      [(OkIoUnit) unit]
      [(ErrIoUnit _) (io.panic "failed to remove the later source")])
    (match (check_cli_core.selfhost-check-package-inline-sources (& sources))
      [(Readable _) (io.panic "discovery skipped an unreadable source")]
      [(Unreadable boxed)
        (let
          [diag (& (__tl-box-place boxed))]
          (unless
            (and
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-path diag)
                (& later))
              (string.eq
                (compiler_diagnostic.compiler-diagnostic-code-or-empty diag)
                "E0301"))
            (io.panic "expected the later source's read diagnostic")))])))

(test
  build-package-source-snapshot
  (let
    [paths (cli_option.compiler-invocation-paths)]
    [relative-root "target/exp/c91-6973-doctest-snapshot"]
    [root (fs.path-join (& paths.cwd) relative-root)]
    [path (fs.path-normalize (& (fs.path-join (& root) "lib.tl")))]
    [importer
      (fs.path-normalize (& (fs.path-join (& root) "include-entry.tl")))]
    [history-importer
      (fs.path-normalize (& (fs.path-join (& root) "with-history.tl")))]
    [dictionary
      (fs.path-normalize (& (fs.path-join (& root) "with-history.tlsd")))]
    [source
      ";# ```typelisp\n;# (define (main) : i64 42)\n;# ```\n(define (answer) : i64 42)\n(test snapshot-probe unit)\n"]
    [records
      (inventory.GitCheckoutInventory
        (git.GitObjectFormat.Sha1)
        ""
        ""
        (__tl_make-array
          (inventory.GitInventoryEntry
            (Regular)
            "lib.tl"
            (inventory_tests.git-inventory-test-from-hex
              "a520ca9bc74aca3ec850f7128f27ca3e449a362a")
            (string.string-length (& source)))
          (inventory.GitInventoryEntry
            (Regular)
            "with-history.tlsd"
            (inventory_tests.git-inventory-test-from-hex
              "f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f")
            3)))]
    (load.compiler-load-test-mkdir "target")
    (load.compiler-load-test-mkdir "target/exp")
    (load.compiler-load-test-mkdir relative-root)
    (match (fs.try-remove-file-if-exists (& dictionary))
      [(OkIoUnit) unit]
      [(ErrIoUnit _) (io.panic "could not clear the history fixture")])
    (io.write-file (string.copy (& path)) (byte_buf.str-as-bytes (& source)))
    (cache.package-source-inputs-add!
      (&mut paths.fetched-sources)
      (& root)
      "unit"
      (& records))
    (match (load.compiler-command-session-finish
      (load.compiler-command-session-enter (& paths))
      (build-package-source-snapshot-check
        (& path)
        (& importer)
        (& history-importer)
        (& dictionary)))
      [0 unit]
      [4 (io.panic "include could not load the admitted bytes")]
      [5 (io.panic "changed include lost its importer diagnostic")]
      [6 (io.panic "inline preflight did not find the admitted test marker")]
      [8 (io.panic "an untracked optional history should be empty")]
      [10 (io.panic "missing tracked history lost its include diagnostic")]
      [7 (io.panic "admitted history was not read")]
      [_
        (io.panic
          "fetched doctest discovery or extraction lost its source snapshot")])))

(cfg
  test
  (define (build-package-worker-proof-scale [count : i64]) : unit
    (let
      [paths (cli_option.compiler-invocation-paths)]
      [roots : cli_svec.Vec (cli_svec.new)]
      [graph-roots : cli_svec.Vec (cli_svec.new)]
      [total : i64 0]
      [records
        (match (inventory.git-inventory-decode
          (&
            (inventory_tests.git-inventory-test-from-hex
              (& inventory_tests.git-inventory-sha1-mixed))))
          [(Ok value) value]
          [(Err message) (io.panic message)])]
      (set!
        paths.cwd
        (fs.path-normalize
          (& (fs.path-join (& paths.cwd) "target/exp/c91-6973-worker-proofs"))))
      (for [i (iterator.range 0 count)]
        (let
          [root (fs.path-join (& paths.cwd) (& (string.int->string i)))]
          (cache.package-source-inputs-add!
            (&mut paths.fetched-sources)
            (& root)
            (& (string.int->string i))
            (& records))))
      (for [i (iterator.range 0 count)]
        (let
          [digest (string.int->string i)]
          [root (fs.path-join (& paths.cwd) (& digest))]
          [canonical-root
            (string.concat3-borrowed (& paths.cwd) "/" (& digest))]
          [manifest (fs.path-join (& root) "typelisp.pkg")]
          [args
            (build.build-package-worker-append-proofs
              (process.args-empty)
              (& paths)
              (& manifest)
              true
              (& roots)
              (& graph-roots))]
          (unless
            (and
              (= (process.args-count (& args)) 3)
              (string.eq
                (process.args-ref (& args) 0)
                "--worker-source-inventory")
              (string.eq (process.args-ref (& args) 1) canonical-root)
              (string.eq (process.args-ref (& args) 2) digest))
            (io.panic
              "independent worker did not carry its own proof exactly once"))
          (+= total (/ (process.args-count (& args)) 3))))
      (unless
        (= total count)
        (io.panic
          "independent worker proof count did not scale with the leaf count"))
      (cli_svec.push-ref! (&mut roots) "0/stdlib")
      (cli_svec.push-ref! (&mut graph-roots) "0/stdlib")
      (let
        [args
          (build.build-package-worker-append-proofs
            (process.args-empty)
            (& paths)
            "1/typelisp.pkg"
            true
            (& roots)
            (& graph-roots))]
        (unless
          (and
            (= (process.args-count (& args)) 6)
            (string.eq (process.args-ref (& args) 2) "0")
            (string.eq (process.args-ref (& args) 5) "1"))
          (io.panic "worker proof selection lost another admitted source root")))
      (let
        [args
          (build.build-package-worker-append-proofs
            (process.args-empty)
            (& paths)
            "1/typelisp.pkg"
            false
            (& roots)
            (& graph-roots))]
        (unless
          (= (process.args-count (& args)) (* count 3))
          (io.panic "graph worker did not carry the full admitted graph")))
      (let
        [checkout (fs.path-join (& paths.cwd) "0")]
        [other-manifest (fs.path-join (& paths.cwd) "1/typelisp.pkg")]
        [implicit (fs.path-join (& checkout) "stdlib")]
        [local (fs.path-join (& paths.cwd) "local-stdlib")]
        [empty : cli_svec.Vec (cli_svec.new)]
        [local-roots : cli_svec.Vec (cli_svec.new)]
        (load.compiler-load-test-mkdir "target")
        (load.compiler-load-test-mkdir "target/exp")
        (load.compiler-load-test-mkdir (& paths.cwd))
        (load.compiler-load-test-mkdir (& checkout))
        (load.compiler-load-test-mkdir (& implicit))
        (load.compiler-load-test-mkdir (& local))
        (set! paths.cwd checkout)
        (let
          [args
            (build.build-package-worker-append-proofs
              (process.args-empty)
              (& paths)
              (& other-manifest)
              true
              (& empty)
              (& empty))]
          (unless
            (and
              (= (process.args-count (& args)) 6)
              (string.eq (process.args-ref (& args) 2) "0")
              (string.eq (process.args-ref (& args) 5) "1"))
            (io.panic
              "worker did not select the implicit admitted stdlib proof")))
        (cli_svec.push-ref! (&mut local-roots) "../local-stdlib")
        (let
          [args
            (build.build-package-worker-append-proofs
              (process.args-empty)
              (& paths)
              (& other-manifest)
              true
              (& empty)
              (& local-roots))]
          (unless
            (= (process.args-count (& args)) (* count 3))
            (io.panic "local stdlib scope did not retain the admitted graph")))))))

(test
  build-package-worker-source-proofs
  (build-package-worker-proof-scale 4)
  (build-package-worker-proof-scale 8)
  (build-package-worker-proof-scale 16))

(test
  build-package-graph-fetched-library-names
  (unless
    (and
      (build.build-package-native-library-name? "X11")
      (build.build-package-native-library-name? "kernel32")
      (build.build-package-native-library-name? "vendor_2-1.0")
      (build.build-package-native-library-name? "stdc++")
      (not (build.build-package-native-library-name? ""))
      (not (build.build-package-native-library-name? "vendor/sample"))
      (not (build.build-package-native-library-name? "vendor\\sample"))
      (not (build.build-package-native-library-name? ":sample"))
      (not (build.build-package-native-library-name? "-sample"))
      (not (build.build-package-native-library-name? "@sample")))
    (io.panic "fetched structured libraries require plain names")))

;; Fetched search paths must name committed checkout directories.
(test
  build-package-graph-link-fetched-confinement
  (let
    [escaping : String
      (build-package-graph-test-link-error
        (build-package-graph-test-fetched-wrapper "../outside"))]
    [missing : String
      (build-package-graph-test-link-error
        (build-package-graph-test-fetched-wrapper "no-such-vendor-dir"))]
    [absolute : String
      (build-package-graph-test-link-error
        (build-package-graph-test-fetched-wrapper "/usr/lib"))]
    [derived : String
      (build-package-graph-test-link-error
        (build-package-graph-test-fetched-wrapper "target/dev"))]
    (unless
      (and
        (string.contains
          (& escaping)
          "field `linux-search-paths` path `../outside` is not confined to locked checkout")
        (string.contains
          (& missing)
          "path `no-such-vendor-dir` is not confined")
        (string.contains (& absolute) "path `/usr/lib` is not confined")
        (string.contains
          (& derived)
          "path `target/dev` is outside the committed checkout inventory"))
      (io.panic "build: fetched dependency link confinement smoke failed"))))

;; Fetched dependencies may not pass raw linker arguments in any scope; local
;; ones still may (#11198).
(cfg
  test
  (define (build-package-graph-test-args-error
    [scope : i64]
    [provenance : build.BuildPackageSourceProvenance]) : String
    (build-package-graph-test-link-error
      (build-package-graph-test-link-node
        (str_cat.str-cat (fs.current-dir) "/typelisp.pkg")
        "fetched"
        (load.CompilerPkgLink
          (build-package-graph-test-link-set
            ""
            ""
            (if (= scope 0)
              "-o"
              ""))
          (build-package-graph-test-link-set
            ""
            ""
            (if (= scope 1)
              "-o"
              ""))
          (build-package-graph-test-link-set
            ""
            ""
            (if (= scope 2)
              "-o"
              "")))
        provenance))))

(test
  build-package-graph-link-fetched-args-rejected
  (let
    [all : String
      (build-package-graph-test-args-error
        0
        (Fetched "fetched" (fs.current-dir) (events.CacheRemote "" false)))]
    [linux : String
      (build-package-graph-test-args-error
        1
        (Fetched "fetched" (fs.current-dir) (events.CacheRemote "" false)))]
    [windows : String
      (build-package-graph-test-args-error
        2
        (Fetched "fetched" (fs.current-dir) (events.CacheRemote "" false)))]
    [local : String (build-package-graph-test-args-error 0 (Local))]
    [policy : String
      "; only the root package and local path dependencies may pass raw linker arguments"]
    (unless
      (and
        (string.contains (& all) "error[E0404]:")
        (string.contains
          (& all)
          (&
            (str_cat.str-cat
              "build: fetched dependency `fetched` declares raw linker arguments in `(link (args ...))`"
              (string.copy (& policy)))))
        (string.contains
          (& linux)
          "declares raw linker arguments in `(link (linux-args ...))`")
        (string.contains
          (& windows)
          "declares raw linker arguments in `(link (windows-args ...))`")
        (string.eq (& local) ""))
      (io.panic "build: fetched dependency raw link args were not rejected"))))

(test
  package-native-environment-fingerprint-is-private
  (let
    [absent : process.ProcessEnvList (process.env-empty)]
    [empty : process.ProcessEnvList
      (process.env-cons "LIBRARY_PATH" "" (process.env-empty))]
    [literal : process.ProcessEnvList
      (process.env-cons "LIBRARY_PATH" "<unset>" (process.env-empty))]
    [absent-digest : String (build.build-package-environment-digest (& absent))]
    [empty-digest : String (build.build-package-environment-digest (& empty))]
    [literal-digest : String
      (build.build-package-environment-digest (& literal))]
    (unless
      (and
        (= (string.string-length (& literal-digest)) 64)
        (not (string.eq (& absent-digest) (& empty-digest)))
        (not (string.eq (& literal-digest) (& absent-digest)))
        (not (string.eq (& literal-digest) (& empty-digest))))
      (io.panic
        "missing, empty and literal native inputs require distinct digests"))))

(cfg
  test
  (define (build-package-dep-contexts-parse [kind : (& str)] [deps : (& str)]) : load.ResultCompilerPkgManifestDiagnostic
    (load.compiler-load-parse-manifest-diagnostic
      ""
      (&
        (str_cat.str-cat
          "(package (name \"app\") (version \"0.1.0\") (kind \""
          (string.copy kind)
          "\") (dependencies "
          (string.copy deps)
          "))")))))

(cfg
  test
  (define (build-package-dep-contexts-error [kind : (& str)] [deps : (& str)]) : String
    (match (build-package-dep-contexts-parse kind deps)
      [(Ok _) ""]
      [(Err diag)
        (compiler_diagnostic.compiler-diagnostic-message (& (deref diag)))])))

(cfg
  test
  (define (build-package-dep-contexts-aliases
    [deps : (& load.CompilerPkgDeps)]
    [context : package_dep_core.PackageDepContext]
    [target : target_cfg.CompilerTargetCfg]) : String
    (let
      [view : load.CompilerPkgDeps
        (build_run_core.source-tool-package-deps-view deps context target)]
      [out : String ""]
      (for [index
        (iterator.range 0 (load.compiler-pkg-dep-list-count (& view.ordered)))]
        (let
          [dep : load.CompilerPkgDep
            (load.compiler-pkg-dep-list-at (& view.ordered) index)]
          (set! out (str_cat.str-cat out (string.copy (& dep.alias)) ";"))))
      out)))

(test
  build-package-dependency-activation-selects-views
  (match (build-package-dep-contexts-parse
    "bin"
    "(core \"../core\") (kit \"../kit\" (context test)) (lio \"../lio\" (targets linux-x86_64)) (wt \"../wt\" (targets windows-x86_64) (context test))")
    [(Err _) (io.panic "dependency activation manifest failed to parse")]
    [(Ok manifest)
      (unless
        (and
          (string.eq
            (build-package-dep-contexts-aliases
              (& manifest.deps)
              (package_dep_core.PackageDepContext.NormalContext)
              (target_cfg.CompilerTargetCfg.Linux))
            "core;lio;")
          (string.eq
            (build-package-dep-contexts-aliases
              (& manifest.deps)
              (package_dep_core.PackageDepContext.TestContext)
              (target_cfg.CompilerTargetCfg.Linux))
            "core;kit;lio;")
          (string.eq
            (build-package-dep-contexts-aliases
              (& manifest.deps)
              (package_dep_core.PackageDepContext.NormalContext)
              (target_cfg.CompilerTargetCfg.Windows))
            "core;")
          (string.eq
            (build-package-dep-contexts-aliases
              (& manifest.deps)
              (package_dep_core.PackageDepContext.TestContext)
              (target_cfg.CompilerTargetCfg.Windows))
            "core;kit;wt;"))
        (io.panic "dependency activation views differ"))]))

(test
  build-package-dependency-activation-rejects-noncanonical
  (unless
    (and
      (string.eq
        (build-package-dep-contexts-error
          "staticlib"
          "(kit \"../kit\" (context test))")
        "")
      (string.eq
        (build-package-dep-contexts-error "staticlib" "(core \"../core\")")
        "library package `app` cannot declare normal dependency `core`; declare `core` directly in the consuming application, remove or combine the library dependency, or use `link` for native libraries")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (context normal))")
        "manifest dependency `kit` spells the default `(context normal)`; omit the qualifier")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (context dev))")
        "manifest dependency `kit` has unknown context `dev`; the only qualifier context is `test`")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (context test) (context test))")
        "manifest dependency `kit` repeats qualifier `context`")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (targets linux-x86_64) (targets linux-x86_64))")
        "manifest dependency `kit` repeats qualifier `targets`")
      (string.eq
        (build-package-dep-contexts-error "bin" "(kit \"../kit\" (targets))")
        "manifest dependency `kit` qualifier `targets` must name at least one target")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (targets linux-x86_64 windows-x86_64))")
        "manifest dependency `kit` lists every target; omit `targets` to select all targets")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (targets linux-x86_64 linux-x86_64))")
        "manifest dependency `kit` repeats target `linux-x86_64`")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (targets macos))")
        "manifest dependency `kit` has unknown target `macos`; expected linux-x86_64 or windows-x86_64")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (profile dev))")
        "manifest dependency `kit` has unknown qualifier `profile`; expected `(context test)` or `(targets ...)`")
      (string.eq
        (build-package-dep-contexts-error "bin" "(kit \"../kit\" \"../other\")")
        "manifest dependency `kit` qualifiers after the source must be `(context test)` or `(targets ...)`")
      (string.eq
        (build-package-dep-contexts-error
          "bin"
          "(kit \"../kit\" (context test)) (kit \"../kit2\" (targets linux-x86_64))")
        "duplicate dependency alias `kit`"))
    (io.panic "dependency activation diagnostics differ")))

(test
  build-package-dependency-source-and-handoff-round-trip
  (unless
    (and
      (match (package_dep_core.package-dep-source-from-location
        "https://github.com/owner/kit.git#rev=0123")
        [(Ok (PackageDepGit git))
          (and
            (string.eq git.remote "https://github.com/owner/kit.git")
            (string.eq git.pin-kind "rev")
            (string.eq git.pin-value "0123"))]
        [_ false])
      (match (package_dep_core.package-dep-source-from-location "../kit")
        [(Ok (PackageDepPath path)) (string.eq path "../kit")]
        [_ false])
      (match (package_dep_core.package-dep-activation-from-names
        "test"
        "windows-x86_64")
        [(Ok activation)
          (and
            activation.test-only
            (string.eq
              (package_dep_core.package-dep-targets-name (& activation.targets))
              "windows-x86_64"))]
        [(Err _) false])
      (match (package_dep_core.package-dep-activation-from-names "dev" "all")
        [(Ok _) false]
        [(Err _) true]))
    (io.panic "dependency source or handoff round trip failed")))

(cfg
  test
  (define (build-package-locked-preflight-deps) : load.CompilerPkgDepList
    (load.compiler-pkg-dep-list-push
      (&
        (load.compiler-pkg-dep-list-push
          (&
            (load.compiler-pkg-dep-list-push
              (& (load.compiler-pkg-dep-list-empty))
              (load.CompilerPkgDep
                "core"
                "https://github.com/o/core.git#rev=1111111111111111111111111111111111111111"
                (package_dep_core.package-dep-activation-default))))
          (load.CompilerPkgDep
            "kit"
            "https://github.com/o/kit.git#tag=v1"
            (package_dep_core.PackageDepActivation
              true
              (package_dep_core.PackageDepTargets.AllTargets)))))
      (load.CompilerPkgDep
        "winx"
        "https://github.com/o/winx.git#branch=main"
        (package_dep_core.PackageDepActivation
          true
          (package_dep_core.PackageDepTargets.WindowsTarget))))))

(cfg
  test
  (define (build-package-locked-preflight-message [rows : String]) : String
    (match (package_lock_core.package-lock-parse
      (&
        (str_cat.str-cat
          "(typelisp-lock (version \"v2\") (dependencies "
          rows
          "))")))
      [(Err message) message]
      [(Ok lock)
        ;; The manifest directory does not exist: the check never touches it.
        (match (build.build-package-locked-preflight
          "missing/preflight-root"
          (&
            (build.BuildPackageLockState
              "missing/preflight-root/typelisp.lock"
              lock.entries
              true
              (package_lock_core.PackageEditSnapshot
                (package_lock_core.PackageLockSnapshot "" "" true)
                (package_lock_core.PackageLockSnapshot "" "" true))))
          (& (build-package-locked-preflight-deps)))
          [(Ok _) "ok"]
          [(Err (PackageFailure diag))
            (compiler_diagnostic.compiler-diagnostic-message (& (deref diag)))]
          [(Err _) "unexpected failure kind"])])))

(cfg
  test
  (define (build-package-locked-preflight-row
    [alias : String]
    [pin : String]
    [activation : String]
    [commit : String]) : String
    (str_cat.str-cat
      "(dependency (alias \""
      (string.copy (& alias))
      "\") (url \"https://github.com/o/"
      alias
      ".git\") (pin "
      pin
      ") "
      activation
      " (commit \""
      commit
      "\")) ")))

(cfg
  test
  (define (build-package-locked-preflight-rows [winx : String] [extra : String]) : String
    (str_cat.str-cat
      (build-package-locked-preflight-row
        "core"
        "(rev \"1111111111111111111111111111111111111111\")"
        "(context normal) (targets all)"
        "1111111111111111111111111111111111111111")
      (build-package-locked-preflight-row
        "kit"
        "(tag \"v1\")"
        "(context test) (targets all)"
        "2222222222222222222222222222222222222222")
      winx
      extra)))

(cfg
  test
  (test
    build-package-locked-preflight-full-contract
    (let
      [winx : String
        (build-package-locked-preflight-row
          "winx"
          "(branch \"main\")"
          "(context test) (targets windows-x86_64)"
          "3333333333333333333333333333333333333333")]
      (unless
        (and
          (string.eq
            (build-package-locked-preflight-message
              (build-package-locked-preflight-rows (string.copy (& winx)) ""))
            "ok")
          ;; An inactive declaration (test-only, Windows-only) still needs its row.
          (string.eq
            (build-package-locked-preflight-message
              (build-package-locked-preflight-rows "" ""))
            "build: --locked requires typelisp.lock entry for remote dependency `winx`; run with --update-lock to refresh typelisp.lock")
          (string.eq
            (build-package-locked-preflight-message
              (build-package-locked-preflight-rows
                (build-package-locked-preflight-row
                  "winx"
                  "(branch \"main\")"
                  "(context normal) (targets windows-x86_64)"
                  "3333333333333333333333333333333333333333")
                ""))
            "build: package lock entry for remote dependency `winx` is stale; run with --update-lock to refresh typelisp.lock")
          (string.eq
            (build-package-locked-preflight-message
              (build-package-locked-preflight-rows
                (string.copy (& winx))
                (build-package-locked-preflight-row
                  "gone"
                  "(tag \"v1\")"
                  "(context normal) (targets all)"
                  "4444444444444444444444444444444444444444")))
            "build: package lock is stale; run with --update-lock to refresh typelisp.lock")
          ;; A `rev` row must record the pinned commit itself.
          (string.eq
            (build-package-locked-preflight-message
              (str_cat.str-cat
                (build-package-locked-preflight-row
                  "core"
                  "(rev \"1111111111111111111111111111111111111111\")"
                  "(context normal) (targets all)"
                  "5555555555555555555555555555555555555555")
                (build-package-locked-preflight-row
                  "kit"
                  "(tag \"v1\")"
                  "(context test) (targets all)"
                  "2222222222222222222222222222222222222222")
                winx))
            "build: package lock entry for remote dependency `core` is stale; run with --update-lock to refresh typelisp.lock"))
        (io.panic "build package locked preflight full-contract test failed")))))

;; #8836: a pathless primary names the entry file, and a label in an imported
;; file reports that file's physical path, not its owned package path.
(cfg
  test
  (test
    build-package-diagnostic-physical-label-paths
    (let
      [owned : String "diag-probe/src/helper.tl"]
      [source : test_cli_core.TlTestDiagnosticSource
        (test_cli_core.TlTestDiagnosticSource
          "src/main.tl"
          (sym_i64_env.sym-i64-bind-id
            (sym_i64_env.sym-i64-empty)
            (ci.intern (string.copy (& owned)))
            (ci.intern "src/helper.tl")))]
      [diag : compiler_diagnostic.CompilerDiagnostic
        (compiler_diagnostic.compiler-diagnostic-with-secondary
          (&
            (compiler_diagnostic.compiler-diagnostic-with-secondary
              (&
                (compiler_diagnostic.compiler-diagnostic-at-start
                  ""
                  "typecheck: probe"))
              (compiler_diagnostic.CompilerDiagnosticSpan owned 4 26 4 26)
              (compiler_diagnostic.CompilerDiagnosticSomeString "imported")))
          (compiler_diagnostic.CompilerDiagnosticSpan "" 2 1 2 1)
          (compiler_diagnostic.CompilerDiagnosticNoString))]
      [mapped : compiler_diagnostic.CompilerDiagnostic
        (build.build-package-diagnostic-physical "src/main.tl" (& source) diag)]
      [labels : compiler_diagnostic.CompilerDiagnosticLabelList
        (compiler_diagnostic.compiler-diagnostic-secondary-spans (& mapped))]
      [local : compiler_diagnostic.CompilerDiagnosticLabel
        (compiler_diagnostic.compiler-diagnostic-label-list-get (& labels) 0)]
      [imported : compiler_diagnostic.CompilerDiagnosticLabel
        (compiler_diagnostic.compiler-diagnostic-label-list-get (& labels) 1)]
      (unless
        (and
          (string.eq
            (& (compiler_diagnostic.compiler-diagnostic-path (& mapped)))
            "src/main.tl")
          (=
            (compiler_diagnostic.compiler-diagnostic-label-list-count
              (& labels))
            2)
          (string.eq
            (&
              (compiler_diagnostic.compiler-diagnostic-span-path (& local.span)))
            "")
          (string.eq
            (&
              (compiler_diagnostic.compiler-diagnostic-span-path
                (& imported.span)))
            "src/helper.tl")
          (= imported.span.start-line 4)
          (= imported.span.start-col 26))
        (io.panic "package diagnostic paths were not made physical")))))