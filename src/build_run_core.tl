(import package_lock_core as package_edit)
(import package_cache_core)
(import cli_event_core as events)
(import compiler_diagnostic as cdiag)
(import package_source_core)
(import user_config_core as user_config)
(import native_tool_config_core as native_tools)
(import external_link_plan_exec as external_exec)
(import build_native_dynamic_link as native_dynamic)
(import (vector.vector load.ResolvedCompilerOrigin core) as worker_origins)
(import package_profile_core as pkg_profile)

;; build_run_core.tl - Shared selfhost source build/run execution helpers.
(import stdlib.clone as clone_gen)
(import compiler_backend_program_facts as be_facts)
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import compiler_driver_core)
(import compiler_check_core)
(import compiler_cfg_core as cfg_core)
(import compiler_lower)
(import stdlib.arena)
(import compiler_backend as backend)
(import compiler_archive as archive)
(import compiler_object_archive as archive_object)
(import compiler_assemble_linux_x64 as linux_asm)
(import linker_elf_static as static_elf)
(import linker_pe_static as static_pe)
(import linker_pe_manifest as pe_manifest)
(import linker_pe_pair as pe_pair)
(import linker_static_graph as link_graph)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_x64_mir_object as mir_obj)
(import compiler_ast_types as ast)
(import compiler_ir_types as ir)
(import compiler_load as load)
(import tli_cli_core as tli_cli)
(import package_dep_core)
(import package_policy_core as pkg_policy)
(import compiler_runtime_bindings as runtime_bindings)
(import stdlib.byte_buf)
(import stdlib.json)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import sym_i64_env)

(defenum SourceToolCommandStatus
  (:must-use)
  (Ok)
  (Err String))

(clone_gen.gen-clone SourceToolCommandStatus)

;; A package build defers SIGINT/SIGTERM (or Windows console events) around
;; its native link. `Cancel` carries that scope's registration and query so
;; the host tool runs contained and is reaped when cancellation arrives.
(defenum SourceToolCancel
  (NoCancel)
  (Cancel i64 (-> i64 bool)))

(defenum SourceToolCancellableOutcome
  (:must-use)
  (ToolFinished process.ResultProcessOutput)
  (ToolInterrupted))

(define source-tool-cancel-poll-ms : i64
  20)
(define source-tool-interrupted-message : String
  "build: native link interrupted")

(defenum ResultSourceToolCommand
  (:must-use)
  (Ok process.ProcessCommand)
  (Err String))

(defenum ResultSourceToolString
  (:must-use)
  (Ok String)
  (Err String))

(clone_gen.gen-clone ResultSourceToolString)

(defenum ResultSourceToolTarget
  (:must-use)
  (Ok be_state.CompilerBackendTarget)
  (Err String))

(defenum ResultSourceToolBackendMode
  (:must-use)
  (Ok be_state.CompilerBackendMode)
  (Err String))

;; Who declared each link input, in declaration order: its kind ("library",
;; "search-path", "arg" or "archive"), the value the linker sees, and the
;; declaration, such as "package `w` (w/typelisp.pkg) field `linux-libraries`".
(defstruct SourceToolLinkOrigins
  (kinds process.ProcessStringList)
  (values process.ProcessStringList)
  (declared-by process.ProcessStringList))

(clone_gen.gen-clone SourceToolLinkOrigins)

(defstruct SourceToolLinkInputs
  (libs process.ProcessStringList)
  (search-dirs process.ProcessStringList)
  (raw-args process.ProcessStringList)
  ;; Package dependency static archives, in link order. They follow the raw
  ;; arguments; on Linux they, the libraries and the raw arguments form one
  ;; linker group, so an archive may need a library named before it and two
  ;; archives may reference each other.
  (archives process.ProcessStringList)
  ;; Every declaration, kept even when a merge drops its input as a duplicate.
  (origins SourceToolLinkOrigins)
  ;; Where `--link-explain` writes the link's explanation, or "".
  (explain-path String))

(clone_gen.gen-clone SourceToolLinkInputs)

(defenum ResultSourceToolLinkInputs
  (:must-use)
  (Ok SourceToolLinkInputs)
  (Err String))

(define (source-tool-target-name [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (be_state.compiler-backend-target-triple target))

(define (source-tool-default-target)
  (:cold) : be_state.CompilerBackendTarget
  (source-tool-backend-target (target_cfg.compiler-target-cfg-host)))

(define (source-tool-backend-target [target : target_cfg.CompilerTargetCfg])
  (:cold) : be_state.CompilerBackendTarget
  (match target
    [(Linux) (Linux)]
    [(Windows) (Windows)]))

(define (source-tool-backend-target-cfg
  [target : be_state.CompilerBackendTarget])
  (:cold) : target_cfg.CompilerTargetCfg
  (match target
    [(Linux) (target_cfg.CompilerTargetCfg.Linux)]
    [(Windows) (target_cfg.CompilerTargetCfg.Windows)]))

(define (source-tool-backend-mode [mode : cli_option.CliBackendMode])
  (:cold) : be_state.CompilerBackendMode
  (match mode
    [(Scalar) (Scalar)]
    [(Sse2) (Sse2)]
    [(Avx2) (Avx2)]
    [(Avx512) (Avx512)]))

(define (source-tool-parse-target [value : String])
  (:cold) : ResultSourceToolTarget
  (match (cli_option.cli-option-target value)
    [(Ok target) (Ok (source-tool-backend-target target))]
    [(Err message) (Err message)]))

(define (source-tool-args-append
  [args : process.ProcessStringList]
  [value : (& str)])
  (:cold) : process.ProcessStringList
  (process.args-append args (process.args-single (string.copy value))))

(define (source-tool-command6
  [executable : String]
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String]
  [f : String])
  (:cold) : process.ProcessCommand
  (process.command
    executable
    (source-tool-args-append
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append
              (source-tool-args-append (process.args-empty) (& a))
              (& b))
            (& c))
          (& d))
        (& e))
      (& f))))

(define (source-tool-command7
  [executable : String]
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String]
  [f : String]
  [g : String])
  (:cold) : process.ProcessCommand
  (process.command
    executable
    (source-tool-args-append
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append
              (source-tool-args-append
                (source-tool-args-append (process.args-empty) (& a))
                (& b))
              (& c))
            (& d))
          (& e))
        (& f))
      (& g))))

(define (source-tool-git-executable)
  (:cold) : String
  (load.compiler-load-invocation-git))

(define (source-tool-git-clone-command [remote : String] [root : String])
  (:cold) : process.ProcessCommand
  (process.command-with-env-unsets
    (process.command-with-args
      (source-tool-command6
        (source-tool-git-executable)
        "-c"
        "core.longpaths=true"
        "clone"
        "--no-checkout"
        "--config"
        "core.autocrlf=false")
      (process.args-cons remote (process.args-single root)))
    (process.args-cons "GIT_DIR" (process.args-single "GIT_WORK_TREE"))))

;; Resolve-only: lists the named refs of a remote without a repository,
;; checkout, or cache. Locks record inactive tag/branch pins through it.
;; The nonexistent --git-dir stops discovery of an enclosing repository, so
;; its local config (url.*.insteadOf, core.sshCommand, http.*) is ignored
;; exactly as it is for clone.
(define (source-tool-git-ls-remote-command
  [remote : String]
  [refs : process.ProcessStringList])
  (:cold) : process.ProcessCommand
  (process.command-with-env-unsets
    (process.command-with-args
      (source-tool-command7
        (source-tool-git-executable)
        "-c"
        "core.longpaths=true"
        "--git-dir=.typelisp-ls-remote-no-repository"
        "ls-remote"
        "--exit-code"
        "--"
        remote)
      refs)
    (process.args-cons "GIT_DIR" (process.args-single "GIT_WORK_TREE"))))

(define (source-tool-git-checkout-command
  [root : String]
  [checkout-ref : String])
  (:cold) : process.ProcessCommand
  ;; Dependency checkout must not discover a parent or inherit a different
  ;; work tree, including core.worktree in separate/linked metadata.
  (process.command-with-args
    (source-tool-command6
      (source-tool-git-executable)
      "-c"
      "core.longpaths=true"
      "-C"
      root
      "--git-dir=.git"
      "--work-tree=.")
    (process.args-cons
      "checkout"
      (process.args-cons "--detach" (process.args-single checkout-ref)))))

(define (source-tool-git-rev-parse-command [root : String] [revision : String])
  (:cold) : process.ProcessCommand
  (source-tool-command6
    (source-tool-git-executable)
    "-c"
    "core.longpaths=true"
    "-C"
    root
    "rev-parse"
    revision))

;; Reads root/.git only: --git-dir after -C disables enclosing-repository
;; discovery and overrides an inherited GIT_DIR of any spelling.
(define (source-tool-git-local-rev-parse-command
  [root : String]
  [revision : String])
  (:cold) : process.ProcessCommand
  (source-tool-command7
    (source-tool-git-executable)
    "-c"
    "core.longpaths=true"
    "-C"
    root
    "--git-dir=.git"
    "rev-parse"
    revision))

(define (source-tool-git-object-command
  [root : (& str)]
  [args : process.ProcessStringList])
  (:cold) : process.ProcessCommand
  (process.command-with-env
    (process.command-with-args
      (source-tool-command6
        (source-tool-git-executable)
        "-c"
        "core.longpaths=true"
        "-C"
        (string.copy root)
        "--git-dir=.git"
        "--no-replace-objects")
      args)
    "GIT_NO_LAZY_FETCH"
    "1"))

(define (source-tool-git-inventory-command [root : (& str)] [commit : (& str)])
  (:cold) : process.ProcessCommand
  (source-tool-git-object-command
    root
    (process.args-cons
      "ls-tree"
      (process.args-cons
        "-rtlz"
        (process.args-cons
          "--full-tree"
          (process.args-single (string.copy commit)))))))

(define (source-tool-args-from-argv
  [idx : i64]
  [count : i64]
  [args : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (if (>= idx count)
    args
    (source-tool-args-from-argv
      (+ idx 1)
      count
      (source-tool-args-append args (& (cli_option.cli-argv idx))))))

(define (source-tool-link-origins-empty)
  (:cold) : SourceToolLinkOrigins
  (SourceToolLinkOrigins
    (process.args-empty)
    (process.args-empty)
    (process.args-empty)))

(define (source-tool-link-origins-append
  [left : SourceToolLinkOrigins]
  [right : SourceToolLinkOrigins])
  (:cold) : SourceToolLinkOrigins
  (SourceToolLinkOrigins
    (process.args-append left.kinds right.kinds)
    (process.args-append left.values right.values)
    (process.args-append left.declared-by right.declared-by)))

(define (source-tool-link-inputs-empty)
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (process.args-empty)
    (process.args-empty)
    (process.args-empty)
    (process.args-empty)
    (source-tool-link-origins-empty)
    ""))

;; Wrap fully-resolved package dependency static archives as link inputs.
(define (source-tool-link-inputs-from-archives
  [archives : process.ProcessStringList])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (process.args-empty)
    (process.args-empty)
    (process.args-empty)
    archives
    (source-tool-link-origins-empty)
    ""))

(define (source-tool-link-inputs-libs
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (let
    [inputs : SourceToolLinkInputs
      (owned_view.compiler-owned-reference-shared-view inputs)]
    inputs.libs))

(define (source-tool-link-inputs-search-dirs
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (let
    [inputs : SourceToolLinkInputs
      (owned_view.compiler-owned-reference-shared-view inputs)]
    inputs.search-dirs))

(define (source-tool-link-inputs-raw-args
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (let
    [inputs : SourceToolLinkInputs
      (owned_view.compiler-owned-reference-shared-view inputs)]
    inputs.raw-args))

(define (source-tool-link-inputs-archives
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (let
    [inputs : SourceToolLinkInputs
      (owned_view.compiler-owned-reference-shared-view inputs)]
    inputs.archives))

(define (source-tool-link-inputs-origins
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : SourceToolLinkOrigins
  (let
    [inputs : SourceToolLinkInputs
      (owned_view.compiler-owned-reference-shared-view inputs)]
    inputs.origins))

(define (source-tool-link-inputs-add-origin
  [inputs : SourceToolLinkInputs]
  [kind : (& str)]
  [value : String]
  [declared-by : (& str)])
  (:cold) : SourceToolLinkInputs
  (set!
    inputs.origins
    (SourceToolLinkOrigins
      (source-tool-args-append inputs.origins.kinds kind)
      (source-tool-args-append inputs.origins.values (& value))
      (source-tool-args-append inputs.origins.declared-by declared-by)))
  inputs)

(define (source-tool-link-inputs-empty?
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : bool
  (and
    (= (process.args-count inputs.libs) 0)
    (= (process.args-count inputs.search-dirs) 0)
    (= (process.args-count inputs.raw-args) 0)
    (= (process.args-count inputs.archives) 0)))

(define (source-tool-link-inputs-have-archives?
  [inputs : (& SourceToolLinkInputs)])
  (:cold) : bool
  (> (process.args-count inputs.archives) 0))

(define (source-tool-linux-crt-entry?
  [target : be_state.CompilerBackendTarget]
  [link-inputs : (& link-inputs SourceToolLinkInputs)])
  (:cold) : bool
  (match target
    [(Linux)
      (or
        (> (process.args-count link-inputs.libs) 0)
        (> (process.args-count link-inputs.search-dirs) 0)
        (> (process.args-count link-inputs.raw-args) 0))]
    [(Windows) false]))

(define (source-tool-link-inputs-add-lib
  [inputs : SourceToolLinkInputs]
  [name : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-args-append (source-tool-link-inputs-libs inputs) (& name))
    (source-tool-link-inputs-search-dirs inputs)
    (source-tool-link-inputs-raw-args inputs)
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)
    (string.copy (& inputs.explain-path))))

(define (source-tool-link-inputs-add-search-dir
  [inputs : SourceToolLinkInputs]
  [dir : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-link-inputs-libs inputs)
    (source-tool-args-append
      (source-tool-link-inputs-search-dirs inputs)
      (& dir))
    (source-tool-link-inputs-raw-args inputs)
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)
    (string.copy (& inputs.explain-path))))

(define (source-tool-link-inputs-add-raw-arg
  [inputs : SourceToolLinkInputs]
  [arg-value : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-link-inputs-libs inputs)
    (source-tool-link-inputs-search-dirs inputs)
    (source-tool-args-append
      (source-tool-link-inputs-raw-args inputs)
      (& arg-value))
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)
    (string.copy (& inputs.explain-path))))

(define (source-tool-link-inputs-add-archive-unique
  [inputs : SourceToolLinkInputs]
  [archive : String])
  (:cold) : SourceToolLinkInputs
  (let
    [archives : process.ProcessStringList
      (source-tool-link-inputs-archives inputs)]
    (if (source-tool-string-list-contains? (& archives) (& archive))
      inputs
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-link-inputs-search-dirs inputs)
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-args-append archives (& archive))
        (source-tool-link-inputs-origins inputs)
        (string.copy (& inputs.explain-path))))))

(define (source-tool-link-inputs-with-hydrated-archives
  [inputs : SourceToolLinkInputs])
  (:cold) : SourceToolLinkInputs
  (let
    [hydrated : (__tl_dyn-array String)
      (compiler_driver_core.compiler-driver-last-hydrated-archive-paths)]
    [out : SourceToolLinkInputs inputs]
    (for [i (iterator.range 0 (array-length hydrated))]
      (let
        [path : String (string.copy (& (array-ref hydrated i)))]
        (when
          (> (string.string-length (& path)) 0)
          (set! out (source-tool-link-inputs-add-archive-unique out path)))))
    out))

(define (source-tool-string-list-contains?
  [items : (& items process.ProcessStringList)]
  [value : (& str)])
  (:cold) : bool
  (let
    [n : i64 (process.args-count items)]
    [i : i64 0]
    [found : bool false]
    (while (and (< i n) (not found))
      (if (string.eq (process.args-ref items i) value)
        (set! found true)
        unit)
      (+= i 1))
    found))

(define (source-tool-args-append-unique
  [items : process.ProcessStringList]
  [value : String])
  (:cold) : process.ProcessStringList
  (if (source-tool-string-list-contains? items (& value))
    items
    (source-tool-args-append items (& value))))

(define (source-tool-string-list-merge-unique
  [left : process.ProcessStringList]
  [right : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (let
    [n : i64 (process.args-count right)]
    [out : process.ProcessStringList left]
    (for [i (iterator.range 0 n)]
      (set! out (source-tool-args-append-unique out (process.args-ref right i))))
    out))

;; Libraries, search directories and archives merge first-seen with exact
;; duplicates removed, which never changes what the linker resolves: a search
;; directory applies to every library, and libraries and archives form one
;; group or are searched repeatedly. Raw arguments are removed only when
;; `dedup-raw?`: a raw argument may be one half of a positional pair such as
;; `--whole-archive`, so another package's copy must stay.
(define (source-tool-link-inputs-merge-with
  [left : (& SourceToolLinkInputs)]
  [right : (& SourceToolLinkInputs)]
  [dedup-raw? : bool])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-string-list-merge-unique
      (source-tool-link-inputs-libs left)
      (source-tool-link-inputs-libs right))
    (source-tool-string-list-merge-unique
      (source-tool-link-inputs-search-dirs left)
      (source-tool-link-inputs-search-dirs right))
    (if dedup-raw?
      (source-tool-string-list-merge-unique
        (source-tool-link-inputs-raw-args left)
        (source-tool-link-inputs-raw-args right))
      (process.args-append
        (source-tool-link-inputs-raw-args left)
        (source-tool-link-inputs-raw-args right)))
    (source-tool-string-list-merge-unique
      (source-tool-link-inputs-archives left)
      (source-tool-link-inputs-archives right))
    (source-tool-link-origins-append
      (source-tool-link-inputs-origins left)
      (source-tool-link-inputs-origins right))
    (if (string.eq (& left.explain-path) "")
      (string.copy (& right.explain-path))
      (string.copy (& left.explain-path)))))

(define (source-tool-link-inputs-add-ast
  [inputs : SourceToolLinkInputs]
  [item : ast.AstExternLinkInput])
  (:cold) : SourceToolLinkInputs
  (match item
    [(Lib name)
      (SourceToolLinkInputs
        (source-tool-args-append-unique
          (source-tool-link-inputs-libs inputs)
          name)
        (source-tool-link-inputs-search-dirs inputs)
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-link-inputs-archives inputs)
        (source-tool-link-inputs-origins inputs)
        (string.copy (& inputs.explain-path)))]
    [(Search dir)
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-args-append-unique
          (source-tool-link-inputs-search-dirs inputs)
          dir)
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-link-inputs-archives inputs)
        (source-tool-link-inputs-origins inputs)
        (string.copy (& inputs.explain-path)))]
    [(Arg arg-value)
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-link-inputs-search-dirs inputs)
        (source-tool-args-append-unique
          (source-tool-link-inputs-raw-args inputs)
          arg-value)
        (source-tool-link-inputs-archives inputs)
        (source-tool-link-inputs-origins inputs)
        (string.copy (& inputs.explain-path)))]))

(defstruct ExternLinkOrigins
  (kinds cli_svec.Vec)
  (values cli_svec.Vec)
  (declared-by cli_svec.Vec))

(define (source-tool-extern-link-inputs
  [inputs : SourceToolLinkInputs]
  [items : (& ast.AstExternLinkInputList)]
  [origins : (&mut ExternLinkOrigins)]
  [owner : (& str)])
  (:cold) : SourceToolLinkInputs
  (let
    [out : SourceToolLinkInputs inputs]
    (for [index (iterator.range 0 (ast.ast-extern-link-input-list-len items))]
      (let
        [item : ast.AstExternLinkInput
          (ast.ast-extern-link-input-list-get
            items
            index
            (ast.ast-extern-link-input-fallback))]
        (match (& item)
          [(Lib value)
            (cli_svec.push-ref! (&mut origins.kinds) "library")
            (cli_svec.push-ref! (&mut origins.values) (string.copy value))]
          [(Search value)
            (cli_svec.push-ref! (&mut origins.kinds) "search-path")
            (cli_svec.push-ref! (&mut origins.values) (string.copy value))]
          [(Arg value)
            (cli_svec.push-ref! (&mut origins.kinds) "arg")
            (cli_svec.push-ref! (&mut origins.values) (string.copy value))])
        (cli_svec.push-ref! (&mut origins.declared-by) (string.copy owner))
        (set! out (source-tool-link-inputs-add-ast out item))))
    out))

(define (source-tool-link-inputs-from-decls
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)])
  (:cold) : SourceToolLinkInputs
  (let
    [out : SourceToolLinkInputs (source-tool-link-inputs-empty)]
    [origins : ExternLinkOrigins
      (ExternLinkOrigins (cli_svec.new) (cli_svec.new) (cli_svec.new))]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (match (ast.ast-decl-unwrapped
        (ast.ast-decl-list-ref-borrowed decls index))
        [(Extern _ _ _ metadata _)
          (match (& (deref metadata))
            [(Metadata _ _ items _ _)
              (when
                (> (ast.ast-extern-link-input-list-len items) 0)
                (let
                  [owner : String
                    (str_cat.str-cat
                      "extern `"
                      (ast.ast-extern-metadata-symbol (& (deref metadata)))
                      "` ("
                      (events.redacted-cache-path
                        (& (ast.ast-decl-path-list-get paths index "")))
                      ")")]
                  (set!
                    out
                    (source-tool-extern-link-inputs
                      out
                      items
                      (&mut origins)
                      (& owner)))))])]
        [_ unit]))
    (set!
      out.origins
      (SourceToolLinkOrigins
        (process.args-from-string-vec (& origins.kinds))
        (process.args-from-string-vec (& origins.values))
        (process.args-from-string-vec (& origins.declared-by))))
    out))

;: Resolve a manifest `search-paths` value against the manifest directory.
;: Relative paths are joined and normalized so package builds do not depend on
;: the caller's working directory; absolute paths are left as written.
(define (build-package-link-resolve-search-path
  [manifest-dir : (& str)]
  [value : String])
  (:cold) : String
  (if (load.compiler-load-absolute-path? value)
    value
    (load.compiler-load-normalize-path
      (load.compiler-load-join-root-path (string.copy manifest-dir) value))))

;; The declaration of a link input: its package, and the manifest field when
;; there is one.
(define (build-package-link-declared-by [owner : (& str)] [field : (& str)])
  (:cold) : String
  (if (= (string.string-length field) 0)
    (string.copy owner)
    (str_cat.str-cat-scoped owner " field `" field "`")))

;; `package `NAME` (MANIFEST)`, the owner of a manifest's link inputs.
(define (build-package-link-owner [name : (& str)] [manifest-path : (& str)])
  (:cold) : String
  (str_cat.str-cat-scoped "package `" name "` (" manifest-path ")"))

;; Record the origin of every value of one `(link ...)` field.
(define (build-package-link-add-field-origins
  [inputs : SourceToolLinkInputs]
  [kind : String]
  [manifest-dir : (& str)]
  [owner : (& str)]
  [field : String]
  [vec : (& vec fs.FsStringVector)])
  (:cold) : SourceToolLinkInputs
  (let
    [out : SourceToolLinkInputs inputs]
    (for [index (iterator.range 0 (fs.string-vector-len vec))]
      (let
        [value : String (fs.string-vector-get vec index "")]
        (set!
          out
          (source-tool-link-inputs-add-origin
            out
            (& kind)
            (if (string.eq (& kind) "search-path")
              (build-package-link-resolve-search-path manifest-dir value)
              value)
            (& (build-package-link-declared-by owner (& field)))))))
    out))

(define (build-package-link-add-set-origins
  [inputs : SourceToolLinkInputs]
  [manifest-dir : String]
  [owner : String]
  [prefix : String]
  [set : (& load.CompilerPkgLinkSet)])
  (:cold) : SourceToolLinkInputs
  (build-package-link-add-field-origins
    (build-package-link-add-field-origins
      (build-package-link-add-field-origins
        inputs
        "library"
        (& manifest-dir)
        (& owner)
        (str_cat.str-cat
          (owned_view.compiler-owned-shared-view prefix)
          "libraries")
        (& set.libraries))
      "search-path"
      (& manifest-dir)
      (& owner)
      (str_cat.str-cat
        (owned_view.compiler-owned-shared-view prefix)
        "search-paths")
      (& set.search-paths))
    "arg"
    (& manifest-dir)
    (& owner)
    (str_cat.str-cat prefix "args")
    (& set.args)))

(define (build-package-link-add-libs
  [inputs : SourceToolLinkInputs]
  [vec : (& vec fs.FsStringVector)]
  [idx : i64])
  (:cold) : SourceToolLinkInputs
  (if (>= idx (fs.string-vector-len vec))
    inputs
    (build-package-link-add-libs
      (source-tool-link-inputs-add-ast
        inputs
        (Lib (fs.string-vector-get vec idx "")))
      vec
      (+ idx 1))))

(define (build-package-link-add-search-paths
  [inputs : SourceToolLinkInputs]
  [manifest-dir : String]
  [vec : (& vec fs.FsStringVector)]
  [idx : i64])
  (:cold) : SourceToolLinkInputs
  (if (>= idx (fs.string-vector-len vec))
    inputs
    (build-package-link-add-search-paths
      (source-tool-link-inputs-add-ast
        inputs
        (Search
          (build-package-link-resolve-search-path
            (& manifest-dir)
            (fs.string-vector-get vec idx ""))))
      manifest-dir
      vec
      (+ idx 1))))

(define (build-package-link-add-args
  [inputs : SourceToolLinkInputs]
  [vec : (& vec fs.FsStringVector)]
  [idx : i64])
  (:cold) : SourceToolLinkInputs
  (if (>= idx (fs.string-vector-len vec))
    inputs
    (build-package-link-add-args
      (source-tool-link-inputs-add-ast
        inputs
        (Arg (fs.string-vector-get vec idx "")))
      vec
      (+ idx 1))))

(define (build-package-link-add-scope
  [inputs : SourceToolLinkInputs]
  [manifest-dir : (& str)]
  [owner : (& str)]
  [prefix : String]
  [set : (& load.CompilerPkgLinkSet)])
  (:cold) : SourceToolLinkInputs
  (build-package-link-add-set-origins
    (build-package-link-add-args
      (build-package-link-add-search-paths
        (build-package-link-add-libs inputs (& set.libraries) 0)
        (string.copy manifest-dir)
        (& set.search-paths)
        0)
      (& set.args)
      0)
    (string.copy manifest-dir)
    (string.copy owner)
    prefix
    set))

;: Convert a manifest `(link ...)` section into link inputs for `target`:
;: all-target inputs first, then the per-target (linux / windows) inputs,
;: preserving first-seen order and dropping exact duplicates within each class.
;: `owner` names the declaring package in every input's origin record.
(define (build-package-manifest-link-inputs
  [link : (& load.CompilerPkgLink)]
  [manifest-dir : (& str)]
  [owner : (& str)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : SourceToolLinkInputs
  (let
    [inputs : SourceToolLinkInputs
      (build-package-link-add-scope
        (source-tool-link-inputs-empty)
        manifest-dir
        owner
        ""
        (& link.all))]
    (match target
      [(Linux)
        (build-package-link-add-scope
          inputs
          manifest-dir
          owner
          "linux-"
          (& link.linux))]
      [(Windows)
        (build-package-link-add-scope
          inputs
          manifest-dir
          owner
          "windows-"
          (& link.windows))])))

;; Options a package build accepts.
(define (build-package-cli-options)
  (:cold) : String
  (str_cat.str-cat
    "--cfg <name> --stdlib-root <dir> --max-errors <n> --target <target> --opt-level <0|1|2|s> -Os
     --debug|-g|--backtrace -o <exe> --manifest-path <file> --backend-mode <mode> "
    (cli_option.cli-package-options)
    (tli_cli.tli-sysroot-cli-options)))

;; Native link options only source builds accept.
(define (build-link-cli-options)
  (:cold) : String
  "--link-lib <name> --link-search <dir> --link-arg <arg>")

(define (build-link-option!
  [inputs : (&mut SourceToolLinkInputs)]
  [args : (& cli_option.CliArgs)]) : bool
  (when
    (string.eq (& args.name) "--link-explain")
    ;; A build that stops before its link must not leave an old explanation.
    (set! inputs.explain-path (cli_option.cli-args-value args))
    (match (fs.try-remove-file-if-exists (& inputs.explain-path))
      [_ unit])
    (return true))
  (let
    [kind : String
      (cond
        [(string.eq (& args.name) "--link-lib") "library"]
        [(string.eq (& args.name) "--link-search") "search-path"]
        [(string.eq (& args.name) "--link-arg") "arg"]
        [else (return false)])]
    [value : String (cli_option.cli-args-value args)]
    [with-origin : SourceToolLinkInputs
      (source-tool-link-inputs-add-origin
        (clone-source-tool-link-inputs inputs)
        (& kind)
        (string.copy (& value))
        (& args.name))]
    (set!
      (deref inputs)
      (cond
        [(string.eq (& kind) "library")
          (source-tool-link-inputs-add-lib with-origin value)]
        [(string.eq (& kind) "search-path")
          (source-tool-link-inputs-add-search-dir with-origin value)]
        [else (source-tool-link-inputs-add-raw-arg with-origin value)]))
    true))

;; The configured lint a source build publishes from its own check: the
;; observer installed on the production typecheck, and the report run once
;; that check ends. The report returns the rendered findings, as `Err` when
;; the policy denies them.
(defenum SourceToolLint
  (Disabled)
  (Observed
    compiler_check_core.CompilerCheckObserver
    i64
    (-> i64 ResultSourceToolString)))

(define (source-tool-report-lint [rendered : String])
  (:cold) : unit
  (when
    (> (string.string-length (& rendered)) 0)
    (events.report-error (& rendered))))

(defstruct SourceToolObservedLinks
  (has-decls bool)
  (inputs SourceToolLinkInputs))

(define (source-tool-observe-loaded-links
  [context : i64]
  [decls : (& decls ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)])
  (:cold) : unit
  (let
    [slot : (MutPtr SourceToolObservedLinks)
      (unsafe
        (int->ptr (cast context : u64) : (MutPtr SourceToolObservedLinks)))]
    (unsafe
      (set! (deref slot).has-decls true)
      (set!
        (deref slot).inputs
        (source-tool-link-inputs-from-decls decls paths)))))

;; Derive the native inputs before lowering can retire the declarations.
;; Keep the inputs in the caller's scope for CRT selection and the linker.
(define (source-tool-lower-source
  [state : (& compiler_driver_core.CompilerDriverState)]
  [source : (& str)]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [user-cfgs : sym_i64_env.SymI64Env]
  [link-inputs : (&mut SourceToolLinkInputs)]
  [observing : (& compiler_check_core.CompilerCheckObserverState)])
  (:cold) : compiler_driver_core.ResultCompilerDriverLowered
  (let
    [cfgs : sym_i64_env.SymI64Env
      (compiler_check_core.compiler-check-observer-cfgs
        observing
        (compiler_driver_core.compiler-driver-state-target-cfgs
          state
          target
          user-cfgs))]
    [observed : (__tl_dyn-array SourceToolObservedLinks)
      (__tl_make-array
        (SourceToolObservedLinks false (source-tool-link-inputs-empty)))]
    [lowered : compiler_driver_core.ResultCompilerDriverLowered
      (compiler_driver_core.compiler-driver-load-and-lower-escaping-with-state-and-retirement
        state
        (string.copy source)
        target
        stdlib-roots
        mode
        cfgs
        (>= opt-level 1)
        opt-level
        (compiler_driver_core.CompilerDriverAfterLoadObserver.Inspect
          (unsafe
            (cast (ptr->int (__tl_array-data observed)) : i64))
          source-tool-observe-loaded-links))]
    (when
      (array-ref observed 0).has-decls
      (let
        [inputs : SourceToolLinkInputs
          (source-tool-link-inputs-merge-with
            (& (array-ref observed 0).inputs)
            (& (clone-source-tool-link-inputs link-inputs))
            true)]
        (set! (deref link-inputs) inputs)))
    lowered))

(define (source-tool-path-separator? [c : char])
  (:cold) : bool
  (or (= c '/') (= c '\\')))

(define (source-tool-fs-path-join [left : (& left str)] [right : String])
  (:cold) : String
  (fs.path-join left (& right)))

(define (source-tool-fs-basename [path : (& path str)])
  (:cold) : String
  (fs.basename path))

(define (source-tool-try-file-exists? [path : (& path str)])
  (:cold) : io.ResultIoBool
  (io.try-file-exists? path))

(define (source-tool-try-remove-file-if-exists [path : (& path str)])
  (:cold) : io.ResultIoUnit
  (fs.try-remove-file-if-exists path))

(define (source-tool-try-remove-dir-if-exists [path : (& path str)])
  (:cold) : io.ResultIoUnit
  (fs.try-remove-dir-if-exists path))

(define (source-tool-stderr-write [text : String])
  (:cold) : unit
  (if (events.machine?)
    (events.write-progress (& text))
    (io.stderr-write (byte_buf.str-as-bytes (& text)))))

(define (source-tool-replace-extension
  [input-path : String]
  [extension : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length input-path)]
    [last-dot : i64 -1]
    [last-sep : i64 -1]
    (for [i (iterator.range 0 n)]
      (let
        [c : char (string.string-ref input-path i)]
        (if (= c '.')
          (set! last-dot i)
          (set! last-dot last-dot))
        (if (source-tool-path-separator? c)
          (set! last-sep i)
          (set! last-sep last-sep))))
    (if (> last-dot last-sep)
      (str_cat.str-cat (string.substring input-path 0 last-dot) extension)
      (str_cat.str-cat input-path extension))))

(define (source-tool-default-output
  [source : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match target
    [(Linux) (source-tool-replace-extension source "")]
    [(Windows) (source-tool-replace-extension source ".exe")]))

(define (source-tool-object-extension [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match target
    [(Linux) "o"]
    [(Windows) "obj"]))

(define (source-tool-executable-extension
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match target
    [(Linux) ""]
    [(Windows) ".exe"]))

(define (source-tool-artifact-stem [source : (& source str)])
  (:cold) : String
  (source-tool-replace-extension (source-tool-fs-basename source) ""))

(define (source-tool-create-temp-dir [prefix : String])
  (:cold) : ResultSourceToolString
  (match (fs.try-create-temp-dir-in
    (& (load.compiler-load-invocation-temp-root))
    (& prefix))
    [(OkIoString path) (Ok path)]
    [(ErrIoString error) (Err (io.error-message error))]))

(define (source-tool-emit-assembly
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [cfgs : sym_i64_env.SymI64Env]
  [lint : SourceToolLint]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : mir_obj.ResultMirObjectEmit
  ;; One source-tool compile is one job: it owns a pooled driver state,
  ;; reports one compile-profile `total` row on every exit, and releases its
  ;; frontend/surface arenas before assembling and linking.
  (let
    [home : arena.Arena (arena.current)]
    [cfg-snapshot : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    [scope : compiler_driver_core.CompilerDriverPackageRuntimeScope
      (compiler_driver_core.compiler-driver-package-runtime-scope-new home)]
    [result : mir_obj.ResultMirObjectEmit
      (compiler_driver_core.compiler-driver-profile-total
        (compiler_driver_core.compiler-driver-state-profile (& scope.state))
        (source-tool-emit-assembly-for-job
          (& scope.state)
          source
          target
          stdlib-roots
          opt-level
          mode
          (cfg_core.compiler-cfg-snapshot-to-env (& cfg-snapshot))
          lint
          link-inputs))]
    (compiler_driver_core.compiler-driver-package-runtime-scope-release! scope)
    result))

(define (source-tool-emit-assembly-for-job
  [state : (& compiler_driver_core.CompilerDriverState)]
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [cfgs : sym_i64_env.SymI64Env]
  [lint : SourceToolLint]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : mir_obj.ResultMirObjectEmit
  (let
    [telemetry-source : String
      (if (events.compiler-telemetry?)
        (string.copy (& source))
        "")]
    [observing : compiler_check_core.CompilerCheckObserverState
      (compiler_check_core.compiler-check-observer-begin!
        (compiler_driver_core.compiler-driver-state-typecheck state)
        (match (& lint)
          [(Observed observer _ _) observer]
          [(SourceToolLint.Disabled)
            compiler_check_core.CompilerCheckObserver.Unobserved]))]
    [lowered : compiler_driver_core.ResultCompilerDriverLowered
      (source-tool-lower-source
        state
        (& source)
        target
        stdlib-roots
        opt-level
        mode
        cfgs
        link-inputs
        (& observing))]
    [_observed : unit
      (compiler_check_core.compiler-check-observer-finish! observing)]
    ;; The lint result of the production check: warnings are printed, and a
    ;; denied result stops the build before any assembly is emitted.
    [verdict : ResultSourceToolString
      (match lint
        [(Observed _ context report) (report context)]
        [(SourceToolLint.Disabled) (Ok "")])]
    [failed : bool
      (match (& lowered)
        [(Ok _ _ _ _ _ _ _) false]
        [(Err _ _) true])]
    ;; Lint findings follow the check's diagnostics, as `typelisp check`
    ;; orders them.
    [report : ResultSourceToolString
      (match verdict
        [(Ok rendered)
          (if failed
            (Err rendered)
            (begin
              (source-tool-report-lint rendered)
              (Ok "")))]
        [(Err rendered) (Err rendered)])]
    (match report
      [(Ok _) unit]
      [(Err rendered)
        (match lowered
          [(Ok _ _ _ _ _ _ lower-state)
            (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
              lower-state)
            (compiler_driver_core.compiler-driver-restore-frontend-return-arena!)
            (return (Err rendered))]
          [(Err diag advisories)
            (compiler_driver_core.compiler-driver-print-advisories
              (& advisories))
            (compiler_driver_core.compiler-driver-restore-frontend-return-arena!)
            (return
              (Err
                (str_cat.str-cat
                  (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                    (deref diag))
                  rendered)))])])
    (match (compiler_driver_core.compiler-driver-emit-lowered-result
      (compiler_driver_core.CompilerDriverOutputRoute.MirObject)
      (& source)
      lowered
      target
      true
      mode
      opt-level
      true
      (source-tool-linux-crt-entry? target link-inputs)
      (source-tool-link-inputs-empty? link-inputs))
      [(Emitted (MirObject unit-out) advisories)
        (compiler_driver_core.compiler-driver-print-advisories (& advisories))
        (events.compiler-cache-lookup!
          "prebuilt-stdlib"
          (& telemetry-source)
          (compiler_driver_core.compiler-driver-last-hydrated-stdlib?))
        (Ok unit-out)]
      [(Emitted (Err diag) advisories)
        (compiler_driver_core.compiler-driver-print-advisories (& advisories))
        (Err
          (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
            (deref diag)))]
      [_ (io.panic "build: unexpected mir object emit result")])))

(define (source-tool-noexecstack-note)
  (:cold) : String
  "
    .section .note.GNU-stack,\"\",@progbits
")

(define (source-tool-augment-assembly-for-target
  [asm : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (let
    [haystack : String asm]
    [needle : String ".note.GNU-stack"]
    (if (be_facts.compiler-backend-target-linux? target)
      (if (string.contains (& haystack) (& needle))
        haystack
        (str_cat.str-cat haystack (source-tool-noexecstack-note)))
      haystack)))

(define (source-tool-write-file
  [path : (& path str)]
  [contents : (& contents str)]
  [context : String])
  (:cold) : SourceToolCommandStatus
  (match (io.try-write-file path (byte_buf.str-as-bytes contents))
    [(OkIoUnit) Ok]
    [(ErrIoUnit error)
      (Err (str_cat.str-cat context ": " (io.error-message error)))]))

(define (source-tool-forward-output [output : (& output process.ProcessOutput)])
  (:cold) : unit
  (cli_option.cli-tool-write-report (process.output-stdout output))
  (source-tool-stderr-write (process.output-stderr output)))

;; The library a linker reported missing in `line`, or "": GNU ld's
;; `cannot find -lNAME`, lld's `unable to find library -lNAME`, and link.exe's
;; LNK1181 `cannot open input file 'NAME.lib'`.
(define (source-tool-missing-library-in-line [line : (& line str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length line)]
    [gnu : i64
      (backend.compiler-backend-string-find-from line "cannot find -l" 0)]
    [lld : i64
      (backend.compiler-backend-string-find-from
        line
        "unable to find library -l"
        0)]
    [msvc : i64
      (backend.compiler-backend-string-find-from
        line
        "cannot open input file '"
        0)]
    [start : i64
      (cond
        [(>= gnu 0) (+ gnu 14)]
        [(>= lld 0) (+ lld 25)]
        [(>= msvc 0) (+ msvc 24)]
        [else -1])]
    [end : i64 start]
    (if (< start 0)
      ""
      (begin
        (while (and
          (< end n)
          (not (= (string.string-ref line end) ':'))
          (not (= (string.string-ref line end) '\''))
          (not (= (string.string-ref line end) ' ')))
          (+= end 1))
        (let
          [name : String (string.substring line start (- end start))]
          (if (and
            (>= msvc 0)
            (< gnu 0)
            (< lld 0)
            (> (string.string-length name) 4)
            (string.is-string-prefix-at
              (& name)
              ".lib"
              (- (string.string-length name) 4)))
            (string.substring (& name) 0 (- (string.string-length name) 4))
            name))))))

;; POSIX-shell single quoting, so a search path prints unambiguously.
(define (source-tool-quote [value : (& value str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length value)]
    [out : String "'"]
    (for [index (iterator.range 0 n)]
      (let
        [c : char (string.string-ref value index)]
        (set!
          out
          (if (= c '\'')
            (str_cat.str-cat out "'\\''")
            (str_cat.str-cat out (string.substring value index 1))))))
    (str_cat.str-cat out "'")))

;; For each library the linker reported missing, the declarations that
;; requested it and the search paths it was looked for in.
(define (source-tool-link-failure-notes
  [stderr : (& stderr str)]
  [inputs : (& inputs SourceToolLinkInputs)])
  (:cold) : String
  (let
    [origins : SourceToolLinkOrigins (source-tool-link-inputs-origins inputs)]
    [dirs : process.ProcessStringList
      (source-tool-link-inputs-search-dirs inputs)]
    [n : i64 (string.string-length stderr)]
    [line-start : i64 0]
    [out : String ""]
    (while (< line-start n)
      (let
        [newline : i64 (string.index-of-byte stderr line-start 10)]
        [line-end : i64
          (if (< newline 0)
            n
            newline)]
        [line : String
          (string.substring stderr line-start (- line-end line-start))]
        [name : String (source-tool-missing-library-in-line (& line))]
        [named : bool false]
        (unless
          (= (string.string-length name) 0)
          (for [origin-index
            (iterator.range 0 (process.args-count origins.kinds))]
            (when
              (and
                (string.eq
                  (process.args-ref origins.kinds origin-index)
                  "library")
                (string.eq
                  (process.args-ref origins.values origin-index)
                  (owned_view.compiler-owned-shared-view name)))
              (set!
                out
                (str_cat.str-cat
                  out
                  "\nnote: native library `"
                  (owned_view.compiler-owned-shared-view name)
                  "` is required by "
                  (process.args-ref origins.declared-by origin-index)))
              (set! named true)))
          (if named
            (let
              [searched : String ""]
              (for [dir-index (iterator.range 0 (process.args-count dirs))]
                (set!
                  searched
                  (str_cat.str-cat
                    searched
                    " "
                    (let
                      [dir : String (process.args-ref dirs dir-index)]
                      (source-tool-quote (& dir))))))
              (set!
                out
                (str_cat.str-cat
                  out
                  "\nnote: search paths:"
                  (if (= (string.string-length searched) 0)
                    " none besides the linker's defaults"
                    (str_cat.str-cat searched " and the linker's defaults")))))
            unit))
        (set! line-start (+ line-end 1))))
    out))

(define (source-tool-native-event!
  [role : (& str)]
  [target : be_state.CompilerBackendTarget]
  [tool : (& str)]
  [status : i64]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "native-tool")]
        (events.string-field (&mut out) "role" role)
        (events.string-field
          (&mut out)
          "target"
          (& (source-tool-target-name target)))
        (events.string-field (&mut out) "tool" tool)
        (events.field (&mut out) "exit_code")
        (events.append
          (&mut out)
          (if (< status 0)
            "null"
            (string.int->string status)))
        (events.finish-record! out)))))

(define (source-tool-link-plan!
  [target : be_state.CompilerBackendTarget]
  [origins : (& SourceToolLinkOrigins)]
  [host-reason : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "link-plan")]
        (events.string-field
          (&mut out)
          "target"
          (& (source-tool-target-name target)))
        (unless
          (string.eq host-reason "")
          (events.string-field (&mut out) "external_reason" host-reason))
        (events.field (&mut out) "inputs")
        (events.append (&mut out) "[")
        (for [index (iterator.range 0 (process.args-count (& origins.kinds)))]
          (when (> index 0) (events.append (&mut out) ","))
          (events.append (&mut out) "{\"kind\":")
          (events.json-quote
            (&mut out)
            (& (process.args-ref (& origins.kinds) index)))
          (events.string-field
            (&mut out)
            "value"
            (& (process.args-ref (& origins.values) index)))
          (events.string-field
            (&mut out)
            "declared_by"
            (& (process.args-ref (& origins.declared-by) index)))
          (events.append (&mut out) "}"))
        (events.append (&mut out) "]")
        (events.finish-record! out)))))

(defenum SourceToolRole
  (Linker)
  (Archiver))

;; Run `command`; a failed linker names the declarations behind the libraries
;; it could not find (source-tool-link-failure-notes).
;; Poll the contained child between cancellation queries. A timeout moves the
;; live authority into the result, so each round owns exactly one child.
(define (source-tool-await-cancellable
  [child : (&mut process.ProcessChild)]
  [mask : i64]
  [cancelled? : (-> i64 bool)])
  (:cold) : SourceToolCancellableOutcome
  (match (process.wait-for child source-tool-cancel-poll-ms)
    [(ProcessWaitReady output) (ToolFinished (OkProcessOutput output))]
    [(ProcessWaitErr error) (ToolFinished (ErrProcessOutput error))]
    [(ProcessWaitTimeout running)
      (with
        ([pending running process.cleanup-process-child])
        (if (cancelled? mask)
          (match (process.terminate-and-wait (&mut pending))
            [(OkProcessOutput _) (ToolInterrupted)]
            [(ErrProcessOutput error) (ToolFinished (ErrProcessOutput error))])
          (source-tool-await-cancellable (&mut pending) mask cancelled?)))]))

;; Inside a cancel scope the tool runs in an owned process group or Job, so
;; reaping it also stops descendants such as `cc`'s linker. A host without
;; contained children keeps the uncancellable run.
(define (source-tool-run-output
  [command : process.ProcessCommand]
  [cancel : (& SourceToolCancel)])
  (:cold) : SourceToolCancellableOutcome
  (match cancel
    [(NoCancel) (ToolFinished (process.output command))]
    [(Cancel mask cancelled?)
      (match (process.start-contained
        (process.clone-process-command (& command)))
        [(OkProcessChild started)
          (with
            ([child started process.cleanup-process-child])
            (source-tool-await-cancellable (&mut child) mask cancelled?))]
        [(ErrProcessChild (ProcessUnsupported _))
          (ToolFinished (process.output command))]
        [(ErrProcessChild error) (ToolFinished (ErrProcessOutput error))])]))

(define (source-tool-run-command-for
  [tools : (& native_tools.SourceToolBindings)]
  [role : SourceToolRole]
  [target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand]
  [link-inputs : SourceToolLinkInputs]
  [cancel : (& SourceToolCancel)])
  (:cold) : SourceToolCommandStatus
  (let
    [role-name : String
      (match role
        [(Linker) "linker"]
        [(Archiver) "archiver"])]
    [failure-name : String
      (if (and
        (match role
          [(Archiver) true]
          [_ false])
        (match target
          [(Linux) true]
          [_ false]))
        "archiver (deterministic Linux archives require rcsD support; use GNU ar or llvm-ar)"
        (string.copy (& role-name)))]
    [tool : String (process.command-executable command)]
    [command-to-run : process.ProcessCommand
      (source-tool-execution-command tools command)]
    (match (match (source-tool-run-output command-to-run cancel)
      [(ToolFinished result) result]
      [(ToolInterrupted)
        (source-tool-native-event! (& role-name) target (& tool) -1)
        (return (Err (string.copy (& source-tool-interrupted-message))))])
      [(OkProcessOutput output)
        (source-tool-native-event!
          (& role-name)
          target
          (& tool)
          (process.output-status output))
        (source-tool-forward-output output)
        (if (process.success? output)
          Ok
          (let
            [status : String
              (string.int->string (process.output-status output))]
            [notes : String
              (if (events.machine?)
                ""
                (let
                  [stderr : String (process.output-stderr output)]
                  (source-tool-link-failure-notes (& stderr) (& link-inputs))))]
            (Err
              (match role
                [(Linker)
                  (str_cat.str-cat
                    (source-tool-host-link-error
                      (LinkHostFailed)
                      target
                      (str_cat.str-cat "'" tool "' exited with status " status))
                    notes)]
                [(Archiver)
                  (str_cat.str-cat
                    "Error: "
                    failure-name
                    " '"
                    tool
                    "' failed for target "
                    (source-tool-target-name target)
                    " with status "
                    status
                    notes)]))))]
      [(ErrProcessOutput error)
        (source-tool-native-event! (& role-name) target (& tool) -1)
        (Err
          (match role
            [(Linker)
              (source-tool-host-link-error
                (LinkHostUnavailable)
                target
                (str_cat.str-cat "'" tool "': " (process.error-message error)))]
            [(Archiver)
              (str_cat.str-cat
                "Error: failed to run "
                failure-name
                " '"
                tool
                "' for target "
                (source-tool-target-name target)
                ": "
                (process.error-message error))]))])))

;; The host tool's name, status and error text stay in the note.
(define (source-tool-host-link-error
  [kind : cdiag.CompilerLinkKind]
  [target : be_state.CompilerBackendTarget]
  [detail : String])
  (:cold) : String
  (cdiag.compiler-diagnostic-link
    kind
    (&
      (str_cat.str-cat
        (match kind
          [(LinkHostUnavailable) "cannot start the host linker for target "]
          [_ "host linker failed for target "])
        (source-tool-target-name target)))
    (& detail)))

;; A pure linker failure as a coded diagnostic. Capacity and the other
;; invariant kinds keep their uncoded text: they are not fixable in the source.
(define (source-tool-static-link-error
  [linker : (& str)]
  [failure : (& link_graph.Failure)])
  (:cold) : String
  (match (& failure.kind)
    [(UndefinedSymbol)
      (cdiag.compiler-diagnostic-link
        (LinkUndefinedSymbol)
        (& failure.message)
        "")]
    [(DuplicateSymbol)
      (cdiag.compiler-diagnostic-link
        (LinkDuplicateSymbol)
        (& failure.message)
        "")]
    [(OutputWrite)
      (source-tool-output-write-error (string.copy (& failure.message)))]
    [_
      (str_cat.str-cat
        "Error: "
        (string.copy linker)
        ": "
        (string.copy (& failure.message)))]))

(define (source-tool-output-write-error [detail : String])
  (:cold) : String
  (cdiag.compiler-diagnostic-link
    (LinkOutputWrite)
    "cannot write the linked output"
    (& detail)))

(define (source-tool-command-for-target
  [_target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand])
  (:cold) : process.ProcessCommand
  command)

(define (source-tool-execution-command
  [tools : (& native_tools.SourceToolBindings)]
  [command : process.ProcessCommand]) : process.ProcessCommand
  (let
    [local : process.ProcessEnvList (process.command-env (& command))]
    [rows : process.ProcessEnvList local]
    [unsets : process.ProcessStringList (process.args-empty)]
    (when (process.command-env-exact? (& command)) (return command))
    (for [index (iterator.range 0 (process.env-count (& tools.inherited-env)))]
      (let
        [name : String (process.env-name-ref (& tools.inherited-env) index)]
        (match (native_tools.inherited-value (& rows) (& name))
          [(EnvSomeString _) unit]
          [EnvNoString
            (set!
              rows
              (process.env-cons
                name
                (process.env-value-ref (& tools.inherited-env) index)
                rows))])))
    (let
      [names : (Array String 8) (native_tools.inherited-names)]
      (for [index (iterator.range 0 (array-length names))]
        (let
          [name : (& names str) (& (array-ref names index))]
          (match (native_tools.inherited-value (& rows) name)
            [EnvNoString
              (set! unsets (source-tool-args-append unsets (& name)))]
            [_ unit]))))
    (process.command-with-env-unsets
      (process.command-with-env-list command rows)
      unsets)))

;; Map every entry of `items` to `prefix` + entry + `suffix`, preserving argv
;; order.
(define (source-tool-decorated-args
  [items : process.ProcessStringList]
  [prefix : String]
  [suffix : String]
  [index : i64])
  (:cold) : process.ProcessStringList
  (if (>= index (process.args-count items))
    (process.args-empty)
    (process.args-cons
      (str_cat.str-cat
        (owned_view.compiler-owned-shared-view prefix)
        (process.args-ref items index)
        (owned_view.compiler-owned-shared-view suffix))
      (source-tool-decorated-args items prefix suffix (+ index 1)))))

;; The GNU driver arguments of the native inputs, as `typelisp metadata`
;; reports them for an external link.
(define (source-tool-link-inputs-linux-args [inputs : (& SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (let
    [archives : process.ProcessStringList
      (source-tool-link-inputs-archives inputs)]
    [grouped? : bool (> (process.args-count archives) 0)]
    [inputs-in-order : process.ProcessStringList
      (process.args-append
        (source-tool-decorated-args
          (source-tool-link-inputs-libs inputs)
          "-l"
          ""
          0)
        (process.args-append (source-tool-link-inputs-raw-args inputs) archives))]
    (process.args-append
      (source-tool-decorated-args
        (source-tool-link-inputs-search-dirs inputs)
        "-L"
        ""
        0)
      (if grouped?
        (process.args-cons
          "-Wl,--start-group"
          (process.args-append
            inputs-in-order
            (process.args-single "-Wl,--end-group")))
        inputs-in-order))))

;; The freestanding host link is a validated external_link_plan (#7422) with
;; exact environment. With `verify?` its tool is sealed and its inputs
;; rechecked immediately before the spawn; without, the command is rendered
;; for a transcript only and nothing is read. A C-runtime link never reaches
;; here: it is the internal dynamic link (`build_native_dynamic_link`).
(define (source-tool-linux-link-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : (& SourceToolLinkInputs)]
  [verify? : bool])
  (:cold) : ResultSourceToolCommand
  (match (if verify?
    (external_exec.freestanding-command
      (& (process.command-executable (& tools.linker)))
      (& (process.command-env (& tools.linker)))
      (& obj-path)
      (& (source-tool-link-inputs-archives link-inputs))
      (& bin-path))
    (external_exec.freestanding-transcript-command
      (& (process.command-executable (& tools.linker)))
      (& (process.command-env (& tools.linker)))
      (& obj-path)
      (& (source-tool-link-inputs-archives link-inputs))
      (& bin-path)))
    [(external_exec.ExternalHostReady command) (Ok command)]
    [(external_exec.ExternalHostRejected why)
      (Err (str_cat.str-cat "Error: external link plan rejected: " why))]))

(define (source-tool-linker-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : (& SourceToolLinkInputs)])
  (:cold) : ResultSourceToolCommand
  (source-tool-linux-link-command tools obj-path bin-path link-inputs false))

;; Freestanding Win32: no CRT (no vcruntime140/ucrt/msvcrt) and only the
;; audited kernel32 plus ntdll system boundary.
;; The backend emits its own entry (_tl_start) plus kernel32-backed shims for the
;; CRT-ABI symbols the runtime/stdlib reference. Stdlib random seeding uses
;; kernel32 FFI only, so no advapi32; no COM (ole32/oleaut32) is needed either.
;; The import libraries the Windows runtime binding table names, in first-use
;; order (#8318): kernel32.lib, then ntdll.lib.
(define (source-tool-windows-link-libs)
  (:cold) : process.ProcessStringList
  (let
    [providers : (__tl_dyn-array String)
      (runtime_bindings.compiler-runtime-binding-providers "windows-x86_64")]
    [libs : process.ProcessStringList (process.args-empty)]
    [index : i64 (- (array-length providers) 1)]
    (while (>= index 0)
      (set!
        libs
        (process.args-cons (string.copy (& (array-ref providers index))) libs))
      (-= index 1))
    libs))

;; Keep the historical 256 MiB PE reserve used by the native-link scripts. The
;; freestanding entry now uses this stack only for bounded argv/fiber bootstrap;
;; `main`, including a self-hosted compiler, runs on the runtime-owned 1 GiB
;; fiber stack and no longer depends on this linker setting for correctness.
(define (source-tool-windows-stack-reserve-arg)
  (:cold) : String
  (str_cat.str-cat
    "/STACK:"
    (string.int->string runtime_bindings.windows-stack-reserve)))

;; `link.exe` resolves a symbol from any library on the command line, so the
;; archives need no group.
(define (source-tool-link-inputs-windows-args
  [inputs : (& SourceToolLinkInputs)])
  (:cold) : process.ProcessStringList
  (process.args-append
    (source-tool-decorated-args
      (source-tool-link-inputs-search-dirs inputs)
      "/LIBPATH:"
      ""
      0)
    (process.args-append
      (source-tool-decorated-args
        (source-tool-link-inputs-libs inputs)
        ""
        ".lib"
        0)
      (process.args-append
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-link-inputs-archives inputs)))))

;; A Windows debug image and its PDB share a directory and a stem.
(define (source-tool-pdb-path [bin-path : (& str)])
  (:cold) : String
  (source-tool-replace-extension (string.copy bin-path) ".pdb"))

;; The host linker takes the internal linker's default manifest as a compiled
;; `.res` file beside the object, so both routes embed the same RT_MANIFEST.
(define (source-tool-windows-manifest-path [obj-path : (& str)])
  (:cold) : String
  (str_cat.str-cat (string.copy obj-path) ".manifest.res"))

(define (source-tool-windows-linker-args
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool]
  [pdb-name : String])
  (:cold) : process.ProcessStringList
  (let
    [manifest : String (source-tool-windows-manifest-path (& obj-path))]
    [args : process.ProcessStringList
      (process.args-cons
        obj-path
        (process.args-cons
          manifest
          (process.args-cons
            (str_cat.str-cat "/OUT:" bin-path)
            (process.args-cons
              "/SUBSYSTEM:CONSOLE"
              (process.args-cons
                (str_cat.str-cat
                  "/ENTRY:"
                  (string.copy (& runtime_bindings.windows-process-entry)))
                (process.args-cons
                  "/NODEFAULTLIB"
                  (process.args-cons
                    "/DYNAMICBASE:NO"
                    (process.args-cons
                      (source-tool-windows-stack-reserve-arg)
                      (process.args-append
                        (source-tool-link-inputs-windows-args (& link-inputs))
                        (source-tool-windows-link-libs))))))))))]
    (process.args-cons
      "/NOLOGO"
      ;; The image timestamp and debug GUID derive from the inputs, so linking
      ;; the same objects again produces the same bytes.
      (process.args-cons
        "/Brepro"
        (process.args-cons
          "/OPT:REF"
          ;; The PDB is written beside the image under the image's stem; the
          ;; image names it by its published basename.
          (if debug?
            (process.args-cons
              "/DEBUG"
              (process.args-cons (str_cat.str-cat "/PDBALTPATH:" pdb-name) args))
            args))))))

(define (source-tool-windows-linker-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool]
  [pdb-name : String])
  (:cold) : ResultSourceToolCommand
  (Ok
    (source-tool-bind-command
      (& tools.linker)
      (source-tool-windows-linker-args
        obj-path
        bin-path
        link-inputs
        debug?
        pdb-name))))

(define (source-tool-archiver-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (source-tool-bind-command
    (& tools.archiver)
    (process.args-cons
      "rcsD"
      (process.args-cons archive-path (process.args-single obj-path)))))

(define (source-tool-windows-msvc-archiver-args
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (process.args-cons
    "/NOLOGO"
    (process.args-cons
      "/Brepro"
      (process.args-cons
        (str_cat.str-cat "/OUT:" archive-path)
        (process.args-single obj-path)))))

(define (source-tool-windows-llvm-archiver-args
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (process.args-cons
    "--format=coff"
    (process.args-cons
      "rcsD"
      (process.args-cons archive-path (process.args-single obj-path)))))

(define (source-tool-ascii-fold-char [c : char])
  (:cold) : char
  (if (and (>= c 'A') (<= c 'Z'))
    (cast (+ (cast c : i64) 32) : char)
    c))

(define (source-tool-ascii-case-eq [left : (& left str)] [right : String])
  (:cold) : bool
  (let
    [left-n : i64 (string.string-length left)]
    [right-n : i64 (string.string-length right)]
    [i : i64 0]
    [same : bool (= left-n right-n)]
    (while (and same (< i left-n))
      (if (=
        (source-tool-ascii-fold-char (string.string-ref left i))
        (source-tool-ascii-fold-char (string.string-ref right i)))
        unit
        (set! same false))
      (+= i 1))
    same))

(define (source-tool-windows-llvm-archiver-name? [command : (& command str)])
  (:cold) : bool
  (let
    [basename : String (source-tool-fs-basename command)]
    (or
      (source-tool-ascii-case-eq basename "llvm-ar")
      (source-tool-ascii-case-eq basename "llvm-ar.exe"))))

(define (source-tool-windows-msvc-archiver-name? [command : (& command str)])
  (:cold) : bool
  (let
    [basename : String (source-tool-fs-basename command)]
    (or
      (source-tool-ascii-case-eq basename "lib")
      (source-tool-ascii-case-eq basename "lib.exe"))))

(define (source-tool-bind-command
  [binding : (& process.ProcessCommand)]
  [args : process.ProcessStringList]) : process.ProcessCommand
  (process.command-with-env-list
    (process.command (process.command-executable binding) args)
    (process.command-env binding)))

(define (source-tool-windows-archiver-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (let
    [command : String (process.command-executable (& tools.archiver))]
    (cond
      [(source-tool-windows-llvm-archiver-name? (& command))
        (Ok
          (source-tool-bind-command
            (& tools.archiver)
            (source-tool-windows-llvm-archiver-args obj-path archive-path)))]
      [(source-tool-windows-msvc-archiver-name? (& command))
        (Ok
          (source-tool-bind-command
            (& tools.archiver)
            (source-tool-windows-msvc-archiver-args obj-path archive-path)))]
      [else
        (Err
          "TYPELISP_WINDOWS_LIB must resolve to llvm-ar(.exe) or MSVC lib(.exe); deterministic Windows archives require llvm-ar --format=coff rcsD or lib.exe /Brepro")])))

(define (source-tool-clean-temp-step
  [first : SourceToolCommandStatus]
  [path : (& path str)]
  [removed : io.ResultIoUnit])
  (:cold) : SourceToolCommandStatus
  (match first
    [(Err message) (Err message)]
    [(Ok)
      (match removed
        [(OkIoUnit) (Ok)]
        [(ErrIoUnit error)
          (Err
            (str_cat.str-cat
              "failed to remove temporary path '"
              (string.copy path)
              "': "
              (io.error-message error)))])]))

;; Attempt every removal in order and keep the first failure.
(define (source-tool-clean-temp
  [temp-dir : String]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [remove-bin : bool])
  (:cold) : SourceToolCommandStatus
  (let
    [status : SourceToolCommandStatus
      (source-tool-clean-temp-step
        (Ok)
        (& asm-path)
        (source-tool-try-remove-file-if-exists asm-path))]
    (set!
      status
      (source-tool-clean-temp-step
        status
        (& obj-path)
        (source-tool-try-remove-file-if-exists obj-path)))
    ;; A Windows debug link writes its PDB beside the image.
    (when
      remove-bin
      (let
        [pdb : String (source-tool-pdb-path (& bin-path))]
        (set!
          status
          (source-tool-clean-temp-step
            status
            (& pdb)
            (source-tool-try-remove-file-if-exists pdb)))
        (set!
          status
          (source-tool-clean-temp-step
            status
            (& bin-path)
            (source-tool-try-remove-file-if-exists bin-path)))))
    (source-tool-clean-temp-step
      status
      (& temp-dir)
      (source-tool-try-remove-dir-if-exists temp-dir))))

;; The exit status after temporary cleanup. A cleanup failure after success is
;; reported and fails the command; after a failure, the command's status wins.
(define (source-tool-temp-cleanup-status
  [status : i64]
  [cleanup : SourceToolCommandStatus])
  (:cold) : i64
  (match cleanup
    [(Ok) status]
    [(Err message)
      (if (= status 0)
        (begin
          (events.report-error message)
          1)
        ;; First error wins: the cleanup failure is secondary.
        status)]))

(define (source-tool-assemble-text
  [target : be_state.CompilerBackendTarget]
  [asm-path : (& asm-path str)]
  [obj-path : (& obj-path str)]
  [asm : (& asm str)]) : SourceToolCommandStatus
  (let
    [result : ResultSourceToolString
      (match target
        [(Linux)
          (match (linux_asm.assemble-linux-x64 asm)
            [(Ok object) (Ok object)]
            [(Err reason) (Err reason)])]
        [(Windows)
          (match (windows_asm.assemble-windows-x64 asm)
            [(Ok object) (Ok object)]
            [(Err reason) (Err reason)])])]
    (match result
      [(Err message)
        (Err
          (cdiag.compiler-diagnostic-render-tool-source
            (&
              (cdiag.compiler-diagnostic-object-assembly
                (string.copy asm-path)
                (source-tool-target-name target)
                message))))]
      [(Ok object)
        (source-tool-write-file
          obj-path
          (& object)
          (cdiag.compiler-diagnostic-tool-message
            (ToolWrite)
            (& (str_cat.str-cat "cannot write object " (string.copy obj-path)))))])))

(define (source-tool-assemble
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String])
  (:cold) : SourceToolCommandStatus
  ;; Assembly input and serialized object belong to this write, including
  ;; when a caller links many programs in one compiler process.
  (with-scratch
    (match (io.try-read-file (& asm-path))
      [(ErrIoBytes error)
        (Err
          (str_cat.str-cat
            (cdiag.compiler-diagnostic-tool-message
              (ToolRead)
              "cannot read assembly ")
            asm-path
            ": "
            (io.error-message error)))]
      [(OkIoBytes contents)
        (let
          [bytes (byte_buf.as-bytes (& contents))]
          [asm : String
            (unsafe
              (string-from-bytes
                (byte_buf.bytes-data bytes)
                (byte_buf.bytes-length bytes)))]
          (source-tool-assemble-text target (& asm-path) (& obj-path) (& asm)))])))

(define (source-tool-package-archive?
  [origins : (& SourceToolLinkOrigins)]
  [archive : (& str)]) : bool
  (for [i (iterator.range 0 (process.args-count origins.kinds))]
    (let
      [kind : String (process.args-ref origins.kinds i)]
      [value : String (process.args-ref origins.values i)]
      (when
        (and (string.eq (& kind) "archive") (string.eq (& value) archive))
        (return true))))
  false)

(define (source-tool-static-elf?
  [target : be_state.CompilerBackendTarget]
  [inputs : (& SourceToolLinkInputs)])
  (:cold) : bool
  (and
    (match target
      [(Linux) true]
      [(Windows) false])
    (not (source-tool-linux-crt-entry? target inputs))
    (let
      [count : i64 (process.args-count inputs.archives)]
      (or
        (= count 0)
        (and
          (= count 1)
          (let
            [archive : String (process.args-ref inputs.archives 0)]
            [hydrated : String
              (compiler_driver_core.compiler-driver-last-hydrated-archive-path)]
            (or
              (and
                (compiler_driver_core.compiler-driver-last-hydrated-stdlib?)
                (string.eq (& archive) (& hydrated)))
              ;; Cross-host ELF linking can consume one package graph archive.
              ;; The ELF linker admits a single indexed GNU archive.
              (and
                (fs.windows?)
                (source-tool-package-archive? (& inputs.origins) (& archive))))))))))

;; `<name>.lib` in the build's working directory, else `<dir>/<name>.lib` in
;; the first search directory that holds it, as link.exe resolves `name.lib`
;; before /LIBPATH; "" when none does.
(define (source-tool-pe-library-path
  [inputs : (& SourceToolLinkInputs)]
  [name : (& str)]) : String
  (let
    [file : String (str_cat.str-cat (string.copy name) ".lib")]
    (for [i (iterator.range -1 (process.args-count inputs.search-dirs))]
      (let
        [path : String
          (if (< i 0)
            (string.copy (& file))
            (fs.path-join (& (process.args-ref inputs.search-dirs i)) (& file)))]
        (match (fs.try-file-kind (& path))
          [(OkFsFileKind kind)
            (when (fs.file-kind-regular? kind) (return path))]
          [_ unit])))
    ""))

;; When every native library is a COFF archive in a search directory, the
;; internal PE linker reads them ahead of the package archives, in link.exe
;; command order. Otherwise the inputs are unchanged and keep the host linker.
;; Input in those archives that the internal linker does not take returns
;; NeedsHost, so a link that the host linker completes still completes.
(define (source-tool-pe-native-inputs [inputs : (& SourceToolLinkInputs)])
  (:cold) : SourceToolLinkInputs
  (let
    [out : SourceToolLinkInputs (clone-source-tool-link-inputs inputs)]
    [archives : process.ProcessStringList (process.args-empty)]
    (when (= (process.args-count inputs.libs) 0) (return out))
    (for [i (iterator.range 0 (process.args-count inputs.libs))]
      (let
        [path : String
          (source-tool-pe-library-path
            inputs
            (& (process.args-ref inputs.libs i)))]
        (when (string.eq (& path) "") (return out))
        (set!
          archives
          (process.args-append archives (process.args-single path)))))
    (set! out.archives (process.args-append archives out.archives))
    (set! out.libs (process.args-empty))
    (set! out.search-dirs (process.args-empty))
    out))

(define (source-tool-pe-host-reason [inputs : (& SourceToolLinkInputs)]) : String
  (cond
    [(> (process.args-count inputs.libs) 0)
      (str_cat.str-cat "native library: " (process.args-ref inputs.libs 0))]
    [(> (process.args-count inputs.search-dirs) 0)
      (str_cat.str-cat
        "native search directory: "
        (process.args-ref inputs.search-dirs 0))]
    [(> (process.args-count inputs.raw-args) 0)
      (str_cat.str-cat
        "native linker argument: "
        (process.args-ref inputs.raw-args 0))]
    [else ""]))

;; Write the PDB, then its image, and compare both read-backs with the
;; linked bytes. A failure removes only the files this call created.
(define (source-tool-publish-pe-pair
  [bin-path : (& str)]
  [pdb-name : (& str)]
  [image : (& byte_buf.ByteBuf)]
  [pdb : (& byte_buf.ByteBuf)])
  (:cold) : SourceToolCommandStatus
  (let
    [pdb-path : String (source-tool-pdb-path bin-path)]
    (match (static_elf.publish (& pdb-path) (byte_buf.as-bytes pdb))
      [(Err why) (return (Err (source-tool-output-write-error why)))]
      [(Ok) unit])
    (match (static_elf.publish bin-path (byte_buf.as-bytes image))
      [(Err why)
        (fs.remove-file-status (& pdb-path))
        (return (Err (source-tool-output-write-error why)))]
      [(Ok) unit])
    (match (pe_pair.check-written bin-path (& pdb-path) pdb-name image pdb)
      [(Ok) (Ok)]
      [(Err why)
        (fs.remove-file-status bin-path)
        (fs.remove-file-status (& pdb-path))
        (Err (str_cat.str-cat "Error: static PE debug pair: " why))])))

(define (source-tool-static-pe?
  [target : be_state.CompilerBackendTarget]
  [inputs : (& SourceToolLinkInputs)]) : bool
  (and
    (be_facts.compiler-backend-target-windows? target)
    (let
      [native : SourceToolLinkInputs (source-tool-pe-native-inputs inputs)]
      [reason (source-tool-pe-host-reason (& native))]
      (string.eq (& reason) ""))))

;; `--link-explain`: the internal link's explanation, or why the host linker
;; links instead. A host route overwrites what an abandoned internal link
;; wrote, so the file never describes a link that did not produce the output.
(define (source-tool-write-link-explanation!
  [inputs : (& SourceToolLinkInputs)]
  [text : (& str)])
  (:cold) : SourceToolCommandStatus
  (if (string.eq (& inputs.explain-path) "")
    (Ok)
    (match (io.try-write-file
      (& inputs.explain-path)
      (byte_buf.str-as-bytes text))
      [(OkIoUnit) (Ok)]
      [(ErrIoUnit error) (Err (io.error-message error))])))

(define (source-tool-explaining? [inputs : (& SourceToolLinkInputs)])
  (:cold) : bool
  (not (string.eq (& inputs.explain-path) "")))

;; The static link's result once its explanation is written; a write failure
;; is an output-write failure of the link.
(define (source-tool-explained-elf
  [inputs : (& SourceToolLinkInputs)]
  [linked : static_elf.Explained])
  (:cold) : static_elf.LinkResult
  (match (source-tool-write-link-explanation! inputs (& linked.explanation))
    [(Ok) linked.result]
    [(Err why)
      (static_elf.Failed (link_graph.Failure (link_graph.OutputWrite) why))]))

(define (source-tool-explained-pe
  [inputs : (& SourceToolLinkInputs)]
  [linked : static_pe.Explained])
  (:cold) : static_pe.ResultLink
  (match (source-tool-write-link-explanation! inputs (& linked.explanation))
    [(Ok) linked.result]
    [(Err why)
      (static_pe.ResultLink.Failed
        (link_graph.Failure (link_graph.OutputWrite) why))]))

(define (source-tool-explained-pe-debug
  [inputs : (& SourceToolLinkInputs)]
  [linked : static_pe.ExplainedDebug])
  (:cold) : static_pe.ResultDebugLink
  (match (source-tool-write-link-explanation! inputs (& linked.explanation))
    [(Ok) linked.result]
    [(Err why)
      (static_pe.ResultDebugLink.Failed
        (link_graph.Failure (link_graph.OutputWrite) why))]))

(define (source-tool-explain-host-link!
  [inputs : (& SourceToolLinkInputs)]
  [why : (& str)])
  (:cold) : SourceToolCommandStatus
  (match (source-tool-write-link-explanation!
    inputs
    (&
      (str_cat.str-cat
        "link explanation v1\ninternal linker not used: "
        (string.copy why)
        "\n")))
    [(Ok) (Ok)]
    [(Err why) (Err (source-tool-output-write-error why))]))

;; A C-runtime link (`--link-lib`, `--link-search` or `--link-arg`) is the
;; internal dynamic ET_EXEC link under the sealed dyn-nonpie profile of the
;; configured C driver, which probes run in a private directory beside the
;; object (absolute: a package build names it relative to the invocation),
;; inside `cancel`. `-l` also searches the dispatch-time LIBRARY_PATH, as the
;; driver's link did.
(define (source-tool-dynamic-link!
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [obj-path : String]
  [bin-path : String]
  [inputs : (& SourceToolLinkInputs)]
  [debug? : bool]
  [cancel : (& SourceToolCancel)])
  (:cold) : SourceToolCommandStatus
  (match (native_dynamic.acquire-profile
    (& (process.command-executable (& tools.crt-linker)))
    (&
      (native_tools.compiler-invocation-path
        (& (fs.dirname (& obj-path)))
        (& tools.cwd)))
    (&
      (match cancel
        [(NoCancel) (native_dynamic.no-cancel-scope)]
        [(Cancel mask cancelled?) (native_dynamic.CancelScope mask cancelled?)])))
    [(Interrupted)
      (source-tool-native-event! "linker" target "typelisp-dynamic-elf-v1" -1)
      (Err (string.copy (& source-tool-interrupted-message)))]
    [(Err why) (source-tool-dynamic-link-failed target inputs why)]
    [(Ok sealed provenance)
      (match (native_dynamic.link!
        (& sealed)
        (& obj-path)
        (& bin-path)
        (& inputs.libs)
        (& inputs.search-dirs)
        (&
          (match (native_tools.inherited-value
            (& tools.inherited-env)
            "LIBRARY_PATH")
            [(EnvSomeString value) value]
            [EnvNoString (string.copy "")]))
        (& inputs.raw-args)
        (& inputs.archives)
        debug?)
        [(Ok)
          (source-tool-native-event!
            "linker"
            target
            "typelisp-dynamic-elf-v1"
            0)
          (source-tool-write-link-explanation!
            inputs
            (&
              (str_cat.str-cat
                "link explanation v1\ndynamic ELF link under the C driver's sealed dyn-nonpie profile\n"
                provenance
                "\n")))]
        [(Err why) (source-tool-dynamic-link-failed target inputs why)])]))

(define (source-tool-dynamic-link-failed
  [target : be_state.CompilerBackendTarget]
  [inputs : (& SourceToolLinkInputs)]
  [why : String])
  (:cold) : SourceToolCommandStatus
  (source-tool-native-event! "linker" target "typelisp-dynamic-elf-v1" 1)
  (let
    [notes : String (source-tool-link-failure-notes (& why) inputs)]
    (Err (str_cat.str-cat "Error: dynamic ELF link: " why notes))))

;; A closed build can still exceed the ELF layout budget or need a Windows
;; provider supplied by the host. Only direct MIR objects can have operands
;; selected against the internal linkers' virtual image bounds.
(defenum SourceToolLinkObject
  (:lifetimes u)
  (Staged)
  (Direct (&mut u mir_obj.MirObjectUnit) (& u str)))

(define (source-tool-prepare-host-object
  [object : (SourceToolLinkObject u)]
  [target : be_state.CompilerBackendTarget]
  [path : (& str)])
  (:cold) : SourceToolCommandStatus
  (match object
    [(Staged) (Ok)]
    [(Direct obj asm-path)
      (when
        (any? [i (iterator.range 0 obj.fn-instrs.len)]
          (>=
            (mir_obj.mir-host-addr-reg (& (array-ref obj.fn-instrs.slots i)))
            0))
        (set! obj.host-link true)
        (try (with-scratch (mir_obj.emit-obj obj target asm-path path))))
      (Ok)]))

(define (source-tool-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [object : (SourceToolLinkObject u)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool]
  [pdb-name : String]
  [external-fallback : (&mut bool)]
  [cancel : (& SourceToolCancel)])
  (:cold) : SourceToolCommandStatus
  (match target
    [(Linux)
      (source-tool-link-plan! target (& link-inputs.origins) "")
      (when
        (source-tool-linux-crt-entry? target (& link-inputs))
        (return
          (source-tool-dynamic-link!
            tools
            target
            obj-path
            bin-path
            (& link-inputs)
            debug?
            cancel)))
      (let
        [capacity : String ""]
        (when
          (source-tool-static-elf? target (& link-inputs))
          (let
            [archive : String
              (if (= (process.args-count link-inputs.archives) 1)
                (process.args-ref link-inputs.archives 0)
                "")]
            (match (with-scratch
              (source-tool-explained-elf
                (& link-inputs)
                (static_elf.link-with-debug-sections
                  (& obj-path)
                  (& archive)
                  (& bin-path)
                  (static_elf.compiler-link-origins)
                  (if debug?
                    (static_elf.RequireDwarf)
                    (static_elf.Preserve))
                  (source-tool-explaining? (& link-inputs)))))
              [(Linked)
                (source-tool-native-event!
                  "linker"
                  target
                  "typelisp-static-elf-v1"
                  0)
                (return (Ok))]
              [(Failed failure)
                ;; Past its capacity the static linker yields to the host
                ;; linker, except for a debug link.
                (when
                  (or
                    debug?
                    (match (& failure.kind)
                      [(Capacity) false]
                      [_ true]))
                  (source-tool-native-event!
                    "linker"
                    target
                    "typelisp-static-elf-v1"
                    1)
                  (return
                    (Err
                      (source-tool-static-link-error
                        "static ELF link"
                        (& failure)))))
                (set! capacity failure.message)
                (set! (deref external-fallback) true)])))
        (try (source-tool-prepare-host-object object target (& obj-path)))
        (try
          (source-tool-explain-host-link!
            (& link-inputs)
            (&
              (cond
                [(not (string.eq (& capacity) "")) (string.copy (& capacity))]
                [else "the link has archives the internal linker does not take"]))))
        (match (source-tool-run-command-for
          tools
          (Linker)
          target
          (try
            (source-tool-linux-link-command
              tools
              obj-path
              bin-path
              (& link-inputs)
              true))
          link-inputs
          cancel)
          [(Ok) (Ok)]
          [(Err message)
            (if (deref external-fallback)
              (Err
                (str_cat.str-cat
                  message
                  "\nnote: host linker selected after static ELF link capacity: "
                  capacity))
              (Err message))]))]
    [(Windows)
      (let
        [native : SourceToolLinkInputs
          (source-tool-pe-native-inputs (& link-inputs))]
        [reason (source-tool-pe-host-reason (& native))]
        (when
          (string.eq (& reason) "")
          (let
            [result : SourceToolCommandStatus
              (with-scratch
                (if debug?
                  (match (source-tool-explained-pe-debug
                    (& link-inputs)
                    (static_pe.link-debug
                      (& obj-path)
                      (& native.archives)
                      (& (pe_manifest.default))
                      (process.args-count link-inputs.libs)
                      (& (source-tool-fs-basename (& bin-path)))
                      (& pdb-name)
                      (source-tool-explaining? (& link-inputs))))
                    [(NeedsHost why)
                      (set! (deref external-fallback) true)
                      (Err why)]
                    [(Failed failure)
                      (Err
                        (source-tool-static-link-error
                          "static PE link"
                          (& failure)))]
                    [(Linked pair)
                      (source-tool-publish-pe-pair
                        (& bin-path)
                        (& pdb-name)
                        (& pair.image.bytes)
                        (& pair.pdb))])
                  (match (source-tool-explained-pe
                    (& link-inputs)
                    (static_pe.link
                      (& obj-path)
                      (& native.archives)
                      (& (pe_manifest.default))
                      (process.args-count link-inputs.libs)
                      (source-tool-explaining? (& link-inputs))
                      (& (source-tool-fs-basename (& bin-path)))))
                    [(NeedsHost why)
                      (set! (deref external-fallback) true)
                      (Err why)]
                    [(Failed failure)
                      (Err
                        (source-tool-static-link-error
                          "static PE link"
                          (& failure)))]
                    [(Linked image)
                      (match (static_elf.publish
                        (& bin-path)
                        (byte_buf.as-bytes (& image.bytes)))
                        [(Ok) (Ok)]
                        [(Err why) (Err (source-tool-output-write-error why))])])))]
            (unless
              (deref external-fallback)
              (source-tool-link-plan! target (& link-inputs.origins) "")
              (source-tool-native-event!
                "linker"
                target
                "typelisp-static-pe-v1"
                (match (& result)
                  [(Ok) 0]
                  [(Err _) 1]))
              (return result))
            (match result
              [(Err why) (set! reason why)]
              [(Ok) unit])))
        (try (source-tool-prepare-host-object object target (& obj-path)))
        (source-tool-link-plan! target (& link-inputs.origins) (& reason))
        (try (source-tool-explain-host-link! (& link-inputs) (& reason)))
        (let
          ;; The default manifest the command names lives only for the link.
          [manifest-path : String
            (source-tool-windows-manifest-path (& obj-path))]
          [command
            (try
              (source-tool-windows-linker-command
                tools
                obj-path
                bin-path
                (owned_view.compiler-owned-shared-view link-inputs)
                debug?
                pdb-name))]
          [manifest : byte_buf.ByteBuf
            (byte_buf.from-array
              (pe_manifest.res (& (pe_manifest.default)) false))]
          (match (io.try-write-file
            (& manifest-path)
            (byte_buf.as-bytes (& manifest)))
            [(OkIoUnit) unit]
            [(ErrIoUnit error) (return (Err (io.error-message error)))])
          (let
            [result : SourceToolCommandStatus
              (match (source-tool-run-command-for
                tools
                (Linker)
                target
                command
                link-inputs
                cancel)
                [(Ok) (Ok)]
                [(Err message)
                  (Err
                    (str_cat.str-cat
                      message
                      "\nnote: Windows host linker selected for "
                      reason))])]
            (fs.remove-file-status (& manifest-path))
            result)))]))

(define (source-tool-assemble-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool]
  [pdb-name : String]
  [external-fallback : (&mut bool)]
  [cancel : (& SourceToolCancel)])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (source-tool-assemble
          target
          asm-path
          (owned_view.compiler-owned-shared-view obj-path)))]
    (source-tool-link
      tools
      target
      (Staged)
      obj-path
      bin-path
      link-inputs
      debug?
      pdb-name
      external-fallback
      cancel)))

(define (source-tool-assemble-text-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [object-unit : (&mut mir_obj.MirObjectUnit)]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : SourceToolCommandStatus
  (let
    [fallback : bool false]
    ;; The private link directory keeps the published image's basename.
    [pdb-name : String (fs.basename (& (source-tool-pdb-path (& bin-path))))]
    [_
      (try
        (with-scratch
          (mir_obj.emit-obj object-unit target (& asm-path) (& obj-path))))]
    (source-tool-link
      tools
      target
      (Direct object-unit (& asm-path))
      obj-path
      bin-path
      link-inputs
      debug?
      pdb-name
      (&mut fallback)
      (& (NoCancel)))))

(define (source-tool-archive-profile [target : be_state.CompilerBackendTarget]) : String
  (archive.profile-name target))

(define source-tool-archive-route : String
  "in-process-assembler-exports")

(define (source-tool-archive-member-name
  [asm-name : (& str)]
  [target : be_state.CompilerBackendTarget]) : String
  (let
    [n (string.string-length asm-name)]
    [stem
      (if (and (> n 2) (string.is-string-prefix-at asm-name ".s" (- n 2)))
        (string.substring asm-name 0 (- n 2))
        (string.copy asm-name))]
    (str_cat.str-cat
      stem
      (match target
        [(Linux) ".o"]
        [(Windows) ".obj"]))))

(define (source-tool-assemble-archive-member-text
  [target : be_state.CompilerBackendTarget]
  [name : String]
  [asm-path : (& str)]
  [asm : (& str)])
  (:cold) : archive_object.ResultMember
  (match (match target
    [(Linux) (linux_asm.assemble-linux-x64-object asm true)]
    [(Windows) (windows_asm.assemble-windows-x64-object asm true)])
    [(Ok object)
      (archive_object.member name target object archive.max-archive-bytes)]
    [(Err reason)
      (Err
        (cdiag.compiler-diagnostic-render-tool-source
          (&
            (cdiag.compiler-diagnostic-object-assembly
              (string.copy asm-path)
              (source-tool-target-name target)
              reason))))]))

(define (source-tool-assemble-archive-member
  [target : be_state.CompilerBackendTarget]
  [name : String]
  [asm-path : (& str)])
  (:cold) : archive_object.ResultMember
  (with-scratch
    (match (io.try-read-file asm-path)
      [(ErrIoBytes error)
        (Err
          (str_cat.str-cat
            (cdiag.compiler-diagnostic-tool-message
              (ToolRead)
              "cannot read assembly ")
            (string.copy asm-path)
            ": "
            (io.error-message error)))]
      [(OkIoBytes contents)
        (source-tool-assemble-archive-member-text
          target
          name
          asm-path
          (& (byte_buf.bytes-to-string (byte_buf.as-bytes (& contents)))))])))

(define (source-tool-write-owned-archive
  [target : be_state.CompilerBackendTarget]
  [members : (__tl_dyn-array archive_object.Member)]
  [archive-path : (& str)])
  (:cold) : SourceToolCommandStatus
  (match (archive.encode members target (archive.default-limits))
    [(Err reason)
      (Err
        (str_cat.str-cat
          "Error: cannot render archive "
          (string.copy archive-path)
          ": "
          reason))]
    [(Ok bytes)
      (match (io.try-write-file archive-path (byte_buf.as-bytes (& bytes)))
        [(OkIoUnit) Ok]
        [(ErrIoUnit error)
          (Err
            (str_cat.str-cat
              "Error: cannot write archive "
              (string.copy archive-path)
              ": "
              (io.error-message error)))])]))

(define (source-tool-assemble-and-archive-staged
  [target : be_state.CompilerBackendTarget]
  [member-name : String]
  [asm-path : String]
  [obj-path : String]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (let
    [member
      (try
        (source-tool-assemble-archive-member target member-name (& asm-path)))]
    [members (__tl_make-array archive_object.Member 1)]
    (try
      (source-tool-write-file
        (& obj-path)
        (& member.object.bytes)
        "Error: cannot write staged archive object"))
    (set! (array-ref members 0) member)
    (source-tool-write-owned-archive target members (& archive-path))))

(define (source-tool-assemble-and-archive
  [target : be_state.CompilerBackendTarget]
  [member-name : String]
  [asm-path : String]
  [obj-path : String]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (with-scratch
    (source-tool-assemble-and-archive-staged
      target
      member-name
      asm-path
      obj-path
      archive-path)))

(define (source-tool-assemble-module-member
  [target : be_state.CompilerBackendTarget]
  [name : String]
  [path : (& str)]
  [bytes-left : i64]
  [symbols-left : i64]
  [names-left : i64])
  (:cold) : archive_object.ResultMember
  (let
    [member (try (source-tool-assemble-archive-member target name path))]
    (when
      (or
        (> (string.string-length (& member.object.bytes)) bytes-left)
        (> member.object.exports.symbols.len symbols-left)
        (> member.object.exports.name-bytes names-left))
      (return
        (Err "Error: combined archive objects exceed archive resource limits")))
    (Ok member)))

(defenum ResultSourceToolArchiveMembers
  (:must-use)
  (Ok cli_svec.Vec)
  (Err String))

(define (clone-result-source-tool-archive-members
  [value : (& ResultSourceToolArchiveMembers)]) : ResultSourceToolArchiveMembers
  (match value
    [(Ok names) (Ok (cli_svec.clone-vec names))]
    [(Err message) (Err (string.copy message))]))

(define (source-tool-assemble-module-archive-staged
  [target : be_state.CompilerBackendTarget]
  [asm-dir : (& dir str)]
  [asm-files : (& files (__tl_dyn-array String))]
  [empty-name : String]
  [archive-path : (& path str)])
  (:cold) : ResultSourceToolArchiveMembers
  (let
    [count (array-length asm-files)]
    (when
      (> count archive.max-archive-members)
      (return (Err "Error: archive module count exceeds the profile limit")))
    (let
      [members
        (__tl_make-array
          archive_object.Member
          (if (= count 0)
            1
            count))]
      [bytes-left archive.max-archive-bytes]
      [symbols-left archive_object.max-symbols]
      [names-left archive_object.max-name-bytes]
      (if (= count 0)
        (set!
          (array-ref members 0)
          (try
            (source-tool-assemble-archive-member-text
              target
              (source-tool-archive-member-name (& empty-name) target)
              (& empty-name)
              ".text\n")))
        (for [i (iterator.range 0 count)]
          (let
            [asm-name : (& files str) (& (array-ref asm-files i))]
            [path (fs.path-join asm-dir asm-name)]
            [member
              (try
                (with-scratch
                  (source-tool-assemble-module-member
                    target
                    (source-tool-archive-member-name asm-name target)
                    (& path)
                    bytes-left
                    symbols-left
                    names-left)))]
            (-= bytes-left (string.string-length (& member.object.bytes)))
            (-= symbols-left member.object.exports.symbols.len)
            (-= names-left member.object.exports.name-bytes)
            (set! (array-ref members i) member))))
      (let
        [names : cli_svec.Vec (cli_svec.with-capacity (array-length members))]
        (for [i (iterator.range 0 (array-length members))]
          (cli_svec.push-ref!
            (&mut names)
            (string.copy (& (array-ref members i).name))))
        (try (source-tool-write-owned-archive target members archive-path))
        (Ok names)))))

(define (source-tool-assemble-module-archive
  [target : be_state.CompilerBackendTarget]
  [asm-dir : (& dir str)]
  [asm-files : (& files (__tl_dyn-array String))]
  [empty-name : String]
  [archive-path : (& path str)])
  (:cold) : ResultSourceToolArchiveMembers
  (with-scratch
    (source-tool-assemble-module-archive-staged
      target
      asm-dir
      asm-files
      empty-name
      archive-path)))

;; --- One link route ----------------------------------------------------------
;;
;; What a link route compiles: a source file with its stdlib roots and cfg
;; environment, a program the caller already lowered (the test harness), or
;; assembly the caller already emitted (doctests).
(defenum SourceToolProgram
  (Source cli_svec.Vec sym_i64_env.SymI64Env SourceToolLint)
  (Lowered
    ir.CompilerIrProgram
    ir.CompilerSourceSpans
    compiler_lower.CompilerLowerState
    bool)
  (Assembly String))

;; The artifact paths of one program built in a temp dir.
(defstruct SourceToolTempFiles
  (dir String)
  (asm String)
  (obj String)
  (bin String))

;; One request to compile a program and link it into `files.bin`.
;; `write-context` prefixes a failed assembly write, as in "build: failed to
;; write assembly artifact".
(defstruct SourceToolLinkRequest
  (source String)
  (program SourceToolProgram)
  (target be_state.CompilerBackendTarget)
  (opt-level i64)
  (mode be_state.CompilerBackendMode)
  (debug-info bool)
  (link-inputs SourceToolLinkInputs)
  (files SourceToolTempFiles)
  (write-context String))

;; How running a linked program ended.
(defenum SourceToolRunOutcome
  (:must-use)
  (LinkFailed String)
  (Ran process.ProcessOutput)
  (SpawnFailed process.ProcessError))

(define (source-tool-temp-files
  [dir : String]
  [source : (& source str)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : SourceToolTempFiles
  (let
    [asm : String
      (source-tool-fs-path-join
        dir
        (str_cat.str-cat (source-tool-artifact-stem source) ".s"))]
    [obj : String
      (source-tool-fs-path-join
        dir
        (str_cat.str-cat
          (source-tool-artifact-stem source)
          "."
          (source-tool-object-extension target)))]
    [bin : String
      (source-tool-fs-path-join
        dir
        (str_cat.str-cat
          (source-tool-artifact-stem source)
          (source-tool-executable-extension target)))]
    (SourceToolTempFiles dir asm obj bin)))

(define (source-tool-clean-temp-files
  [files : SourceToolTempFiles]
  [remove-bin : bool])
  (:cold) : SourceToolCommandStatus
  (source-tool-clean-temp files.dir files.asm files.obj files.bin remove-bin))

;; Emit the final assembly for the target assembler.
(define (source-tool-emit-program-assembly
  [source : String]
  [program : SourceToolProgram]
  [target : be_state.CompilerBackendTarget]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : mir_obj.ResultMirObjectEmit
  (match program
    [(Source stdlib-roots cfgs lint)
      (source-tool-emit-assembly
        source
        target
        stdlib-roots
        opt-level
        mode
        cfgs
        lint
        link-inputs)]
    [(Lowered lowered spans lower-state harness-entry?)
      (match (compiler_driver_core.compiler-driver-emit-lowered-with-harness-entry
        source
        lowered
        spans
        target
        true
        mode
        opt-level
        lower-state
        harness-entry?
        (source-tool-linux-crt-entry? target link-inputs))
        [(Ok asm advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))
          (Ok
            (mir_obj.from-legacy-target
              target
              (source-tool-augment-assembly-for-target asm target)))]
        [(Err diag advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))
          (Err
            (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
              (deref diag)))])]
    [(Assembly asm) (Ok (mir_obj.from-legacy-target target asm))]))

;; Compile once and assemble the same text that is staged beside the object.
(define (source-tool-link-program [request : SourceToolLinkRequest])
  (:cold) : SourceToolCommandStatus
  (let
    [tools : native_tools.SourceToolBindings
      (load.compiler-load-native-bindings
        (compiler_driver_core.compiler-driver-target-cfg-from-backend
          request.target))]
    [lower-owner : i64
      (match (& request.program)
        [(Lowered _ _ owner _) owner.address]
        [_ 0])]
    [link-inputs : SourceToolLinkInputs request.link-inputs]
    [result : SourceToolCommandStatus
      (match (source-tool-emit-program-assembly
        request.source
        request.program
        request.target
        request.opt-level
        request.mode
        (&mut link-inputs))
        [(Err message) (Err message)]
        [(Ok object-unit)
          (source-tool-assemble-text-and-link
            (& tools)
            request.target
            request.files.asm
            request.files.obj
            request.files.bin
            (&mut object-unit)
            (source-tool-link-inputs-with-hydrated-archives link-inputs)
            request.debug-info)])]
    (unless
      (= lower-owner 0)
      (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
        (compiler_lower.compiler-lower-state-from-address lower-owner)))
    result))

(define (source-tool-inherit-program [command : process.ProcessCommand])
  (:cold) : process.ResultProcessOutput
  (process.inherit
    (if (events.machine?)
      (process.command-with-stdout-to-stderr command)
      command)))

;; Link `request` and run the executable with `args` and the env overrides
;; `env`, streaming its output when `inherit` and capturing it otherwise. The
;; caller owns the temp files: it decides what to report and whether to keep
;; them.
(define (source-tool-link-and-run
  [request : SourceToolLinkRequest]
  [args : process.ProcessStringList]
  [env : process.ProcessEnvList]
  [inherit : bool])
  (:cold) : SourceToolRunOutcome
  (let
    [target : be_state.CompilerBackendTarget request.target]
    [bin-path : String
      (owned_view.compiler-owned-shared-view request.files.bin)]
    (match (source-tool-link-program request)
      [(Err message) (LinkFailed message)]
      [(Ok)
        (let
          [command : process.ProcessCommand
            (source-tool-command-for-target
              target
              (process.command-with-env-list
                (process.command bin-path args)
                env))]
          (match (if inherit
            (source-tool-inherit-program command)
            (process.output command))
            [(OkProcessOutput output) (Ran output)]
            [(ErrProcessOutput error) (SpawnFailed error)]))])))

;; Where `build` has the linker write its output. A failed GNU `ld` deletes the
;; file it was asked to write, so the linker never gets the destination itself
;; (#8192): it writes into a fresh directory beside the destination, on the
;; same filesystem, and only a successful link replaces the destination, by
;; `fs.try-atomic-replace`. A destination whose parent does not exist cannot
;; lose a file, so it is linked directly and the linker reports the parent.
(defenum SourceToolLinkDestination
  (Private String)
  (Direct)
  (Failed String))

(define (source-tool-link-destination [destination : (& destination str)])
  (:cold) : SourceToolLinkDestination
  (let
    [parent : String (fs.dirname destination)]
    [prefix : String ".typelisp-link"]
    (match (fs.try-create-temp-dir-in (& parent) (& prefix))
      [(OkIoString dir) (Private dir)]
      [(ErrIoString error)
        (match (source-tool-try-file-exists? (& parent))
          [(OkIoBool false) (Direct)]
          [_
            (Failed
              (str_cat.str-cat
                "build: failed to create a private link directory beside "
                (string.copy destination)
                ": "
                (io.error-message error)))])])))

;; Remove the private link directory and every file the tools wrote in it.
(define (source-tool-remove-private-link-dir [dir : (& dir str)])
  (:cold) : unit
  (match (fs.try-read-dir dir)
    [(OkIoStringVector entries)
      (for [index (iterator.range 0 (fs.string-vector-len (& entries)))]
        (let
          [name : String (fs.string-vector-get (& entries) index "")]
          (source-tool-try-remove-file-if-exists
            (& (fs.path-join dir (& name))))
          unit))]
    [(ErrIoStringVector _) unit])
  (source-tool-try-remove-dir-if-exists dir)
  unit)

;; Move a privately linked output onto its destination.
(define (source-tool-replace-linked
  [linked : (& linked str)]
  [destination : (& destination str)])
  (:cold) : SourceToolCommandStatus
  (match (fs.try-atomic-replace linked destination)
    [(OkIoUnit) (Ok)]
    [(ErrIoUnit error)
      (Err
        (source-tool-output-write-error
          (str_cat.str-cat
            "failed to replace "
            (string.copy destination)
            ": "
            (io.error-message error))))]))

;; The PDB replaces its destination before the image does. If the image
;; cannot follow, the previous PDB returns beside the previous image.
(define (source-tool-replace-linked-pair
  [linked : (& linked str)]
  [destination : (& destination str)])
  (:cold) : SourceToolCommandStatus
  (let
    [pdb : String (source-tool-pdb-path linked)]
    [pdb-destination : String (source-tool-pdb-path destination)]
    [previous : String (str_cat.str-cat (string.copy (& pdb)) ".previous")]
    [kept : bool
      (match (source-tool-try-file-exists? (& pdb-destination))
        [(OkIoBool false) false]
        [_
          (match (fs.try-rename (& pdb-destination) (& previous))
            [(OkIoUnit) true]
            [(ErrIoUnit error)
              (return
                (Err
                  (source-tool-output-write-error
                    (str_cat.str-cat
                      "failed to set aside "
                      pdb-destination
                      ": "
                      (io.error-message error)))))])])]
    (match (source-tool-replace-linked (& pdb) (& pdb-destination))
      [(Ok) unit]
      [(Err message)
        (when
          kept
          (let
            [_ : io.ResultIoUnit
              (fs.try-rename (& previous) (& pdb-destination))]
            unit))
        (return (Err message))])
    (match (source-tool-replace-linked linked destination)
      [(Ok) (Ok)]
      [(Err message)
        (if kept
          (fs.try-atomic-replace (& previous) (& pdb-destination))
          (fs.try-remove-file (& pdb-destination)))
        (Err message)])))

(define (source-tool-publish-linked-output
  [link-dir : (& link-dir SourceToolLinkDestination)]
  [linked : (& linked str)]
  [destination : (& destination str)]
  [pdb? : bool])
  (:cold) : SourceToolCommandStatus
  (match link-dir
    [(Private _)
      (if pdb?
        (source-tool-replace-linked-pair linked destination)
        (source-tool-replace-linked linked destination))]
    [_ (Ok)]))

(define (source-tool-build-source-in-temp
  [source : String]
  [output : String]
  [has-output : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs]
  [lint : SourceToolLint]
  [temp-dir : String])
  (:cold) : i64
  (let
    [files : SourceToolTempFiles
      (source-tool-temp-files temp-dir source target)]
    ;; The executable goes beside the source (or to -o), not in the temp dir.
    [destination : String
      (if has-output
        output
        (source-tool-default-output
          (owned_view.compiler-owned-shared-view source)
          target))]
    [link-dir : SourceToolLinkDestination
      (source-tool-link-destination (& destination))]
    [debug? : bool (load.compiler-load-invocation-debug-info?)]
    [status : i64
      (match (owned_view.compiler-owned-shared-view link-dir)
        [(Failed message)
          ;; An inaccessible source directory can also block creation of the
          ;; private link directory for the default output.
          (with-scratch
            (match (load.compiler-load-try-read-file-text (& source))
              [(OkIoString _) (events.report-error message)]
              [(ErrIoString _)
                (events.report-error
                  (compiler_driver_core.compiler-driver-emit-or-render-source-diagnostic
                    (deref
                      (load.compiler-load-source-read-diagnostic (& source)))))]))
          1]
        [_
          (set!
            files.bin
            (match (owned_view.compiler-owned-shared-view link-dir)
              [(Private dir)
                (fs.path-join (& dir) (& (fs.basename (& destination))))]
              [_ (string.copy destination)]))
          (match (source-tool-link-program
            (SourceToolLinkRequest
              source
              (Source
                stdlib-roots
                (target_cfg.compiler-target-user-cfgs (& cfg-names))
                lint)
              target
              opt-level
              mode
              debug?
              link-inputs
              (owned_view.compiler-owned-shared-view files)
              "build: failed to write assembly artifact"))
            [(Err message)
              (events.report-error message)
              1]
            [(Ok)
              (match (source-tool-publish-linked-output
                (& link-dir)
                (& files.bin)
                (& destination)
                (and debug? (be_facts.compiler-backend-target-windows? target)))
                [(Err message)
                  (events.report-error message)
                  1]
                [(Ok)
                  (events.artifact!
                    ""
                    (& (source-tool-target-name target))
                    ""
                    "executable"
                    (& destination)
                    true)
                  (when
                    (and
                      (events.enabled?)
                      debug?
                      (match target
                        [(Windows) true]
                        [_ false]))
                    (let
                      [pdb : String
                        (source-tool-replace-extension
                          (string.copy (& destination))
                          ".pdb")]
                      (when
                        (io.result-bool-value-or
                          (source-tool-try-file-exists? (& pdb))
                          false)
                        (events.artifact!
                          ""
                          "windows-x86_64"
                          ""
                          "debug-symbols"
                          (& pdb)
                          true))))
                  (unless
                    (user_config.user-config-quiet?)
                    (events.write-report
                      (& (str_cat.str-cat "Built " destination "\n"))))
                  0])])])]
    [cleanup : SourceToolCommandStatus
      (source-tool-clean-temp-files files false)]
    (match link-dir
      [(Private dir) (source-tool-remove-private-link-dir (& dir))]
      [_ unit])
    (source-tool-temp-cleanup-status status cleanup)))

(define (source-tool-build-source
  [source : String]
  [output : String]
  [has-output : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs]
  [lint : SourceToolLint])
  (:cold) : i64
  (match (source-tool-create-temp-dir "typelisp-build")
    [(Ok temp-dir)
      (source-tool-build-source-in-temp
        source
        output
        has-output
        target
        stdlib-roots
        cfg-names
        opt-level
        mode
        link-inputs
        lint
        temp-dir)]
    [(Err message)
      (events.report-error
        (str_cat.str-cat "build: failed to create temp dir: " message))
      1]))

;: Run a user-facing executable while leaving child stdout/stderr connected to
;: the caller for live progress output.
(define (source-tool-run-executable-inherit
  [bin-path : String]
  [target : be_state.CompilerBackendTarget]
  [runtime-args : process.ProcessStringList])
  (:cold) : process.ResultProcessOutput
  (source-tool-inherit-program
    (source-tool-command-for-target
      target
      (process.command bin-path runtime-args))))

(define (source-tool-run-source-in-temp
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [runtime-args : process.ProcessStringList]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs]
  [stream-output : bool]
  [lint : SourceToolLint]
  [temp-dir : String])
  (:cold) : i64
  (let
    [files : SourceToolTempFiles
      (source-tool-temp-files temp-dir source target)]
    [status : i64
      (match (source-tool-link-and-run
        (SourceToolLinkRequest
          source
          (Source
            stdlib-roots
            (target_cfg.compiler-target-user-cfgs (& cfg-names))
            lint)
          target
          opt-level
          mode
          (load.compiler-load-invocation-debug-info?)
          link-inputs
          (owned_view.compiler-owned-shared-view files)
          "run: failed to write assembly artifact")
        runtime-args
        (process.env-empty)
        stream-output)
        [(LinkFailed message)
          (events.report-error message)
          1]
        [(Ran output)
          (let
            [status : i64 (process.output-status output)]
            (unless stream-output (source-tool-forward-output output))
            status)]
        [(SpawnFailed error)
          (events.report-error
            (str_cat.str-cat
              "Error: failed to run executable '"
              (owned_view.compiler-owned-shared-view files.bin)
              "' for target "
              (source-tool-target-name target)
              ": "
              (process.error-message error)))
          1])]
    (source-tool-temp-cleanup-status
      status
      (source-tool-clean-temp-files files true))))

(define (source-tool-run-source
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [runtime-args : process.ProcessStringList]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs]
  [stream-output : bool])
  (:cold) : i64
  (source-tool-run-source-linted
    source
    target
    stdlib-roots
    cfg-names
    runtime-args
    opt-level
    mode
    link-inputs
    stream-output
    SourceToolLint.Disabled))

;: Build and run `source`, publishing `lint` from its production check as
;: `source-tool-build-source` does.
(define (source-tool-run-source-linted
  [source : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [runtime-args : process.ProcessStringList]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs]
  [stream-output : bool]
  [lint : SourceToolLint])
  (:cold) : i64
  (match (source-tool-create-temp-dir "typelisp-run")
    [(Ok temp-dir)
      (source-tool-run-source-in-temp
        source
        target
        stdlib-roots
        cfg-names
        runtime-args
        opt-level
        mode
        link-inputs
        stream-output
        lint
        temp-dir)]
    [(Err message)
      (events.report-error
        (str_cat.str-cat "run: failed to create temp dir: " message))
      1]))

(define (source-tool-worker-append-option
  [args : process.ProcessStringList]
  [flag : String]
  [value : String]) : process.ProcessStringList
  (source-tool-args-append (source-tool-args-append args (& flag)) (& value)))

(define (source-tool-worker-append-values
  [args : process.ProcessStringList]
  [roots : (& roots cli_svec.Vec)]
  [flag : String]) : process.ProcessStringList
  (let
    [n : i64 (cli_svec.len roots)]
    [out : process.ProcessStringList args]
    (for [i (iterator.range 0 n)]
      (set!
        out
        (source-tool-worker-append-option
          out
          (string.copy (& flag))
          (cli_svec.get roots i ""))))
    out))

(define (source-tool-worker-append-resolved-deps
  [args : process.ProcessStringList]
  [deps : (& load.CompilerPkgDepList)]
  [index : i64]) : process.ProcessStringList
  (if (>= index (load.compiler-pkg-dep-list-count deps))
    args
    (let
      [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
      (source-tool-worker-append-resolved-deps
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append
              (source-tool-args-append
                (source-tool-args-append args "--resolved-dep")
                (& dep.alias))
              (& dep.path))
            (&
              (package_dep_core.package-dep-context-name
                (if dep.activation.test-only
                  (package_dep_core.PackageDepContext.TestContext)
                  (package_dep_core.PackageDepContext.NormalContext)))))
          (&
            (package_dep_core.package-dep-targets-name
              (& dep.activation.targets))))
        deps
        (+ index 1)))))

;: The active dependency view of a package for one context and requested
;: TypeLisp target, in manifest order. Inactive declarations are dropped
;: before any path, lock, cache, or artifact work.
(define (source-tool-package-deps-view
  [deps : (& load.CompilerPkgDeps)]
  [context : package_dep_core.PackageDepContext]
  [target : target_cfg.CompilerTargetCfg]) : load.CompilerPkgDeps
  (let
    [target-name : String (target_cfg.compiler-target-name target)]
    [out : load.CompilerPkgDepList (load.compiler-pkg-dep-list-empty)]
    (for [index
      (iterator.range 0 (load.compiler-pkg-dep-list-count (& deps.ordered)))]
      (let
        [dep : load.CompilerPkgDep
          (load.compiler-pkg-dep-list-at (& deps.ordered) index)]
        (when
          (package_dep_core.package-dep-active?
            (& dep.activation)
            (package_dep_core.clone-package-dep-context (& context))
            (& target-name))
          (set! out (load.compiler-pkg-dep-list-push (& out) dep)))))
    (load.compiler-pkg-deps-from-list out)))

(define (source-tool-worker-append-link-values
  [args : process.ProcessStringList]
  [scope : (& str)]
  [field : (& str)]
  [values : (& fs.FsStringVector)]) : process.ProcessStringList
  (let
    [out : process.ProcessStringList args]
    (for [index (iterator.range 0 (fs.string-vector-len values))]
      (set!
        out
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-worker-append-option
              out
              "--package-link"
              (string.copy scope))
            field)
          (& (fs.string-vector-get values index "")))))
    out))

(define (source-tool-worker-append-link-set
  [args : process.ProcessStringList]
  [scope : (& str)]
  [set : (& load.CompilerPkgLinkSet)]) : process.ProcessStringList
  (source-tool-worker-append-link-values
    (source-tool-worker-append-link-values
      (source-tool-worker-append-link-values args scope "lib" (& set.libraries))
      scope
      "search"
      (& set.search-paths))
    scope
    "arg"
    (& set.args)))

(define (source-tool-worker-append-manifest
  [args : process.ProcessStringList]
  [manifest : (& load.CompilerPkgManifest)]) : process.ProcessStringList
  (let
    [metadata : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append
              (source-tool-worker-append-option
                args
                "--package-metadata"
                (string.copy (& manifest.name)))
              (& manifest.version))
            (&
              (match manifest.kind
                [(CompilerPkgKindLib) "lib"]
                [(CompilerPkgKindBin) "bin"])))
          (& manifest.entry))
        (& manifest.source-digest))]
    (source-tool-worker-append-resolved-deps
      (source-tool-worker-append-link-set
        (source-tool-worker-append-link-set
          (source-tool-worker-append-link-set
            (source-tool-worker-append-option
              metadata
              "--worker-entry-boundary"
              (string.copy (& manifest.entry-boundary)))
            "all"
            (& manifest.link.all))
          "linux"
          (& manifest.link.linux))
        "windows"
        (& manifest.link.windows))
      (& manifest.deps.ordered)
      0)))

(define (source-tool-worker-append-config-origins
  [args : process.ProcessStringList]
  [config : (& load.ResolvedCompilerConfig)]) : process.ProcessStringList
  (let
    [out : process.ProcessStringList
      (source-tool-worker-append-option
        args
        "--worker-config-origins"
        (string.copy (& config.origins.manifest-directory)))]
    [scalars : (Array load.ResolvedCompilerOrigin 5)
      (array
        config.origins.target
        config.origins.backend-mode
        config.origins.opt-level
        config.origins.debug
        config.origins.profile)]
    (for [i (iterator.range 0 (array-length scalars))]
      (set!
        out
        (source-tool-args-append
          out
          (& (load.resolved-compiler-origin-reason (array-ref scalars i))))))
    (for [i
      (iterator.range 0 (worker_origins.len (& config.origins.stdlib-roots)))]
      (set!
        out
        (source-tool-worker-append-option
          out
          "--worker-root-origin"
          (load.resolved-compiler-origin-reason
            (& (array-ref config.origins.stdlib-roots.slots i))))))
    (for [i (iterator.range 0 (worker_origins.len (& config.origins.cfgs)))]
      (set!
        out
        (source-tool-worker-append-option
          out
          "--worker-cfg-origin"
          (load.resolved-compiler-origin-reason
            (& (array-ref config.origins.cfgs.slots i))))))
    (source-tool-worker-append-values
      out
      (& config.values.stdlib-roots)
      "--worker-logical-root")))

(define (source-tool-worker-append-source-inventory
  [args : process.ProcessStringList]
  [index : (& package_cache_core.PackageSourceIndex)]) : process.ProcessStringList
  (source-tool-args-append
    (source-tool-worker-append-option
      args
      "--worker-source-inventory"
      (string.copy (& index.root)))
    (& index.digest)))

(define (source-tool-worker-append-source-inventories
  [args : process.ProcessStringList]
  [sources : (& sources package_cache_core.PackageSourceInputs)]) : process.ProcessStringList
  (for [i (iterator.range 0 sources.indexes.len)]
    (set!
      args
      (source-tool-worker-append-source-inventory
        args
        (& (array-ref sources.indexes.slots i)))))
  args)

(define (source-tool-worker-append-invocation
  [args : process.ProcessStringList]
  [paths : (& paths cli_option.CompilerInvocationPaths)]) : process.ProcessStringList
  (let
    [values : (Array String 17)
      (array
        (string.copy (& paths.cwd))
        (string.copy (& paths.stdlib-fallback))
        (string.copy (& paths.executable))
        (string.copy (& paths.debug-path-remap))
        (string.copy (& paths.temp-root))
        (if paths.lazy-imports
          "1"
          "0")
        (if paths.unified-worker
          "1"
          "0")
        (string.copy (& paths.sysroot.image-path))
        (if paths.verify-dependency-tlci
          "1"
          "0")
        (if paths.force-dependency-source
          "1"
          "0")
        (string.copy (& paths.origins.temp-root))
        (string.copy (& paths.origins.lazy-imports))
        (string.copy (& paths.origins.image-path))
        (string.copy (& paths.origins.program))
        (string.copy (& paths.native-tools.git))
        (string.copy (& paths.embedded-stdlib-source-manifest))
        (pkg_policy.package-policy-name (& paths.package-policy)))]
    [out : process.ProcessStringList
      (source-tool-args-append args "--worker-invocation")]
    (for [index (iterator.range 0 (array-length values))]
      (set! out (source-tool-args-append out (& (array-ref values index)))))
    (set!
      out
      (source-tool-worker-append-option
        out
        "--max-errors"
        (string.int->string paths.max-errors)))
    (set!
      out
      (source-tool-worker-append-option
        out
        "--worker-lock-controls"
        (string.copy (& paths.lock-controls.fault))))
    (set! out (source-tool-args-append out (& paths.lock-controls.pause)))
    (set!
      out
      (match (& paths.lock-controls.release-file)
        [(EnvNoString)
          (source-tool-args-append (source-tool-args-append out "0") "")]
        [(EnvSomeString path)
          (source-tool-args-append (source-tool-args-append out "1") (& path))]))
    (let
      [sysroot : cli_option.TliSysrootOptions
        (cli_option.tli-sysroot-options-clone (& paths.sysroot))]
      [environment-args : process.ProcessStringList
        (source-tool-worker-append-option
          out
          "--worker-sysroot-env"
          sysroot.environment-root)]
      [environment-args : process.ProcessStringList
        (source-tool-worker-append-option
          environment-args
          "--worker-stdlib-env"
          sysroot.environment-stdlib-root)]
      [args9 : process.ProcessStringList
        (if (> (string.string-length (& sysroot.explicit-root)) 0)
          (source-tool-worker-append-option
            environment-args
            "--sysroot"
            sysroot.explicit-root)
          environment-args)]
      [args10 : process.ProcessStringList
        (if sysroot.disabled
          (source-tool-args-append args9 "--no-prebuilt-stdlib")
          args9)]
      (if paths.extra-tli-select-cfg
        args10
        (source-tool-worker-append-values
          args10
          (& paths.extra-tli-paths)
          "--worker-extra-tli")))))

(define (source-tool-worker-append-env
  [args : process.ProcessStringList]
  [role : (& str)]
  [rows : (& process.ProcessEnvList)]) : process.ProcessStringList
  ;; The receiver prepends each row. Reverse the wire order so native command
  ;; execution and the artifact transcript see the parent's order.
  (for [offset (iterator.range 0 (process.env-count rows))]
    (let
      [index : i64 (- (- (process.env-count rows) 1) offset)]
      (set!
        args
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-worker-append-option
              args
              "--worker-tool-env"
              (string.copy role))
            (& (process.env-name-ref rows index)))
          (& (process.env-value-ref rows index))))))
  args)

(defenum ResultSourceToolBindings
  (:must-use)
  (Ok native_tools.SourceToolBindings)
  (Err String))

(define (source-tool-worker-add-env
  [tools : native_tools.SourceToolBindings]
  [role : (& str)]
  [name : String]
  [value : String]) : ResultSourceToolBindings
  (cond
    [(string.eq role "inherited")
      (set!
        tools.inherited-env
        (process.env-cons name value tools.inherited-env))]
    [(string.eq role "linker")
      (set! tools.linker (process.command-with-env tools.linker name value))]
    [(string.eq role "crt-linker")
      (set!
        tools.crt-linker
        (process.command-with-env tools.crt-linker name value))]
    [(string.eq role "archiver")
      (set! tools.archiver (process.command-with-env tools.archiver name value))]
    [else (return (Err "build: invalid worker tool environment role"))])
  (Ok tools))

(define (source-tool-worker-append-tools
  [args : process.ProcessStringList]
  [tools : (& native_tools.SourceToolBindings)]) : process.ProcessStringList
  (set!
    args
    (source-tool-args-append
      (source-tool-args-append
        (source-tool-worker-append-option
          args
          "--worker-tools"
          (process.command-executable (& tools.linker)))
        (& (process.command-executable (& tools.crt-linker))))
      (& (process.command-executable (& tools.archiver)))))
  (set! args (source-tool-args-append args (& tools.cwd)))
  (let
    [origins : (Array String 4)
      (array
        (string.copy (& tools.origins.assembler))
        (string.copy (& tools.origins.linker))
        (string.copy (& tools.origins.crt-linker))
        (string.copy (& tools.origins.archiver)))]
    (for [i (iterator.range 0 (array-length origins))]
      (set! args (source-tool-args-append args (& (array-ref origins i))))))
  (set!
    args
    (source-tool-worker-append-env args "inherited" (& tools.inherited-env)))
  (set!
    args
    (source-tool-worker-append-env
      args
      "linker"
      (& (process.command-env (& tools.linker)))))
  (set!
    args
    (source-tool-worker-append-env
      args
      "crt-linker"
      (& (process.command-env (& tools.crt-linker)))))
  (source-tool-worker-append-env
    args
    "archiver"
    (& (process.command-env (& tools.archiver)))))

(define (source-tool-read-worker-manifest [size : (& str)]) : ResultSourceToolString
  (let
    [remaining : i64 (string.>int size)]
    [normalized : String (string.int->string remaining)]
    [bytes : byte_buf.ByteBuf (byte_buf.new)]
    (when
      (or (< remaining 0) (not (string.eq size (& normalized))))
      (return (Err "build: invalid worker manifest byte count")))
    (while (> remaining 0)
      (let
        [count : i64
          (if (< remaining 65536)
            remaining
            65536)]
        [chunk : byte_buf.ByteBuf (io.read-stdin-bytes count)]
        (when
          (!= chunk.len count)
          (return (Err "build: incomplete worker manifest payload")))
        (set! bytes (byte_buf.append-bytes bytes (byte_buf.as-bytes (& chunk))))
        (set! remaining (- remaining count))))
    (Ok (byte_buf.to-string bytes))))

(define (source-tool-worker-manifest-input-option!
  [inputs : (&mut load.CompilerPackageManifestInputs)]
  [args : (&mut cli_option.CliArgs)]) : bool
  (if (string.eq args.name "--worker-manifest-input")
    (let
      [path : String (cli_option.cli-args-value-at args 1)]
      [kind : String (cli_option.cli-args-value-at args 2)]
      [entry : String (cli_option.cli-args-value-at args 3)]
      [boundary : String (cli_option.cli-args-value-at args 4)]
      [source : String
        (match (source-tool-read-worker-manifest
          (& (cli_option.cli-args-value-at args 5)))
          [(Ok value) value]
          [(Err message)
            (cli_option.cli-args-fail! args message)
            (return true)])]
      ;; Kind inference probes the filesystem. The parent already acquired
      ;; both the kind and entry when it admitted these exact source bytes.
      (match (load.compiler-load-parse-manifest-diagnostic
        (string.copy (& path))
        (& source))
        [(Err diag)
          (cli_option.cli-args-fail!
            args
            (cdiag.compiler-diagnostic-render-source (deref diag) source))]
        [(Ok manifest)
          (cond
            [(string.eq kind "lib") (set! manifest.kind CompilerPkgKindLib)]
            [(string.eq kind "bin") (set! manifest.kind CompilerPkgKindBin)]
            [else
              (cli_option.cli-args-fail!
                args
                "build: invalid worker manifest input kind")])
          (set! manifest.entry entry)
          (set! manifest.entry-boundary boundary)
          (load.compiler-package-manifest-inputs-add!
            inputs
            (load.CompilerPackageManifestInput path (Admitted manifest)))])
      true)
    false))

(define (source-tool-worker-append-manifest-input
  [args : process.ProcessStringList]
  [path : (& str)]
  [manifest : (& load.CompilerPkgManifest)]) : process.ProcessStringList
  (source-tool-args-append
    (source-tool-args-append
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append args "--worker-manifest-input")
            path)
          (&
            (match manifest.kind
              [(CompilerPkgKindBin) "bin"]
              [(CompilerPkgKindLib) "lib"])))
        (& manifest.entry))
      (& manifest.entry-boundary))
    (& (string.int->string (string.string-length (& manifest.source-text))))))

(defstruct SourceToolWorkerPayload
  (headers process.ProcessStringList)
  (bytes byte_buf.ByteBuf))

(defstruct SourceToolWorkerManifestFailure
  (alias String)
  (diagnostic (Box cdiag.CompilerDiagnostic))
  (rendered String))

(define (source-tool-report-worker-manifest-failure
  [failure : SourceToolWorkerManifestFailure])
  (:cold) : unit
  (if (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostic!
      (& (deref failure.diagnostic)))
    (io.print-error
      (source-tool-dependency-error
        (& failure.alias)
        (str_cat.str-cat "invalid package manifest: " failure.rendered)))))

(define (source-tool-report-package-diagnostic
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : unit
  (if (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostic! (& diag))
    (io.print-error (load.compiler-load-render-package-diagnostic diag))))

(define (source-tool-validate-package-target-cfg
  [path : (& str)]
  [values : (& load.ResolvedCompilerValues)]) : bool
  (match (load.compiler-resolved-target-cfg-conflict values)
    [(None) true]
    [(OpposingAlias alias target required-target)
      (source-tool-report-package-diagnostic
        (load.compiler-package-target-cfg-diagnostic
          path
          alias
          target
          required-target))
      false]))

(define (source-tool-report-package-source-failure
  [failure : package_source_core.PackageSourceFailure]
  [discovery-diagnostic? : bool])
  (:cold) : unit
  (if (events.machine?)
    (match failure
      [(ManifestFailure diag)
        (compiler_driver_core.compiler-driver-emit-diagnostic! (& (deref diag)))]
      [(DiscoveryFailure message)
        (if discovery-diagnostic?
          (cdiag.compiler-diagnostic-report-tool-error
            (ToolDiscovery)
            ""
            (str_cat.str-cat message "\n"))
          (events.report-error message))])
    (io.print-error
      (package_source_core.package-source-render-tool-failure failure))))

(defenum ResultSourceToolWorkerCommand
  (:must-use)
  (Ok process.ProcessCommand)
  (Err SourceToolWorkerManifestFailure))

(defenum ResultSourceToolWorkerPayload
  (:must-use)
  (Ok SourceToolWorkerPayload)
  (Err SourceToolWorkerManifestFailure))

(define (source-tool-dependency-error [alias : (& str)] [message : String]) : String
  (str_cat.str-cat "dependency `" (string.copy alias) "`: " message))

(define (source-tool-worker-append-input
  [payload : SourceToolWorkerPayload]
  [input : (& load.CompilerPackageManifestInput)]) : ResultSourceToolWorkerPayload
  (match (& input.value)
    [(Rejected alias diag rendered _)
      (Err
        (SourceToolWorkerManifestFailure
          (string.copy alias)
          (box (cdiag.clone-compiler-diagnostic diag))
          (string.copy rendered)))]
    [(Admitted manifest)
      (Ok
        (SourceToolWorkerPayload
          (source-tool-worker-append-manifest-input
            payload.headers
            (& input.path)
            manifest)
          (byte_buf.append-bytes
            payload.bytes
            (byte_buf.str-as-bytes (& manifest.source-text)))))]))

;; Keep only the subcommand, worker selector and header byte count on argv.
;; Manifest bytes follow the JSON header in the order declared by its options.
(define worker-preference-count : i64
  5)

(define (source-tool-frame-worker-command
  [command : process.ProcessCommand]
  [payload : byte_buf.ByteBuf]
  [machine? : bool]) : process.ProcessCommand
  (let
    [prefix : i64
      (if (string.eq (& (array-ref command.argv.slots 0)) "build")
        2
        1)]
    [count : i64 (array-length command.argv.slots)]
    [prefs : user_config.UserConfig (user_config.user-config-values)]
    [items : (__tl_dyn-array json.Json)
      (__tl_make-array json.Json (+ worker-preference-count (- count prefix)))]
    [argv : cli_svec.Vec (cli_svec.new)]
    (for [i (iterator.range 0 prefix)]
      (cli_svec.push-ref!
        (&mut argv)
        (string.copy (& (array-ref command.argv.slots i)))))
    (set! (array-ref items 0) (json.JsonString (string.int->string prefs.jobs)))
    (set! (array-ref items 1) (json.JsonString prefs.colour))
    (set! (array-ref items 2) (json.JsonString prefs.verbosity))
    (set! (array-ref items 3) (json.JsonString prefs.cache-dir))
    (set!
      (array-ref items 4)
      (json.JsonString
        (cond
          [(not machine?) "human"]
          [(events.compiler-telemetry?) "json-telemetry"]
          [else "json"])))
    (for [i (iterator.range prefix count)]
      (set!
        (array-ref items (+ worker-preference-count (- i prefix)))
        (json.JsonString (string.copy (& (array-ref command.argv.slots i))))))
    (let
      [header : String
        (json.stringify
          (json.JsonArray
            (box
              (json.JsonSeq items (+ worker-preference-count (- count prefix))))))]
      (cli_svec.push-ref!
        (&mut argv)
        (string.int->string (string.string-length (& header))))
      (process.command-with-stdin
        (process.command-with-argv-vec command (& argv))
        (str_cat.str-cat header (byte_buf.to-string payload))))))

(define (source-tool-read-worker-header!
  [args : (&mut cli_option.CliArgs)]
  [size : (& str)]) : unit
  (match (source-tool-read-worker-manifest size)
    [(Err message) (cli_option.cli-args-fail! args message)]
    [(Ok header)
      (match (json.parse (& header))
        [(OkJson (JsonArray boxed))
          (let
            [items : json.JsonSeq (deref boxed)]
            (when
              (< items.len worker-preference-count)
              (cli_option.cli-args-fail!
                args
                "build: missing worker preferences")
              (return unit))
            (for [i (iterator.range 0 items.len)]
              (match (& (array-ref items.slots i))
                [(JsonString value)
                  (cli_svec.push-ref! (&mut args.framed) (string.copy value))]
                [_
                  (cli_option.cli-args-fail!
                    args
                    "build: invalid worker option")
                  (return unit)]))
            (set! args.next worker-preference-count)
            (set! args.count items.len)
            (user_config.user-config-install!
              (user_config.UserConfig
                (string.>int (& (cli_svec.get (& args.framed) 0 "")))
                (cli_svec.get (& args.framed) 1 "")
                (cli_svec.get (& args.framed) 2 "")
                (cli_svec.get (& args.framed) 3 "")))
            (let
              [format : String (cli_svec.get (& args.framed) 4 "")]
              (cond
                [(string.eq format "json-telemetry")
                  (events.enable-compiler-telemetry! true)]
                [(string.eq format "json") (events.enable! true)]
                [else unit])))]
        [_ (cli_option.cli-args-fail! args "build: invalid worker header")])]))

(define (source-tool-deps-have-alias?
  [deps : (& load.CompilerPkgDeps)]
  [alias : (& str)]) : bool
  (for [index
    (iterator.range 0 (load.compiler-pkg-dep-list-count (& deps.ordered)))]
    (let
      [dep : load.CompilerPkgDep
        (load.compiler-pkg-dep-list-at (& deps.ordered) index)]
      (when (string.eq dep.alias alias) (return true))))
  false)

;; Only manifests of the worker's active dependencies travel. A rejected input
;; for an inactive dependency, such as another target's missing directory, is
;; dropped instead of failing the worker.
(define (source-tool-command-with-manifest-inputs
  [command : process.ProcessCommand]
  [state : (& load.CompilerLoadSessionState)]
  [start : i64]
  [prefix-bytes : byte_buf.ByteBuf]
  [machine? : bool]
  [active : (& load.CompilerPkgDeps)]) : ResultSourceToolWorkerCommand
  (let
    [payload : SourceToolWorkerPayload
      (SourceToolWorkerPayload (process.args-empty) prefix-bytes)]
    (for [index (iterator.range start (array-length state.manifests))]
      (unless
        (match (& (array-ref state.manifests index).value)
          [(Rejected alias _ _ _)
            (not (source-tool-deps-have-alias? active alias))]
          [(Admitted _) false])
        (match (source-tool-worker-append-input
          payload
          (& (array-ref state.manifests index)))
          [(Ok next) (set! payload next)]
          [(Err failure) (return (Err failure))])))
    (Ok
      (source-tool-frame-worker-command
        (process.command-with-args command payload.headers)
        payload.bytes
        machine?))))

(defenum SourceToolDependencyWorkerFailure
  (ManifestFailure SourceToolWorkerManifestFailure)
  (Reported String)
  (InvocationFailure String))

(defenum ResultSourceToolDependencyWorker
  (:must-use)
  (Ok)
  (Err SourceToolDependencyWorkerFailure))

(define (source-tool-report-dependency-worker-failure
  [failure : SourceToolDependencyWorkerFailure]) : i64
  (match failure
    [(ManifestFailure manifest)
      (source-tool-report-worker-manifest-failure manifest)]
    [(Reported text) (events.report-error text)]
    [(InvocationFailure message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message))])
  1)

;; Whether a package consumer needs its dependency worker: to build active
;; dependencies, or, under `--locked`, `--frozen`, or `--update-lock`, to check
;; or maintain the lock when the package declares a remote dependency or has a
;; lock. A local-only package without a lock starts no worker.
(define (source-tool-deps-worker-needed?
  [active-count : i64]
  [force-source : bool]
  [policy : (& pkg_policy.PackagePolicy)]
  [declares-remote : bool]
  [has-lock : bool]) : bool
  (or
    (and (> active-count 0) (not force-source))
    (and
      (pkg_policy.package-policy-lock-given? policy)
      (or declares-remote has-lock))))

(define (source-tool-declares-remote? [deps : (& load.CompilerPkgDepList)]) : bool
  (for [index (iterator.range 0 (load.compiler-pkg-dep-list-count deps))]
    (let
      [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
      (when
        (load.compiler-load-github-dependency-path? (& dep.path))
        (return true))))
  false)

(define (source-tool-build-package-deps-only!
  [manifest-path : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [context : package_dep_core.PackageDepContext]
  [options : (& cli_option.CliCompileOptions)]
  [manifest : (& load.CompilerPkgManifest)])
  (:cold) : ResultSourceToolDependencyWorker
  (unless
    (source-tool-deps-worker-needed?
      (load.compiler-pkg-deps-count
        (&
          (source-tool-package-deps-view
            (& manifest.deps)
            (package_dep_core.clone-package-dep-context (& context))
            (target_cfg.clone-compiler-target-cfg (& target)))))
      options.paths.force-dependency-source
      (& options.paths.package-policy)
      (source-tool-declares-remote? (& manifest.deps.ordered))
      (match (& manifest.lock-input)
        [(Ok file) file.existed]
        [(Err _) true]))
    (return (Ok)))
  (let
    [exe : String (string.copy (& options.paths.sysroot.image-path))]
    [a0 : process.ProcessStringList
      (source-tool-args-append (process.args-empty) "build")]
    [a1 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append a0 "--package-deps-worker")
          "--profile")
        (&
          (pkg_profile.package-profile-name
            (pkg_profile.clone-package-profile (& options.profile)))))]
    [a2 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append a1 "--manifest-path")
        manifest-path)]
    [a3 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append a2 "--target")
            (& (cli_option.cli-option-target-name target)))
          "--dependency-context")
        (& (package_dep_core.package-dep-context-name context)))]
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings
        (& options.paths.native-tools)
        (target_cfg.clone-compiler-target-cfg (& target)))]
    [worker-paths : cli_option.CompilerInvocationPaths
      (cli_option.clone-compiler-invocation-paths (& options.paths))]
    [lock-file
      (match (package_edit.package-edit-clone-lock (& manifest.lock-input))
        [(Err message)
          (return
            (Err
              (Reported
                (cdiag.compiler-diagnostic-render-tool-source
                  (&
                    (cdiag.compiler-diagnostic-package-at-start
                      LockPublication
                      (string.copy manifest-path)
                      (string.copy message)))))))]
        [(Ok snapshot) snapshot])]
    ;; The worker header travels on stdin. Freeze the pair before dispatch,
    ;; alongside the already acquired manifest metadata and native inputs.
    [opts : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-worker-append-option
            (source-tool-worker-append-manifest a3 manifest)
            "--worker-edit-input"
            (string.int->string (string.string-length (& manifest.source-text))))
          (&
            (if lock-file.existed
              "present"
              "absent")))
        (& (string.int->string (string.string-length (& lock-file.source)))))]
    ;; The subprocess runs the unified compiler image with a build subcommand.
    (set! worker-paths.executable (string.copy (& exe)))
    (set!
      worker-paths.origins.program
      (string.copy (& worker-paths.origins.image-path)))
    (set! worker-paths.unified-worker true)
    (set!
      opts
      (source-tool-worker-append-tools
        (source-tool-worker-append-invocation
          (source-tool-worker-append-source-inventories
            opts
            (& worker-paths.fetched-sources))
          (& worker-paths))
        (& tools)))
    (when
      options.has-opt-level
      (set!
        opts
        (source-tool-args-append
          (source-tool-args-append opts "--opt-level")
          (& (cli_option.cli-option-opt-level-name options.opt-level)))))
    (when
      options.has-backend-mode
      (set!
        opts
        (source-tool-args-append
          (source-tool-args-append opts "--backend-mode")
          (&
            (cli_option.cli-option-backend-mode-name
              (cli_option.clone-cli-backend-mode (& options.backend-mode)))))))
    (when
      options.has-debug
      (set!
        opts
        (source-tool-args-append
          (source-tool-args-append opts "--debug")
          "--graph-debug")))
    (let
      [a7 : process.ProcessStringList
        (source-tool-worker-append-values
          opts
          (& options.stdlib-roots)
          "--graph-stdlib-root")]
      [args : process.ProcessStringList
        (source-tool-worker-append-values a7 (& options.cfgs) "--graph-cfg")]
      [command
        (match (source-tool-command-with-manifest-inputs
          (process.command-with-cwd
            (process.command exe args)
            (string.copy (& options.paths.cwd)))
          (& (load.compiler-load-serial-test-session-state))
          1
          (byte_buf.append-bytes
            (byte_buf.append-bytes
              (byte_buf.new)
              (byte_buf.str-as-bytes (& manifest.source-text)))
            (byte_buf.str-as-bytes (& lock-file.source)))
          (events.machine?)
          (&
            (source-tool-package-deps-view
              (& manifest.deps)
              (package_dep_core.clone-package-dep-context (& context))
              (target_cfg.clone-compiler-target-cfg (& target)))))
          [(Ok command) command]
          [(Err failure) (return (Err (ManifestFailure failure)))])]
      (match (process.output command)
        [(ErrProcessOutput error)
          (Err
            (InvocationFailure
              (str_cat.str-cat
                "failed to build package dependencies: "
                (process.error-message error))))]
        [(OkProcessOutput output)
          (when
            (events.machine?)
            (events.relay! (& (process.output-stdout (& output))))
            (source-tool-stderr-write (process.output-stderr (& output)))
            (return
              (if (process.success? output)
                (Ok)
                (Err (InvocationFailure "failed to build package dependencies")))))
          (if (= (process.output-status output) 0)
            Ok
            (let
              [stderr-text : String (process.output-stderr output)]
              [stdout-text : String (process.output-stdout output)]
              (Err
                (cond
                  [(> (string.string-length (& stderr-text)) 0)
                    (Reported stderr-text)]
                  [(> (string.string-length (& stdout-text)) 0)
                    (Reported stdout-text)]
                  [else
                    (InvocationFailure "failed to build package dependencies")]))))]))))