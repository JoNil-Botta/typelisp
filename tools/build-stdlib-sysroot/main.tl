(import build_run_core as build_run)

;; Single-pass embedded stdlib sysroot builder.
;; Loads, typechecks, and lowers the embedded stdlib ONCE, sharing the exact
;; checked program between `stdlib.tli` extraction and per-module `.s` emission
;; for `libstdlib.a`.
(import compiler_archive as archive)
(import compiler_object_archive as object)
(import linker_ar_dialect_reader as ar)
(import linker_archive_core as archive_core)
(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_program_data as be_data)
(import compiler_backend_runtime_common as common)
(import compiler_backend_runtime_linux as linux)
(import compiler_backend_state as be_state)
(import compiler_cfg_core as cfg_core)
(import compiler_diagnostic as diag)
(import compiler_embedded_stdlib as embedded)
(cfg embedded-stdlib-tlci (import compiler_embedded_stdlib_tlci as tlci))
(import compiler_load as load)
(import compiler_lower as lower)
(import compiler_target_cfg_core as target_cfg)
(import compiler_tli_extract as extract)
(import compiler_tli_types as tli)
(import compiler_typecheck_api as api)
(import compiler_typecheck_core as tc)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import sym_i64_env as sym_env)

(include-str payload-inventory "../../src/compiler_embedded_stdlib_payload.tl")

(define (embedded-paths) : (__tl_dyn-array String)
  (let
    [out : strings.Vec (strings.new)]
    [cursor : i64 0]
    [prefix : String "\"../stdlib/"]
    [size : i64 (string.string-length (& payload-inventory))]
    (while (< cursor size)
      (if (string.is-string-prefix-at (& payload-inventory) (& prefix) cursor)
        (let
          [start : i64 (+ cursor (string.string-length (& prefix)))]
          [end : i64
            (string.index-of-byte (& payload-inventory) start (cast 34 : u8))]
          (when
            (< end start)
            (io.panic "invalid embedded stdlib source inventory"))
          (strings.push-ref!
            (&mut out)
            (string.substring (& payload-inventory) start (- end start)))
          (set! cursor (+ end 1)))
        (+= cursor 1)))
    (let
      [count : i64 (strings.len (& out))]
      [paths : (__tl_dyn-array String) (__tl_make-array String count)]
      (when (<= count 0) (io.panic "empty embedded stdlib source inventory"))
      (for [index (iterator.range 0 count)]
        (set! (array-ref paths index) (strings.get (& out) index "")))
      paths)))

(define (parse-opt-level [text : (& str)]) : i64
  (cond
    [(string.eq text "0") 0]
    [(string.eq text "1") 1]
    [(string.eq text "2") 2]
    [else
      (io.panic
        (str_cat.str-cat
          "build-stdlib-sysroot: unsupported opt-level: "
          (string.copy text)))]))

(define (build-sysroot!
  [tli-out : (& str)]
  [asm-dir : (& str)]
  [manifest-out : (& str)]
  [target-name : (& str)]
  [opt-level : i64]
  [producer-identity : (& str)]) : unit
  (let
    [windows? : bool
      (cond
        [(string.eq target-name "linux-x86_64") false]
        [(string.eq target-name "windows-x86_64") true]
        [else
          (io.panic
            (str_cat.str-cat
              "build-stdlib-sysroot: unsupported target: "
              (string.copy target-name)))])]
    [target-triple : String
      (if windows?
        "x86_64-pc-windows-msvc"
        "x86_64-unknown-linux-gnu")]
    [lower-mode : lower.CompilerLowerMode
      (if windows?
        (lower.CompilerLowerMode.WindowsScalar)
        (lower.CompilerLowerMode.LinuxScalar))]
    [backend-target : be_state.CompilerBackendTarget
      (if windows?
        (be_state.CompilerBackendTarget.Windows)
        (be_state.CompilerBackendTarget.Linux))]
    [paths : (__tl_dyn-array String) (embedded-paths)]
    [source-count : i64 (array-length paths)]
    [sources : (__tl_dyn-array extract.TliSource)
      (__tl_make-array extract.TliSource source-count)]
    [roots : strings.Vec (strings.new)]
    [decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [decl-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [seen : sym_env.SymI64Env (sym_env.sym-i64-empty)]
    [_reset-load : unit (api.compiler-typecheck-reset-load-session!)]
    [cfgs : sym_env.SymI64Env
      (if windows?
        (target_cfg.compiler-target-enable-windows-cfgs
          (cfg_core.compiler-cfg-empty))
        (target_cfg.compiler-target-enable-linux-cfgs
          (cfg_core.compiler-cfg-empty)))]
    (for [index (iterator.range 0 source-count)]
      (let
        [suffix (& (array-ref paths index))]
        [path : String (str_cat.str-cat "stdlib/" (string.copy suffix))]
        [module-name : String
          (load.compiler-load-canonical-module-id-from-path (& path))]
        [source : String
          (match (embedded.compiler-embedded-stdlib-lookup (string.copy suffix))
            [(CompilerEmbeddedStdlibSomeSource source) source]
            [_
              (io.panic
                (str_cat.str-cat
                  "missing embedded source "
                  (string.copy suffix)))])]
        (set!
          (array-ref sources index)
          (extract.TliSource
            module-name
            (string.copy (& path))
            (extract.tli-extract-sha256 (byte_buf.str-as-bytes (& source)))))
        (match (load.compiler-load-stdlib-prelude-file-with-roots-cfg
          (& path)
          seen
          (& roots)
          cfgs)
          [(Ok loaded loaded-paths _ loaded-seen)
            (set!
              decls
              (load.compiler-load-decl-list-append (& decls) (& loaded)))
            (set!
              decl-paths
              (load.compiler-load-decl-path-list-append
                (& decl-paths)
                (& loaded-paths)))
            (set! seen loaded-seen)]
          [(Err failure)
            (io.panic
              (diag.compiler-diagnostic-render (& (__tl-box-place failure))))])))
    (let
      [request : api.TypecheckRequest
        (api.typecheck-request-serial
          (ast.AstProgram.Program (box decls))
          decl-paths
          roots
          ""
          cfgs
          (tc.tc-prefix-default-cache-scope))]
      [cfg-digest : (Array u8 32)
        (extract.tli-extract-stdlib-cfg-digest request.cfgs)]
      [records : (__tl_dyn-array extract.TliExtractModule)
        (extract.tli-extract-open-modules (& request) (& sources))]
      [job : tc.TcJobState request.job-state]
      [let-facts : tc.TcCheckedLetBindingFactState
        (tc.tc-job-state-checked-let-binding-facts job)]
      [bundle-flags : i64
        (+
          tli.tli-is-stdlib-bundle
          (cfg embedded-stdlib-tlci tli.tli-has-tlci-companion 0))]
      (set! request.retain-global-call-effects true)
      (tc.tc-checked-let-binding-facts-begin! let-facts false)
      (match (extract.tli-typecheck-for-extract-and-lower request)
        [(or (Partial diagnostics _ _ _) (Err diagnostics))
          (tc.tc-global-call-effects-finish! job)
          (tc.tc-checked-let-binding-facts-finish! let-facts)
          (io.panic
            (diag.compiler-diagnostic-render
              (&
                (diag.compiler-diagnostic-list-first
                  (& (__tl-box-place diagnostics))))))]
        [(Ok _ ctx env typed-paths)
          (tc.tc-checked-let-binding-facts-freeze! let-facts)
          (let
            ;; Archive symbols take each module's one recorded source path, the
            ;; spelling a program hydrates from `stdlib.tli` (#11097).
            [checked-paths : ast.AstDeclPathList
              (extract.tli-extract-stdlib-owner-paths ctx (& typed-paths))]
            [all-sources : (__tl_dyn-array extract.TliSource)
              (extract.tli-extract-add-generated-sources
                ctx
                (& checked-paths)
                (& sources))]
            [all-records : (__tl_dyn-array extract.TliExtractModule)
              (extract.tli-extract-extend-records records (& all-sources))]
            [bundle : tli.TliBundle
              (extract.tli-extract-checked
                ctx
                env
                (& checked-paths)
                (& all-sources)
                all-records
                (& cfg-digest)
                bundle-flags
                (string.copy producer-identity)
                (string.copy (& target-triple)))]
            (tc.tc-global-call-effects-finish! job)
            ;; Lower the EXACT same checked program once with opt-in module
            ;; ownership and per-module startup wrappers, then attach v3
            ;; compact_ir + packed optimizer summaries to `stdlib.tli` before
            ;; emitting partitioned per-module `.s` files.
            (let
              [pools : ast.AstNodePoolContext (tc.tc-context-pools ctx)]
              [checked-program : ast.AstProgram (tc.tc-context-program ctx)]
              [lower-state : lower.CompilerLowerState
                (lower.compiler-lower-state-new)]
              (lower.compiler-lower-state-enable-module-ownership!
                lower-state
                true)
              (unsafe
                (ast.ast-node-pool-context-install! pools))
              (let
                [lower-names : lower.LowerNameEnv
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
                  lower-names
                  lower-mode)
                  [(Err diag-box)
                    (tc.tc-checked-let-binding-facts-finish! let-facts)
                    (io.panic
                      (diag.compiler-diagnostic-render
                        (& (__tl-box-place diag-box))))]
                  [(Ok whole-program whole-spans lower-owner)
                    (tc.tc-checked-let-binding-facts-finish! let-facts)
                    (match (extract.tli-emit-partitioned-modules!
                      (&mut bundle)
                      tli-out
                      producer-identity
                      (& target-triple)
                      whole-program
                      whole-spans
                      lower-owner
                      pools
                      job
                      asm-dir
                      manifest-out
                      backend-target
                      (be_state.CompilerBackendMode.Scalar)
                      windows?
                      opt-level
                      true)
                      [(Err message) (io.panic message)]
                      [(Ok emitted)
                        (io.println
                          "build-stdlib-sysroot: {} total modules, {} emitted, {} skipped (empty), target={}"
                          (array-length bundle.modules)
                          emitted.emitted-modules
                          emitted.skipped-modules
                          target-triple)])
                    (lower.compiler-lower-arena-state-release!
                      (lower.compiler-lower-state-arenas lower-owner))]))))
          (cfg
            embedded-stdlib-tlci
            (tlci.compiler-embedded-stdlib-tlci-session-close!))]))
    (unless
      windows?
      ;; Finalize the registered recipes just as the executable emitter does.
      ;; In particular this folds the arena reset load and coalesces zero stores.
      (let
        [features
          (common.CompilerBackendRuntimeFeatures
            true
            true
            true
            false
            false
            false
            false
            false
            63)]
        [path (fs.path-join asm-dir "tl_runtime.s")]
        [text
          (backend.compiler-backend-peephole-asm-drop-fallthrough-target
            (str_cat.str-cat
              (linux.compiler-backend-runtime-data (& features) true true)
              (be_data.compiler-backend-runtime-functions-for-target
                backend-target
                features
                false
                true
                true))
            backend-target
            true)]
        (io.write-file (& path) (byte_buf.str-as-bytes (& text)))
        (io.append-file manifest-out (byte_buf.str-as-bytes "tl_runtime.s\n"))))))

(define (archive-target [name : (& str)]) : be_state.CompilerBackendTarget
  (cond
    [(string.eq name "linux-x86_64") (Linux)]
    [(string.eq name "windows-x86_64") (Windows)]
    [else (io.panic "build-stdlib-sysroot: unsupported archive target")]))

(define (archive-member!
  [target : be_state.CompilerBackendTarget]
  [asm-dir : (& str)]
  [file : (& str)]
  [output : (& str)]) : unit
  (let
    [members (__tl_make-array object.Member 1)]
    [name (build_run.source-tool-archive-member-name file target)]
    [path (fs.path-join asm-dir file)]
    (match (build_run.source-tool-assemble-archive-member target name (& path))
      [(Ok member) (set! (array-ref members 0) member)]
      [(Err reason) (io.panic reason)])
    (match (build_run.source-tool-write-owned-archive target members output)
      [(Ok) unit]
      [(Err reason) (io.panic reason)])))

(defstruct CollectionBudget
  (bytes i64)
  (symbols i64)
  (names i64))

(define (archive-failure [reason : String]) : never
  (io.panic (str_cat.str-cat "build-stdlib-sysroot: " reason)))

(define (read-owned-archive [path : (& str)] [limit : i64]) : String
  (let
    [size (fs.file-size path)]
    (unless
      (and (>= size 8) (<= size archive.max-archive-bytes) (<= size limit))
      (archive-failure
        (ar.diagnostic path -1 -1 0 "invalid staged archive size")))
    (byte_buf.to-string (io.read-file (string.copy path)))))

(define (collect-member
  [target : be_state.CompilerBackendTarget]
  [path : (& str)]
  [name : String]
  [budget : (&mut CollectionBudget)]) : object.Member
  (let
    [limits (archive.default-limits)]
    [_ (set! limits.max-index-entries budget.symbols)]
    ;; Include room for four headers, directory counts, one member offset
    ;; and one 256-byte long-name entry in each worker result.
    [bytes
      (read-owned-archive
        path
        (+ budget.bytes (* 8 budget.symbols) (* 2 budget.names) 528))]
    (match (archive.decode
      (& bytes)
      target
      (archive_core.ArchiveIdentity 0 0)
      limits)
      [(DecodeFailed error) (archive-failure (ar.error-message path (& error)))]
      [(Decoded decoded)
        (unless
          (= (array-length decoded.members) 1)
          (archive-failure
            (ar.diagnostic path -1 -1 8 "expected one member per worker result")))
        (let
          [row (& (array-ref decoded.members 0))]
          [member (- (array-length decoded.directory.members) 1)]
          [count (array-length decoded.first)]
          (unless
            (string.eq (& name) (archive.member-name (& decoded) row))
            (archive-failure
              (ar.diagnostic
                path
                member
                -1
                row.name-offset
                "unexpected worker member name")))
          (unless
            (and (<= row.content-size budget.bytes) (<= count budget.symbols))
            (archive-failure
              (ar.diagnostic
                path
                member
                -1
                row.content-offset
                "aggregate archive limit")))
          (let
            [names : i64 0]
            (for [i (iterator.range 0 count)]
              (+= names (array-ref decoded.first i).name-size))
            (when
              (> names budget.names)
              (archive-failure
                (ar.diagnostic
                  path
                  0
                  -1
                  (array-ref decoded.directory.members 0).payload-offset
                  "aggregate archive export name limit")))
            (-= budget.bytes row.content-size)
            (-= budget.symbols count)
            (-= budget.names names))
          (let
            [exports (object.empty-summary)]
            (for [i (iterator.range 0 count)]
              (match (object.record-export!
                (&mut exports)
                (archive.export-name
                  (& decoded)
                  (& (array-ref decoded.first i)))
                i)
                [(Ok) unit]
                [(Err reason)
                  (archive-failure
                    (ar.diagnostic
                      path
                      0
                      i
                      (array-ref decoded.first i).name-offset
                      reason))]))
            (object.Member
              name
              target
              (object.Object
                (string.copy (archive.member-payload (& decoded) row))
                exports))))])))

(define (archive-modules!
  [target : be_state.CompilerBackendTarget]
  [parts : (& str)]
  [manifest : String]
  [archive-path : (& str)]) : unit
  (let
    [manifest-size (fs.file-size (& manifest))]
    (unless
      (and
        (> manifest-size 0)
        (<= manifest-size (* archive.max-archive-members 256)))
      (io.panic "build-stdlib-sysroot: invalid module manifest size"))
    (let
      [text (byte_buf.to-string (io.read-file manifest))]
      [size (string.string-length (& text))]
      [count : i64 0]
      (for [i (iterator.range 0 size)]
        (when (= (string.string-ref (& text) i) '\n') (+= count 1)))
      (unless
        (and (> count 0) (<= count archive.max-archive-members))
        (io.panic "build-stdlib-sysroot: invalid module count"))
      (let
        [members (__tl_make-array object.Member count)]
        [budget
          (CollectionBudget
            archive.max-archive-bytes
            object.max-symbols
            object.max-name-bytes)]
        [start : i64 0]
        [row : i64 0]
        (for [i (iterator.range 0 size)]
          (when
            (= (string.string-ref (& text) i) '\n')
            (unless
              (and (> i start) (<= (- i start) 255))
              (io.panic "build-stdlib-sysroot: invalid module manifest row"))
            (let
              [file (string.substring-view (& text) start (- i start))]
              [part (fs.path-join parts file)]
              [name (build_run.source-tool-archive-member-name file target)]
              (set!
                (array-ref members row)
                (with-scratch
                  (collect-member target (& part) name (&mut budget)))))
            (set! start (+ i 1))
            (+= row 1)))
        (unless
          (= start size)
          (io.panic "build-stdlib-sysroot: unterminated module manifest"))
        (match (build_run.source-tool-write-owned-archive
          target
          members
          archive-path)
          [(Ok) unit]
          [(Err message) (io.panic message)])))))

(define (verify-archive!
  [target : be_state.CompilerBackendTarget]
  [path : (& str)]) : unit
  (let
    [bytes (read-owned-archive path archive.max-archive-bytes)]
    (match (archive.decode
      (& bytes)
      target
      (archive_core.ArchiveIdentity 0 0)
      (archive.default-limits))
      [(Decoded decoded)
        (when
          (= (array-length decoded.members) 0)
          (archive-failure (ar.diagnostic path -1 -1 8 "empty staged archive")))]
      [(DecodeFailed error) (archive-failure (ar.error-message path (& error)))])))

(define (main) : i64
  (let
    [command
      (if (> (io.arg-count) 1)
        (io.arg 1)
        "")]
    (cond
      [(and (= (io.arg-count) 6) (string.eq (& command) "--member"))
        (archive-member!
          (archive-target (& (io.arg 2)))
          (& (io.arg 3))
          (& (io.arg 4))
          (& (io.arg 5)))
        (return 0)]
      [(and (= (io.arg-count) 6) (string.eq (& command) "--archive"))
        (archive-modules!
          (archive-target (& (io.arg 2)))
          (& (io.arg 3))
          (io.arg 4)
          (& (io.arg 5)))
        (return 0)]
      [(and (= (io.arg-count) 4) (string.eq (& command) "--verify-archive"))
        (verify-archive! (archive-target (& (io.arg 2))) (& (io.arg 3)))
        (return 0)]
      [else unit]))
  (when
    (!= (io.arg-count) 7)
    (io.panic
      "usage: build-stdlib-sysroot <tli-out> <asm-dir> <manifest-out> <target> <opt-level> <producer-identity>"))
  (let
    [tli-out : String (io.arg 1)]
    [asm-dir : String (io.arg 2)]
    [manifest-out : String (io.arg 3)]
    [target-name : String (io.arg 4)]
    [opt-level : i64 (parse-opt-level (& (io.arg 5)))]
    [producer-identity : String (io.arg 6)]
    (when
      (= (string.string-length (& producer-identity)) 0)
      (io.panic "build-stdlib-sysroot: producer identity must not be empty"))
    (build-sysroot!
      (& tli-out)
      (& asm-dir)
      (& manifest-out)
      (& target-name)
      opt-level
      (& producer-identity)))
  0)