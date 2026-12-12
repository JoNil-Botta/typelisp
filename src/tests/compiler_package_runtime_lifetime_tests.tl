(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector String) as roots_vec)
(import compiler_cfg_core as cfg_core)
(import stdlib.profile)
(import stdlib.io)
(import compiler_intern as ci)
(import sym_i64_env)
(import compiler_load as load)
(import compiler_load_tests as load_tests)
(import stdlib.string)
(import stdlib.str_cat)
(import compiler_driver_core as driver)
(import compiler_ast_types as ast)
(import compiler_parse_core as parser)
(import compiler_owned_view as owned_view)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import tlci_core as tlci)
(import tlci_loader)
(import tlci_core_tests)
(import tlci_loader_tests)
(import compiler_check_core as check)
(import doc_test)
(import test_cli_core as test_cli)
(cfg test (import tlci_pages as pages))

(define (runtime-owner-smoke-for-route-and-entry
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [level : i64]
  [assemble-output : bool]
  [emit-entry : bool]) : String
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [job : arena.Arena (arena.current)]
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: installs the global load session; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-new home))]
        [program : parser.ResultAstProgram
          (in-arena
            (unsafe
              (arena.from-raw-handle (array-ref scope.frontend-arena 0)))
            (unsafe
              ;; unsafe: resets the global origin capture; it keeps no allocation of this arena
              (parser.parse-ast-source (& source))))]
        [_capture : unit
          (driver.compiler-driver-package-runtime-capture-frontend!
            (&mut scope))]
        [result : String
          (in-arena
            home
            (match program
              [(Err message) (in-arena home (string.copy message))]
              [(Ok parsed)
                (match parsed
                  [(Program decls-box)
                    (let
                      [lowered : driver.ResultCompilerDriverLowered
                        (unsafe
                          ;; unsafe: installs global intern state; replaced before this arena ends
                          (driver.compiler-driver-package-runtime-lower
                            (&mut scope)
                            "owner_smoke"
                            target
                            (Scalar)
                            (deref decls-box)
                            (ast.ast-decl-path-list-new)
                            (cfg_core.compiler-cfg-empty)
                            level
                            ""))]
                      (match (unsafe
                        ;; unsafe: the optimizer's global pass state is reset before this arena ends
                        (driver.compiler-driver-emit-lowered-result-with-level-mode-entry-and-crt
                          ""
                          lowered
                          target
                          true
                          (Scalar)
                          level
                          emit-entry
                          false
                          false))
                        [(Ok asm _) (in-arena home (string.copy asm))]
                        [(Err diag _)
                          (in-arena
                            home
                            (driver.compiler-driver-render-source-diagnostic
                              (deref diag)))]))])]))]
        (in-arena
          job
          (unsafe
            ;; unsafe: installs global intern state; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-release!
              (owned_view.compiler-owned-shared-view scope)))
          (unsafe
            ;; unsafe: installs global intern state; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-release! scope)))
        (when
          assemble-output
          (unless
            (match target
              [(Linux)
                (match (linux_asm.assemble-linux-x64 (& result))
                  [(Ok object) (> (string.string-length (& object)) 0)]
                  [(Err _) false])]
              [(Windows)
                (match (windows_asm.assemble-windows-x64 (& result))
                  [(Ok object) (> (string.string-length (& object)) 0)]
                  [(Err _) false])])
            (io.panic "package assembly did not survive runtime cleanup")))
        result))))

(define (runtime-owner-smoke-for-route
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [level : i64]
  [assemble-output : bool]) : String
  (runtime-owner-smoke-for-route-and-entry
    source
    target
    level
    assemble-output
    true))

(define (runtime-owner-smoke-for
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [level : i64]) : String
  (runtime-owner-smoke-for-route source target level false))

(define (runtime-owner-smoke [source : String]) : String
  (runtime-owner-smoke-for source (Linux) 0))

(test
  package-runtime-success-error-success-restores-parent
  (let
    [parent : load.CompilerLoadSessionState
      (load.compiler-load-active-session-state-shared-view)]
    [table-id : i64 (ci.intern-active-table-id)]
    [sentinel : i64 (ci.intern "runtime-parent-retained-name")]
    [first : String (runtime-owner-smoke "(define (main) : i64 (+ 40 2))")]
    [bad : String
      (runtime-owner-smoke "(define (main) : i64 missing_owner_name)")]
    [last : String (runtime-owner-smoke "(define (main) : i64 42)")]
    (unless
      (and
        (string.contains first "main:")
        (string.contains last "main:")
        (string.contains bad "unbound name missing_owner_name")
        (= table-id (ci.intern-active-table-id))
        (string.eq (ci.intern-str sentinel) "runtime-parent-retained-name")
        (=
          parent.shared-address
          (__tl-project-field
            (load.compiler-load-active-session-state-shared-view)
            shared-address)))
      (io.panic "package runtime scope did not preserve serial ownership"))))

(test
  package-runtime-parse-error-survives-next-job
  (let
    [bad : String (runtime-owner-smoke "(define (main) : i64")]
    [next : String (runtime-owner-smoke "(define (main) : i64 42)")]
    (unless
      (and
        (> (string.string-length bad) 0)
        (not (string.contains bad "main:"))
        (string.contains next "main:"))
      (io.panic "package parse error failed to release its unlowered scope"))))

(test
  package-runtime-local-macro-retirement
  (let
    [macro : String
      (runtime-owner-smoke
        "(defmacro (wrap [value : Expr]) : Expr `(+ ,value 2)) (define (main) : i64 (wrap 40))")]
    [next : String (runtime-owner-smoke "(define (main) : i64 42)")]
    (unless
      (and (string.contains macro "main:") (string.contains next "main:"))
      (io.panic "package macro frontend retirement failed"))))

(test
  package-runtime-repeated-checked-errors-release-pools
  (let
    [warm : String
      (runtime-owner-smoke "(define (main) : i64 missing_owner_name)")]
    [before : i64 (profile.alloc-live)]
    (unless
      (string.contains warm "unbound name missing_owner_name")
      (io.panic "expected checked error before lifetime measurement"))
    (for [index (iterator.range 0 8)]
      (unless
        (string.contains
          (runtime-owner-smoke "(define (main) : i64 missing_owner_name)")
          "unbound name missing_owner_name")
        (io.panic "repeated checked error changed diagnostic")))
    ;; Includes copied diagnostics and restored parent selectors. Leaking one
    ;; source/checked pool per error retains far more than this bound.
    (unless
      (< (- (profile.alloc-live) before) 1048576)
      (io.panic "checked errors retained retired AST pool generations"))))

(test
  package-runtime-target-and-optimization-retirement
  (for [level (iterator.range 0 3)]
    (unless
      (and
        (string.contains
          (runtime-owner-smoke-for "(define (main) : i64 42)" (Linux) level)
          "main:")
        (string.contains
          (runtime-owner-smoke-for "(define (main) : i64 42)" (Windows) level)
          "main:"))
      (io.panic "target or optimization route lost owned runtime output"))))

(test
  package-runtime-macro-error-survives-next-job
  (let
    [bad : String
      (runtime-owner-smoke
        "(defmacro (bad) : Expr missing_macro_name) (define (main) : i64 (bad))")]
    [next : String (runtime-owner-smoke "(define (main) : i64 42)")]
    (unless
      (and
        (string.contains bad "missing_macro_name")
        (not (string.contains bad "main:"))
        (string.contains next "main:"))
      (io.panic "macro rollover error did not release its runtime scope"))))

(define (runtime-owner-load-message [path : String]) : String
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: installs the global load session; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-new home))]
        [message : String
          (in-arena
            home
            (match (unsafe
              ;; unsafe: publishes global surface facts; cleared before this arena ends
              (driver.compiler-driver-package-runtime-load-entry
                (&mut scope)
                (& path)
                load.CompilerLoadMaybeString.CompilerLoadNoString
                (& (roots_vec.new))
                "target/exp/package-runtime-lifetime"
                (& (load.compiler-pkg-deps-empty))
                false
                true
                (cfg_core.compiler-cfg-empty)))
              [(Ok _ _ _ _) "loaded"]
              [(Err diag)
                (driver.compiler-driver-render-source-diagnostic (deref diag))]))]
        (unsafe
          ;; unsafe: installs global intern state; replaced before this arena ends
          (driver.compiler-driver-package-runtime-scope-release! scope))
        message))))

(test
  package-runtime-import-error-captures-live-loader-state
  (load.compiler-load-test-mkdir "target/exp")
  (load.compiler-load-test-mkdir "target/exp/package-runtime-lifetime")
  (load_tests.compiler-load-write-file-text
    "target/exp/package-runtime-lifetime/helper.tl"
    "(module helper) (define value : i64 42)")
  (load_tests.compiler-load-write-file-text
    "target/exp/package-runtime-lifetime/good.tl"
    "(import helper as helper) (define (main) : i64 helper.value)")
  (load_tests.compiler-load-write-file-text
    "target/exp/package-runtime-lifetime/bad.tl"
    "(import helper as helper) (import absent_runtime as absent) (define (main) : i64 helper.value)")
  (let
    [table : i64 (ci.intern-active-table-id)]
    [first : String
      (runtime-owner-load-message "target/exp/package-runtime-lifetime/good.tl")]
    [bad : String
      (runtime-owner-load-message "target/exp/package-runtime-lifetime/bad.tl")]
    [last : String
      (runtime-owner-load-message "target/exp/package-runtime-lifetime/good.tl")]
    (unless
      (and
        (string.eq first "loaded")
        (string.eq last "loaded")
        (string.contains bad "absent_runtime")
        (= table (ci.intern-active-table-id)))
      (io.panic "failed package import did not restore live loader ownership"))))

(define (runtime-owner-disposable-assembly-smoke) : unit
  (with-scratch
    (let
      [asm : String
        (unsafe
          ;; unsafe: installs the global load session; replaced before this arena ends
          (runtime-owner-smoke-for-route
            "(define (main) : i64 42)"
            Linux
            0
            true))]
      (unless
        (string.contains asm "main:")
        (io.panic "final assembly must survive runtime cleanup")))))

(test
  package-runtime-assembly-releases-backend-and-assembler
  ;; Assembly must still be usable after runtime cleanup, and the
  ;; backend and assembler must fit the existing repeated-job live bound.
  (runtime-owner-disposable-assembly-smoke)
  (let
    [before : i64 (profile.alloc-live)]
    (for [index (iterator.range 0 8)]
      (runtime-owner-disposable-assembly-smoke))
    (let
      [delta : i64 (- (profile.alloc-live) before)]
      [bound : i64 131072]
      (unless
        (< delta bound)
        (io.panic
          (str_cat.str-cat
            "package jobs retained backend or assembler allocations: delta="
            (string.int->string delta)
            " bound="
            (string.int->string bound)))))))

(test
  package-runtime-windows-retains-layout-only-groups
  (let
    [source : String
      "(defstruct Pair (x i64) (y i64))
(defstruct Floats (x f64) (y f64))
(defstruct Mixed (x i64) (y f64))
(defstruct Reverse (x f64) (y i64))
(define (pair [value : Pair]) : Pair value)
(define (floats [value : Floats]) : Floats value)
(define (mixed [value : Mixed]) : Mixed value)
(define (reverse [value : Reverse]) : Reverse value)"]
    [level : i64 0]
    (while (< level 3)
      (let
        [ordinary : String
          (runtime-owner-smoke-for-route-and-entry
            (string.copy source)
            (Windows)
            level
            false
            false)]
        [side : String
          (runtime-owner-smoke-for-route-and-entry
            (string.copy source)
            (Windows)
            level
            true
            false)]
        ;; No constructor contributes a Pack. The output must preserve
        ;; every return bank and assemble after frontend retirement.
        (unless
          (and (string.contains ordinary "pair:") (string.eq ordinary side))
          (io.panic "Windows package emission lost retained aggregate layouts")))
      (set! level (+ level 1)))))

(test
  package-runtime-spmd-callable-ir-survives-frontend-retirement
  (let
    [source : String
      "(define (helper [x : i64] [scale : i64]) (:spmd-callable (specialization (lanes 8) (args varying uniform) (result varying) (index-param 0))) : i64 (+ x scale))"]
    (for [level (iterator.range 0 3)]
      (let
        [linux : String
          (runtime-owner-smoke-for-route-and-entry
            (string.copy source)
            Linux
            level
            false
            false)]
        [windows : String
          (runtime-owner-smoke-for-route-and-entry
            (string.copy source)
            Windows
            level
            false
            false)]
        [next : String (runtime-owner-smoke "(define (main) : i64 42)")]
        (unless
          (and
            (string.contains linux "spmd_pkg_")
            (string.contains windows "spmd_pkg_")
            (string.contains next "main:"))
          (io.panic "package SPMD function lost its retained IR storage"))))))

;; One package job whose child interner grows its structural table across
;; several record and map generations before the scope is released.
(define (runtime-owner-structural-growth-job [count : i64]) : bool
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: installs the global load session; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-new home))]
        [first : i64
          (unsafe
            ;; unsafe: interned keys live in the persistent intern arena, not this one
            (ci.intern-composite-pair-id 11 12))]
        (for [index (iterator.range 0 count)]
          (let
            [_raw : i64
              (unsafe
                ;; unsafe: interned keys live in the persistent intern arena, not this one
                (ci.intern-composite-pair-id 13 (+ 14 index)))]
            unit))
        (let
          [same? : bool
            (=
              (unsafe
                ;; unsafe: interned keys live in the persistent intern arena, not this one
                (ci.intern-composite-pair-id 11 12))
              first)]
          (unsafe
            ;; unsafe: installs global intern state; replaced before this arena ends
            (driver.compiler-driver-package-runtime-scope-release! scope))
          same?)))))

(test
  package-runtime-release-retires-structural-generations
  (let
    [table-id : i64 (ci.intern-active-table-id)]
    [left : i64 (ci.intern "runtime-structural-parent-left")]
    [right : i64 (ci.intern "runtime-structural-parent-right")]
    [parent-pair : i64 (ci.intern-composite-pair-id left right)]
    [warm : bool (runtime-owner-structural-growth-job 20000)]
    [before : i64 (profile.alloc-live)]
    [live : i64 (ci.intern-structural-generations-live)]
    [made : i64 (ci.intern-structural-generations-made-count)]
    [same? : bool warm]
    (for [index (iterator.range 0 4)]
      (set! same? (and same? (runtime-owner-structural-growth-job 20000))))
    ;; An unreleased job keeps a 32768-record column generation and a map of
    ;; at least 32768 slots, each larger than this bound.
    (unless
      (and
        same?
        (= table-id (ci.intern-active-table-id))
        (= (ci.intern-structural-generations-live) live)
        ;; Seven record and at least six map growths per job.
        (>= (ci.intern-structural-generations-made-count) (+ made 52))
        (= (ci.intern-composite-pair-id left right) parent-pair)
        (< (- (profile.alloc-live) before) 1048576))
      (io.panic "package runtime release retained structural generations"))))

(test
  package-runtime-structural-release-keeps-growing-parent
  (let
    [left : i64 (ci.intern "runtime-structural-interleave-left")]
    [first : i64 (ci.intern-composite-pair-id left 1)]
    [ok? : bool true]
    ;; The parent grows across its own generations between child jobs that
    ;; grow and release theirs over the same record indices.
    (for [round (iterator.range 0 3)]
      (for [index (iterator.range 0 5000)]
        (let
          [_raw : i64
            (ci.intern-composite-pair-id left (+ (* round 5000) index 2))]
          unit))
      (set! ok? (and ok? (runtime-owner-structural-growth-job 5000))))
    (unless
      (and
        ok?
        (= (ci.intern-composite-pair-id left 1) first)
        (=
          (ci.intern-composite-pair-id left 7002)
          (ci.intern-composite-pair-id left 7002)))
      (io.panic "child structural release disturbed the parent table"))))

;; A user dotted import makes the child session create its dotted-path cache
;; owner; the scope's release retires it with the session (#8529).
(test
  package-runtime-release-destroys-child-cache-owners
  (load.compiler-load-test-mkdir "target/exp")
  (load.compiler-load-test-mkdir "target/exp/package-runtime-lifetime")
  (load.compiler-load-test-mkdir "target/exp/package-runtime-lifetime/dotted")
  (load_tests.compiler-load-write-file-text
    "target/exp/package-runtime-lifetime/dotted/inner.tl"
    "(module dotted.inner) (define value : i64 42)")
  (load_tests.compiler-load-write-file-text
    "target/exp/package-runtime-lifetime/dotted_main.tl"
    "(import dotted.inner as inner) (define (main) : i64 inner.value)")
  (unless
    (string.eq
      (runtime-owner-load-message
        "target/exp/package-runtime-lifetime/dotted_main.tl")
      "loaded")
    (io.panic "dotted package import must load"))
  (let
    [owners : i64 load.compiler-load-test-live-cache-owners]
    (for [index (iterator.range 0 3)]
      (unless
        (string.eq
          (runtime-owner-load-message
            "target/exp/package-runtime-lifetime/dotted_main.tl")
          "loaded")
        (io.panic "dotted package import must load")))
    (unless
      (= owners load.compiler-load-test-live-cache-owners)
      (io.panic "package runtime release retained child cache owners"))))

(define (runtime-owner-reuse-scratch!) : unit
  (with-scratch
    (let
      [slots : (__tl_dyn-array i64) (__tl_make-array i64 1048576)]
      [index : i64 0]
      (while (< index (array-length slots))
        (set! (array-ref slots index) 7666)
        (+= index 1)))))

(test
  package-cfg-snapshot-outlives-interns
  (driver.compiler-driver-reset-file-state!)
  (let
    [cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-bind
        (cfg_core.compiler-cfg-bind
          (cfg_core.compiler-cfg-bind
            (cfg_core.compiler-cfg-empty)
            "snapshot-retained-value"
            3)
          "snapshot-retained-value"
          17)
        "snapshot-retained-zero"
        0)]
    [snapshot : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    (driver.compiler-driver-reset-file-state!)
    (ci.intern-persistent-arena-reset!)
    (runtime-owner-reuse-scratch!)
    (let
      [restored : sym_i64_env.SymI64Env
        (cfg_core.compiler-cfg-snapshot-to-env (& snapshot))]
      [value-key : i64
        (cfg_core.compiler-cfg-key-id
          (cfg_core.compiler-cfg-key-from-name-id
            (ci.intern "snapshot-retained-value")))]
      [zero-key : i64
        (cfg_core.compiler-cfg-key-id
          (cfg_core.compiler-cfg-key-from-name-id
            (ci.intern "snapshot-retained-zero")))]
      (unless
        (and
          (= (sym_i64_env.sym-i64-lookup-id-or restored value-key -1) 17)
          (= (sym_i64_env.sym-i64-lookup-id-or restored zero-key -1) 0))
        (io.panic "cfg names, binding order or values escaped intern storage")))))

(define (runtime-test-admit-native!
  [state : load.CompilerLoadSessionState]
  [owner : i64]) : bool
  (in-arena
    (unsafe
      (arena.from-raw-handle owner))
    (match (tlci_loader_tests.tlci-loader-test-emit-with-real-fixup)
      [(Err _) false]
      [(Ok bytes)
        (match (tlci_loader.tlci-loader-load-from-bytes-with-host
          owner
          (& bytes)
          (& (tlci_core_tests.tlci-test-host-callback-table)))
          [(Err _) false]
          [(Ok loaded)
            (=
              (load.compiler-load-dependency-catalog-record-owned!
                state
                (load.CompilerLoadDependencyCatalogEntry
                  (load.CompilerLoadDependencyCatalogKey
                    "target/exp/package-runtime-lifetime/native"
                    "demo"
                    "0.1.0"
                    "target/exp/package-runtime-lifetime/native.tlci"
                    7666
                    1
                    (tlci.tlci-build-host-platform)
                    tlci.tlci-callback-abi-version
                    "abcdef0")
                  (Some (tlci_loader_tests.tlci-loader-test-image 0))
                  (tlci.tlci-spmd-callables-empty)
                  (make-array u8 32)
                  (TrustedCode loaded)))
              0)])])))

(test
  package-runtime-preserves-admitted-native-mapping
  (driver.compiler-driver-reset-file-state!)
  (let
    [state : load.CompilerLoadSessionState
      (load.compiler-load-active-session-state-shared-view)]
    [owner : i64
      (load.compiler-load-dependency-catalog-owner-arena-ensure!
        (owned_view.compiler-owned-shared-view state))]
    (unless
      (runtime-test-admit-native!
        (owned_view.compiler-owned-shared-view state)
        owner)
      (io.panic "native runtime fixture must admit its host mapping"))
    (unless
      (and
        (string.contains
          (runtime-owner-smoke "(define (main) : i64 42)")
          "main:")
        (string.contains
          (runtime-owner-smoke "(define (main) : i64 missing_owner_name)")
          "unbound name missing_owner_name"))
      (io.panic "native catalog changed package runtime results"))
    (load.compiler-load-session-state-tli-release! (& state))
    (runtime-owner-reuse-scratch!)
    (match (load.compiler-load-dependency-catalog-admitted-image state 0)
      [(TrustedCode _ loaded)
        (unless
          (and
            (=
              (tlci_loader.tlci-loader-read-mapped-i64 loaded.rodata-addr)
              loaded.image-region-addr)
            (=
              (tlci_loader.tlci-loader-read-mapped-i64 loaded.registration-addr)
              tlci.tlci-image-registration-magic))
          (io.panic "runtime retired the enclosing native mapping"))]
      [_ (io.panic "runtime changed admitted catalog status")])
    (match (load.compiler-load-session-state-dependency-catalog-release! state)
      [(Ok) unit]
      [(Err _) (io.panic "enclosing catalog must retain sole mapping release")])))

(test
  package-preflights-preserve-admitted-native-mapping
  (driver.compiler-driver-reset-file-state!)
  (load.compiler-load-test-mkdir "target/exp")
  (load.compiler-load-test-mkdir "target/exp/package-runtime-lifetime")
  (let
    [root : String "target/exp/package-runtime-lifetime"]
    [path : String "target/exp/package-runtime-lifetime/preflight.tl"]
    [state : load.CompilerLoadSessionState
      (load.compiler-load-active-session-state-shared-view)]
    [owner : i64
      (load.compiler-load-dependency-catalog-owner-arena-ensure!
        (owned_view.compiler-owned-shared-view state))]
    (load_tests.compiler-load-write-file-text
      (string.copy (& path))
      ";# ```typelisp\n;# (define (probe) : i64 42)\n;# ```\n(define (value) : i64 42)\n(test probe (value) unit)\n")
    (unless
      (runtime-test-admit-native!
        (owned_view.compiler-owned-shared-view state)
        owner)
      (io.panic "preflight fixture must admit its host mapping"))
    ;; A prior replacement's deferred error belongs to the same owner.
    (set!
      (array-ref state.dependency-catalog.deferred-release-error 0)
      "deferred parent error")
    (let
      [generation : i64 (array-ref state.dependency-catalog.generation 0)]
      [report : doc_test.DocTestRunReport
        (doc_test.doc-test-typecheck-package-paths-with-roots-and-cfg
          (ast.ast-decl-root-path-cons
            (string.copy (& path))
            (ast.ast-decl-path-list-new))
          (roots_vec.new)
          (string.copy (& root))
          (load.compiler-pkg-deps-empty)
          (check.compiler-check-package-config
            (check.compiler-check-language-cfgs)
            (check.compiler-check-language-cfgs)
            (roots_vec.new)))]
      [sources
        (__tl_make-array
          (test_cli.TlTestInlineSource
            path
            check.CompilerCheckObserver.Unobserved
            false
            (__tl_make-array ast.AstSourceSpan 0)))]
      (unless
        (and
          (doc_test.doc-test-run-report-ok? (& report))
          (= (doc_test.doc-test-run-report-count-ref (& report)) 1))
        (io.panic "the package doctest must run"))
      (unless
        (= generation (array-ref state.dependency-catalog.generation 0))
        (io.panic "doctest changed the parent catalog"))
      (unless
        (=
          (test_cli.tltest-inline-typecheck-package-sources-with-cfg
            (&mut sources)
            (roots_vec.new)
            root
            "preflight"
            (load.compiler-pkg-deps-empty)
            (check.compiler-check-language-cfgs)
            (check.compiler-check-language-cfgs)
            (& (roots_vec.new))
            "typecheck-prefix-inline-build-package")
          0)
        (io.panic "the inline package test must typecheck"))
      (unless
        (= generation (array-ref state.dependency-catalog.generation 0))
        (io.panic "inline check changed the parent catalog")))
    (runtime-owner-reuse-scratch!)
    (match (load.compiler-load-dependency-catalog-admitted-image state 0)
      [(TrustedCode _ loaded)
        (unless
          (=
            (tlci_loader.tlci-loader-read-mapped-i64 loaded.registration-addr)
            tlci.tlci-image-registration-magic)
          (io.panic "the parent mapping must remain readable"))]
      [_ (io.panic "missing parent mapping after preflight")])
    (let
      [before : i64 pages.tlci-pages-test-release-attempts]
      (match (load.compiler-load-session-state-dependency-catalog-release!
        state)
        [(Ok) (io.panic "preflight consumed the owner's deferred error")]
        [(Err message)
          (unless
            (string.eq message "deferred parent error")
            (io.panic "owner release lost its first error"))])
      (unless
        (= pages.tlci-pages-test-release-attempts (+ before 1))
        (io.panic "the owner must release exactly one mapping")))))