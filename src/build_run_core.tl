(import user_config_core as user_config)
(import native_tool_config_core as native_tools)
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
(import compiler_profile_state as profile_state)
(import compiler_lower)
(import compiler_backend as backend)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_backend_object as be_object)
(import compiler_ast_types as ast)
(import compiler_ir_types as ir)
(import compiler_load as load)
(import compiler_object as cobj)
(import compiler_object_coff)
(import compiler_object_elf)
(import compiler_runtime_bindings as runtime_bindings)
(import compiler_windows_coff_core)
(import stdlib.byte_buf)
(import stdlib.json)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import sym_i64_env)

(defenum SourceToolCommandStatus
  (Ok)
  (Err String))

(clone_gen.gen-clone SourceToolCommandStatus)

(defenum ResultSourceToolCommand
  (Ok process.ProcessCommand)
  (Err String))

(defenum ResultSourceToolString
  (Ok String)
  (Err String))

(clone_gen.gen-clone ResultSourceToolString)

(defenum SourceToolDirectObjectStatus
  (Ok)
  (Unavailable String)
  (Err String))

(defenum ResultSourceToolTarget
  (Ok be_state.CompilerBackendTarget)
  (Err String))

(defenum ResultSourceToolBackendMode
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
  (origins SourceToolLinkOrigins))

(clone_gen.gen-clone SourceToolLinkInputs)

(defenum ResultSourceToolLinkInputs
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

(define (source-tool-parse-backend-mode [value : String])
  (:cold) : ResultSourceToolBackendMode
  (match (cli_option.cli-option-backend-mode value)
    [(Ok mode) (Ok (source-tool-backend-mode mode))]
    [(Err message) (Err message)]))

(define (source-tool-args-append
  [args : process.ProcessStringList]
  [value : String])
  (:cold) : process.ProcessStringList
  (process.args-append args (process.args-single value)))

(define (source-tool-command5
  [executable : String]
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String])
  (:cold) : process.ProcessCommand
  (process.command
    executable
    (source-tool-args-append
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append
            (source-tool-args-append (process.args-empty) a)
            b)
          c)
        d)
      e)))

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
              (source-tool-args-append (process.args-empty) a)
              b)
            c)
          d)
        e)
      f)))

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
                (source-tool-args-append (process.args-empty) a)
                b)
              c)
            d)
          e)
        f)
      g)))

(define (source-tool-git-executable)
  (:cold) : String
  (load.compiler-load-invocation-git))

(define (source-tool-git-clone-command [remote : String] [root : String])
  (:cold) : process.ProcessCommand
  (source-tool-command5
    (source-tool-git-executable)
    "-c"
    "core.longpaths=true"
    "clone"
    remote
    root))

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
      (source-tool-args-append args (io.arg idx)))))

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
    (source-tool-link-origins-empty)))

;; Wrap fully-resolved package dependency static archives as link inputs.
(define (source-tool-link-inputs-from-archives
  [archives : process.ProcessStringList])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (process.args-empty)
    (process.args-empty)
    (process.args-empty)
    archives
    (source-tool-link-origins-empty)))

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
  [kind : String]
  [value : String]
  [declared-by : String])
  (:cold) : SourceToolLinkInputs
  (set!
    inputs.origins
    (SourceToolLinkOrigins
      (source-tool-args-append inputs.origins.kinds kind)
      (source-tool-args-append inputs.origins.values value)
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
    (source-tool-args-append (source-tool-link-inputs-libs inputs) name)
    (source-tool-link-inputs-search-dirs inputs)
    (source-tool-link-inputs-raw-args inputs)
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)))

(define (source-tool-link-inputs-add-search-dir
  [inputs : SourceToolLinkInputs]
  [dir : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-link-inputs-libs inputs)
    (source-tool-args-append (source-tool-link-inputs-search-dirs inputs) dir)
    (source-tool-link-inputs-raw-args inputs)
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)))

(define (source-tool-link-inputs-add-raw-arg
  [inputs : SourceToolLinkInputs]
  [arg-value : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-link-inputs-libs inputs)
    (source-tool-link-inputs-search-dirs inputs)
    (source-tool-args-append
      (source-tool-link-inputs-raw-args inputs)
      arg-value)
    (source-tool-link-inputs-archives inputs)
    (source-tool-link-inputs-origins inputs)))

(define (source-tool-link-inputs-add-archive
  [inputs : SourceToolLinkInputs]
  [archive : String])
  (:cold) : SourceToolLinkInputs
  (SourceToolLinkInputs
    (source-tool-link-inputs-libs inputs)
    (source-tool-link-inputs-search-dirs inputs)
    (source-tool-link-inputs-raw-args inputs)
    (source-tool-args-append (source-tool-link-inputs-archives inputs) archive)
    (source-tool-link-inputs-origins inputs)))

(define (source-tool-link-inputs-add-archive-unique
  [inputs : SourceToolLinkInputs]
  [archive : String])
  (:cold) : SourceToolLinkInputs
  (let
    [archives : process.ProcessStringList
      (source-tool-link-inputs-archives inputs)]
    (if (source-tool-string-list-contains?
      (& archives)
      (string.copy (& archive)))
      inputs
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-link-inputs-search-dirs inputs)
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-args-append archives archive)
        (source-tool-link-inputs-origins inputs)))))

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
  [value : String])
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
  (if (source-tool-string-list-contains?
    items
    (owned_view.compiler-owned-shared-view value))
    items
    (source-tool-args-append items value)))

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
  [left : SourceToolLinkInputs]
  [right : SourceToolLinkInputs]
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
      (source-tool-link-inputs-origins right))))

(define (source-tool-link-inputs-merge
  [left : SourceToolLinkInputs]
  [right : SourceToolLinkInputs])
  (:cold) : SourceToolLinkInputs
  (source-tool-link-inputs-merge-with left right true))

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
        (source-tool-link-inputs-origins inputs))]
    [(Search dir)
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-args-append-unique
          (source-tool-link-inputs-search-dirs inputs)
          dir)
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-link-inputs-archives inputs)
        (source-tool-link-inputs-origins inputs))]
    [(Arg arg-value)
      (SourceToolLinkInputs
        (source-tool-link-inputs-libs inputs)
        (source-tool-link-inputs-search-dirs inputs)
        (source-tool-args-append-unique
          (source-tool-link-inputs-raw-args inputs)
          arg-value)
        (source-tool-link-inputs-archives inputs)
        (source-tool-link-inputs-origins inputs))]))

(define (source-tool-link-inputs-add-ast-list
  [inputs : SourceToolLinkInputs]
  [items : (& items ast.AstExternLinkInputList)]
  [index : i64])
  (:cold) : SourceToolLinkInputs
  (if (>= index (ast.ast-extern-link-input-list-len items))
    inputs
    (source-tool-link-inputs-add-ast-list
      (source-tool-link-inputs-add-ast
        inputs
        (ast.ast-extern-link-input-list-get
          items
          index
          (ast.ast-extern-link-input-fallback)))
      items
      (+ index 1))))

(define (source-tool-link-inputs-from-decls
  [decls : (& ast.AstDeclList)]
  [inputs : SourceToolLinkInputs])
  (:cold) : SourceToolLinkInputs
  (let
    [out : SourceToolLinkInputs inputs]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (match (ast.ast-decl-unwrapped
        (ast.ast-decl-list-ref-borrowed decls index))
        [(Extern _ _ _ metadata _)
          (let
            [items : ast.AstExternLinkInputList
              (ast.ast-extern-metadata-link-inputs (deref metadata))]
            (set! out (source-tool-link-inputs-add-ast-list out (& items) 0)))]
        [_ unit]))
    out))

;; Derive the native inputs before lowering can retire the declarations.
;; Keep the inputs in the caller's scope for CRT selection and the linker.
(define (source-tool-lower-source
  [source : (& str)]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [user-cfgs : sym_i64_env.SymI64Env]
  [pdb-arg : String]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : compiler_driver_core.ResultCompilerDriverLowered
  (let
    [profile : profile_state.CompilerProfileState
      (profile_state.compiler-profile-state-new)]
    [cfgs : sym_i64_env.SymI64Env
      (compiler_driver_core.compiler-driver-target-cfgs target user-cfgs)]
    [_profile : unit
      (cfg
        compile-profile
        (compiler_driver_core.compiler-driver-profile-start-total profile))]
    [loaded : load.ResultCompilerLoadWithPaths
      (compiler_driver_core.compiler-driver-load-escaping-with-opt-level
        source
        target
        (& stdlib-roots)
        cfgs
        opt-level)]
    (match (& loaded)
      [(Ok decls _ _ _)
        (let
          [inputs : SourceToolLinkInputs
            (source-tool-link-inputs-merge
              (source-tool-link-inputs-from-decls
                decls
                (source-tool-link-inputs-empty))
              (clone-source-tool-link-inputs link-inputs))]
          (set!
            (deref link-inputs)
            (if (string.eq (& pdb-arg) "")
              inputs
              (source-tool-link-inputs-add-raw-arg inputs pdb-arg))))]
      [_ unit])
    (compiler_driver_core.compiler-driver-lower-loaded-escaping-with-opt-level-and-profile-state
      (string.copy source)
      target
      stdlib-roots
      mode
      cfgs
      opt-level
      profile
      loaded)))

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

(define (source-tool-stdout-write [text : String])
  (:cold) : unit
  (io.stdout-write (byte_buf.str-as-bytes (& text))))

(define (source-tool-stderr-write [text : String])
  (:cold) : unit
  (io.stderr-write (byte_buf.str-as-bytes (& text))))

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

(define (source-tool-static-library-extension
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match target
    [(Linux) ".a"]
    [(Windows) ".lib"]))

(define (source-tool-static-library-filename
  [name : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (match target
    [(Linux)
      (str_cat.str-cat "lib" name (source-tool-static-library-extension target))]
    [(Windows)
      (str_cat.str-cat name (source-tool-static-library-extension target))]))

(define (source-tool-artifact-stem [source : (& source str)])
  (:cold) : String
  (source-tool-replace-extension (source-tool-fs-basename source) ""))

(define (source-tool-asm-path
  [temp-dir : (& temp-dir str)]
  [source : (& source str)])
  (:cold) : String
  (source-tool-fs-path-join
    temp-dir
    (str_cat.str-cat (source-tool-artifact-stem source) ".s")))

(define (source-tool-obj-path
  [temp-dir : (& temp-dir str)]
  [source : (& source str)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (source-tool-fs-path-join
    temp-dir
    (str_cat.str-cat
      (source-tool-artifact-stem source)
      "."
      (source-tool-object-extension target))))

(define (source-tool-temp-bin-path
  [temp-dir : (& temp-dir str)]
  [source : (& source str)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (source-tool-fs-path-join
    temp-dir
    (str_cat.str-cat
      (source-tool-artifact-stem source)
      (source-tool-executable-extension target))))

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
  [pdb-arg : String]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : ResultSourceToolString
  (let
    [lowered : compiler_driver_core.ResultCompilerDriverLowered
      (source-tool-lower-source
        (& source)
        target
        stdlib-roots
        opt-level
        mode
        cfgs
        pdb-arg
        link-inputs)]
    (match (compiler_driver_core.compiler-driver-emit-lowered-result-with-level-mode-entry-and-crt
      source
      lowered
      target
      true
      mode
      opt-level
      true
      (source-tool-linux-crt-entry? target link-inputs)
      (source-tool-link-inputs-empty? link-inputs))
      [(Ok asm advisories)
        (compiler_driver_core.compiler-driver-print-advisories (& advisories))
        (Ok (source-tool-augment-assembly-for-target asm target))]
      [(Err diag advisories)
        (compiler_driver_core.compiler-driver-print-advisories (& advisories))
        (Err
          (compiler_driver_core.compiler-driver-render-source-diagnostic
            (deref diag)))])))

(defenum SourceToolLinuxDirectObjectEligibility
  (Eligible)
  (Fallback be_state.CompilerDirectObjectFallbackReason))

(defenum ResultSourceToolLinuxDirectObject
  (Ok String)
  (Fallback be_state.CompilerDirectObjectFallbackReason))

;; One ELF capability boundary for source and package artifacts. The package
;; policy preflight must not duplicate these serializer/linkability checks.
(define (source-tool-linux-direct-object-eligibility
  [kind : be_state.CompilerDirectObjectArtifactKind]
  [image : cobj.CompilerObjectImage])
  (:cold) : SourceToolLinuxDirectObjectEligibility
  (cond
    [(not
        (compiler_object_elf.compiler-object-elf-sections-supported?
          image.sections))
      (Fallback ObjectEncoding)]
    [(not
        (compiler_object_elf.compiler-object-elf-relocation-list-supported?
          image.relocations))
      (Fallback ObjectRelocation)]
    [(not
        (and
          (compiler_object_elf.compiler-object-elf-relocation-sites-known?
            image
            image.relocations)
          (compiler_object_elf.compiler-object-elf-text-targets-known? image)
          (compiler_object_elf.compiler-object-elf-text-relocation-count-matches?
            image)))
      (Fallback ObjectFixup)]
    [(not (compiler_object_elf.compiler-object-elf-image-supported? image))
      (Fallback ObjectEncoding)]
    [(match kind
        [(Bin)
          (not
            (or
              (cobj.compiler-object-symbol-list-contains?
                image.symbols
                "_tl_start"
                (Export)
                (Function))
              (cobj.compiler-object-symbol-list-contains?
                image.symbols
                "main"
                (Export)
                (Function))))]
        [(StaticLib) false])
      (Fallback MissingEntrySymbol)]
    [(match kind
        [(Bin)
          (<=
            (compiler_object_elf.compiler-object-elf-section-raw-size
              image
              cobj.text-id)
            0)]
        [(StaticLib) false])
      (Fallback EmptyTextSection)]
    [else Eligible]))

(define (source-tool-render-linux-direct-object
  [kind : be_state.CompilerDirectObjectArtifactKind]
  [image : cobj.CompilerObjectImage])
  (:cold) : ResultSourceToolLinuxDirectObject
  (match (source-tool-linux-direct-object-eligibility
    kind
    (owned_view.compiler-owned-shared-view image))
    [(Fallback reason) (Fallback reason)]
    [(Eligible)
      (match (match kind
        [(Bin) (compiler_object_elf.compiler-object-elf-render image)]
        [(StaticLib)
          (compiler_object_elf.compiler-object-elf-render-archive image)])
        [(Ok object) (Ok object)]
        [(Err _) (Fallback ObjectEncoding)])]))

(define (source-tool-render-linkable-linux-elf-object
  [image : cobj.CompilerObjectImage])
  (:cold) : ResultSourceToolString
  (match (source-tool-render-linux-direct-object Bin image)
    [(Ok object) (Ok object)]
    [(Fallback reason)
      (Err
        (str_cat.str-cat
          "linux direct object unavailable: "
          (be_object.compiler-direct-object-fallback-transcript reason)))]))

(define (source-tool-windows-direct-object-linkable?
  [image : cobj.CompilerObjectImage])
  (:cold) : bool
  (compiler_windows_coff_core.compiler-windows-coff-linkable? image))

(define (source-tool-windows-direct-object-unavailable-message)
  (:cold) : String
  "windows direct object unavailable: object image lacks encoded .text, _tl_start, or Windows runtime entry body")

(define (source-tool-render-linkable-windows-coff-object
  [image : cobj.CompilerObjectImage])
  (:cold) : ResultSourceToolString
  (if (source-tool-windows-direct-object-linkable?
    (owned_view.compiler-owned-shared-view image))
    (Ok (try (compiler_object_coff.compiler-object-coff-render image)))
    (Err (source-tool-windows-direct-object-unavailable-message))))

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
  (source-tool-stdout-write (process.output-stdout output))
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

(define (source-tool-run-command
  [tools : (& native_tools.SourceToolBindings)]
  [role : String]
  [target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand])
  (:cold) : SourceToolCommandStatus
  (source-tool-run-command-for
    tools
    role
    target
    command
    (source-tool-link-inputs-empty)))

;; Run `command`; a failed linker names the declarations behind the libraries
;; it could not find (source-tool-link-failure-notes).
(define (source-tool-run-command-for
  [tools : (& native_tools.SourceToolBindings)]
  [role : String]
  [target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : SourceToolCommandStatus
  (let
    [tool : String (process.command-executable command)]
    [command-to-run : process.ProcessCommand
      (source-tool-execution-command tools command)]
    (match (process.output command-to-run)
      [(OkProcessOutput output)
        (source-tool-forward-output output)
        (if (process.success? output)
          Ok
          (Err
            (str_cat.str-cat
              "Error: "
              role
              " '"
              tool
              "' failed for target "
              (source-tool-target-name target)
              " with status "
              (string.int->string (process.output-status output))
              (let
                [stderr : String (process.output-stderr output)]
                (source-tool-link-failure-notes (& stderr) (& link-inputs))))))]
      [(ErrProcessOutput error)
        (Err
          (str_cat.str-cat
            "Error: failed to run "
            role
            " '"
            tool
            "' for target "
            (source-tool-target-name target)
            ": "
            (process.error-message error)))])))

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
              (set! unsets (source-tool-args-append unsets (string.copy name)))]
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

(define (source-tool-linux-link-search-args [dirs : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (source-tool-decorated-args dirs "-L" "" 0))

(define (source-tool-linux-link-lib-args [libs : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (source-tool-decorated-args libs "-l" "" 0))

(define (source-tool-link-inputs-linux-args [inputs : SourceToolLinkInputs])
  (:cold) : process.ProcessStringList
  (let
    [archives : process.ProcessStringList
      (source-tool-link-inputs-archives inputs)]
    [grouped? : bool (> (process.args-count archives) 0)]
    [inputs-in-order : process.ProcessStringList
      (process.args-append
        (source-tool-linux-link-lib-args (source-tool-link-inputs-libs inputs))
        (process.args-append (source-tool-link-inputs-raw-args inputs) archives))]
    (process.args-append
      (source-tool-linux-link-search-args
        (source-tool-link-inputs-search-dirs inputs))
      (if grouped?
        (process.args-cons
          "-Wl,--start-group"
          (process.args-append
            inputs-in-order
            (process.args-single "-Wl,--end-group")))
        inputs-in-order))))

;; `-z start-stop-gc` stops the `__start_`/`__stop_` references of the abort
;; lookup from keeping every `tl_abort_sites` section: each row then stays only
;; with the function it is linked to.
(define (source-tool-linker-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : process.ProcessCommand
  (let
    [output : process.ProcessStringList
      (process.args-cons
        obj-path
        (process.args-cons "-o" (process.args-single bin-path)))]
    (if (source-tool-linux-crt-entry? (Linux) (& link-inputs))
      (source-tool-bind-command
        (& tools.crt-linker)
        (process.args-cons
          "-no-pie"
          (process.args-cons
            "-Wl,--gc-sections"
            (process.args-cons
              "-Wl,-z,start-stop-gc"
              (process.args-append
                output
                (source-tool-link-inputs-linux-args link-inputs))))))
      (let
        [archives : process.ProcessStringList
          (source-tool-link-inputs-archives (& link-inputs))]
        [inputs : process.ProcessStringList
          (if (source-tool-link-inputs-have-archives? (& link-inputs))
            (process.args-append
              output
              (process.args-cons
                "--start-group"
                (process.args-append
                  archives
                  (process.args-single "--end-group"))))
            output)]
        (source-tool-bind-command
          (& tools.linker)
          (process.args-cons
            "-static"
            (process.args-cons
              "-e"
              (process.args-cons
                "_tl_start"
                (process.args-cons
                  "--gc-sections"
                  (process.args-cons
                    "-z"
                    (process.args-cons "start-stop-gc" inputs)))))))))))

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
  "/STACK:268435456")

(define (source-tool-windows-link-search-args
  [dirs : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (source-tool-decorated-args dirs "/LIBPATH:" "" 0))

(define (source-tool-windows-link-lib-args [libs : process.ProcessStringList])
  (:cold) : process.ProcessStringList
  (source-tool-decorated-args libs "" ".lib" 0))

;; `link.exe` resolves a symbol from any library on the command line, so the
;; archives need no group.
(define (source-tool-link-inputs-windows-args [inputs : SourceToolLinkInputs])
  (:cold) : process.ProcessStringList
  (process.args-append
    (source-tool-windows-link-search-args
      (source-tool-link-inputs-search-dirs inputs))
    (process.args-append
      (source-tool-windows-link-lib-args (source-tool-link-inputs-libs inputs))
      (process.args-append
        (source-tool-link-inputs-raw-args inputs)
        (source-tool-link-inputs-archives inputs)))))

(define (source-tool-windows-linker-args
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : process.ProcessStringList
  (let
    [args : process.ProcessStringList
      (process.args-cons
        obj-path
        (process.args-cons
          (str_cat.str-cat "/OUT:" bin-path)
          (process.args-cons
            "/SUBSYSTEM:CONSOLE"
            (process.args-cons
              "/ENTRY:_tl_start"
              (process.args-cons
                "/NODEFAULTLIB"
                (process.args-cons
                  "/DYNAMICBASE:NO"
                  (process.args-cons
                    (source-tool-windows-stack-reserve-arg)
                    (process.args-append
                      (source-tool-link-inputs-windows-args link-inputs)
                      (source-tool-windows-link-libs)))))))))]
    (process.args-cons
      "/NOLOGO"
      ;; The image timestamp and debug GUID derive from the inputs, so linking
      ;; the same objects again produces the same bytes.
      (process.args-cons
        "/Brepro"
        (process.args-cons
          "/OPT:REF"
          (if debug?
            (process.args-cons "/DEBUG" args)
            args))))))

(define (source-tool-windows-linker-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : ResultSourceToolCommand
  (Ok
    (source-tool-bind-command
      (& tools.linker)
      (source-tool-windows-linker-args obj-path bin-path link-inputs debug?))))

(define (source-tool-archiver-command-many
  [tools : (& native_tools.SourceToolBindings)]
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (source-tool-bind-command
    (& tools.archiver)
    (process.args-cons "rcsD" (process.args-cons archive-path obj-paths))))

(define (source-tool-archiver-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (source-tool-archiver-command-many
    tools
    (process.args-cons obj-path (process.args-empty))
    archive-path))

(define (source-tool-windows-msvc-archiver-args-many
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (process.args-cons
    "/NOLOGO"
    (process.args-cons
      "/Brepro"
      (process.args-cons (str_cat.str-cat "/OUT:" archive-path) obj-paths))))

(define (source-tool-windows-msvc-archiver-args
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (source-tool-windows-msvc-archiver-args-many
    (process.args-cons obj-path (process.args-empty))
    archive-path))

(define (source-tool-windows-llvm-archiver-args-many
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (process.args-cons
    "--format=coff"
    (process.args-cons "rcsD" (process.args-cons archive-path obj-paths))))

(define (source-tool-windows-llvm-archiver-args
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessStringList
  (source-tool-windows-llvm-archiver-args-many
    (process.args-cons obj-path (process.args-empty))
    archive-path))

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

(define (source-tool-windows-archiver-command-many
  [tools : (& native_tools.SourceToolBindings)]
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (let
    [command : String (process.command-executable (& tools.archiver))]
    (cond
      [(source-tool-windows-llvm-archiver-name? (& command))
        (Ok
          (source-tool-bind-command
            (& tools.archiver)
            (source-tool-windows-llvm-archiver-args-many obj-paths archive-path)))]
      [(source-tool-windows-msvc-archiver-name? (& command))
        (Ok
          (source-tool-bind-command
            (& tools.archiver)
            (source-tool-windows-msvc-archiver-args-many obj-paths archive-path)))]
      [else
        (Err
          "TYPELISP_WINDOWS_LIB must resolve to llvm-ar(.exe) or MSVC lib(.exe); deterministic Windows archives require llvm-ar --format=coff rcsD or lib.exe /Brepro")])))

(define (source-tool-windows-archiver-command
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (source-tool-windows-archiver-command-many
    tools
    (process.args-cons obj-path (process.args-empty))
    archive-path))

(define (source-tool-clean-temp
  [temp-dir : String]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [remove-bin : bool])
  (:cold) : unit
  (source-tool-try-remove-file-if-exists asm-path)
  (source-tool-try-remove-file-if-exists obj-path)
  (if remove-bin
    (source-tool-try-remove-file-if-exists bin-path)
    io.OkIoUnit)
  (source-tool-try-remove-dir-if-exists temp-dir)
  unit)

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
          (str_cat.str-cat
            "Error: "
            (source-tool-target-name target)
            " assembler failed for "
            (string.copy asm-path)
            ": "
            message))]
      [(Ok object)
        (source-tool-write-file
          obj-path
          (& object)
          (str_cat.str-cat "Error: cannot write object " (string.copy obj-path)))])))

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
            "Error: cannot read assembly "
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

(define (source-tool-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : SourceToolCommandStatus
  (match target
    [(Linux)
      (source-tool-run-command-for
        tools
        "linker"
        target
        (source-tool-linker-command
          tools
          obj-path
          bin-path
          (owned_view.compiler-owned-shared-view link-inputs))
        link-inputs)]
    [(Windows)
      (let
        [command
          (try
            (source-tool-windows-linker-command
              tools
              obj-path
              bin-path
              (owned_view.compiler-owned-shared-view link-inputs)
              debug?))]
        (source-tool-run-command-for tools "linker" target command link-inputs))]))

(define (source-tool-archive-many
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (match target
    [(Linux)
      (source-tool-run-command
        tools
        "archiver (deterministic Linux archives require rcsD support; use GNU ar or llvm-ar)"
        target
        (source-tool-archiver-command-many tools obj-paths archive-path))]
    [(Windows)
      (let
        [command
          (try
            (source-tool-windows-archiver-command-many
              tools
              obj-paths
              archive-path))]
        (source-tool-run-command tools "archiver" target command))]))

(define (source-tool-archive
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [obj-path : String]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (source-tool-archive-many
    tools
    target
    (process.args-cons obj-path (process.args-empty))
    archive-path))

(define (source-tool-assemble-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (source-tool-assemble
          target
          asm-path
          (owned_view.compiler-owned-shared-view obj-path)))]
    (source-tool-link tools target obj-path bin-path link-inputs debug?)))

(define (source-tool-assemble-text-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [asm : (& asm str)]
  [link-inputs : SourceToolLinkInputs]
  [debug? : bool])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (with-scratch
          (source-tool-assemble-text target (& asm-path) (& obj-path) asm)))]
    (source-tool-link tools target obj-path bin-path link-inputs debug?)))

(define (source-tool-assemble-and-archive
  [tools : (& native_tools.SourceToolBindings)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (source-tool-assemble
          target
          asm-path
          (owned_view.compiler-owned-shared-view obj-path)))]
    (source-tool-archive tools target obj-path archive-path)))

(define (source-tool-write-direct-object-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [bin-path : String]
  [target : be_state.CompilerBackendTarget]
  [link-inputs : SourceToolLinkInputs]
  [obj : String]
  [context : String])
  (:cold) : SourceToolDirectObjectStatus
  (match (source-tool-write-file obj-path obj context)
    [(Err message) (Err message)]
    [(Ok)
      (match (source-tool-link tools target obj-path bin-path link-inputs false)
        [(Ok) Ok]
        [(Err message) (Err message)])]))

(define (source-tool-write-direct-object-and-archive
  [tools : (& native_tools.SourceToolBindings)]
  [obj-path : String]
  [archive-path : String]
  [target : be_state.CompilerBackendTarget]
  [obj : String]
  [context : String])
  (:cold) : SourceToolDirectObjectStatus
  (match (source-tool-write-file obj-path obj context)
    [(Err message) (Err message)]
    [(Ok)
      (match (source-tool-archive tools target obj-path archive-path)
        [(Ok) Ok]
        [(Err message) (Err message)])]))

;; --- One link route ----------------------------------------------------------
;;
;; What a link route compiles: a source file with its stdlib roots and cfg
;; environment and optional PDB argument, a program the caller already
;; lowered (the test harness), or
;; assembly the caller already emitted (doctests).
(defenum SourceToolProgram
  (Source cli_svec.Vec sym_i64_env.SymI64Env String)
  (Lowered
    ir.CompilerIrProgram
    ir.CompilerSourceSpans
    compiler_lower.CompilerLowerState)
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
  (LinkFailed String)
  (Ran process.ProcessOutput)
  (SpawnFailed process.ProcessError))

(define (source-tool-temp-files
  [dir : String]
  [source : (& source str)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : SourceToolTempFiles
  (let
    [asm : String (source-tool-asm-path dir source)]
    [obj : String (source-tool-obj-path dir source target)]
    [bin : String (source-tool-temp-bin-path dir source target)]
    (SourceToolTempFiles dir asm obj bin)))

(define (source-tool-clean-temp-files
  [files : SourceToolTempFiles]
  [remove-bin : bool])
  (:cold) : unit
  (source-tool-clean-temp files.dir files.asm files.obj files.bin remove-bin))

(define (source-tool-program-lowered? [program : (& program SourceToolProgram)])
  (:cold) : bool
  (match program
    [(Lowered _ _ _) true]
    [_ false]))

(define (source-tool-program-assembly?
  [program : (& program SourceToolProgram)])
  (:cold) : bool
  (match program
    [(Assembly _) true]
    [_ false]))

(define (source-tool-program-uses-simd?
  [program : (& program SourceToolProgram)])
  (:cold) : bool
  (match program
    [(Lowered lowered _ _)
      (backend.compiler-backend-program-uses-simd? lowered)]
    [_ false]))

;; Serialize an emitted object image for the target's linker, or say why the
;; program has to take the assembly route instead.
(define (source-tool-render-object-result
  [target : be_state.CompilerBackendTarget]
  [result : compiler_driver_core.ResultCompilerDriverObject])
  (:cold) : ResultSourceToolString
  (match result
    [(Ok image advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (match target
        [(Linux) (source-tool-render-linkable-linux-elf-object image)]
        [(Windows) (source-tool-render-linkable-windows-coff-object image)])]
    [(Unavailable category _)
      (Err (be_object.compiler-direct-object-fallback-category category))]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (Err
        (compiler_driver_core.compiler-driver-render-source-diagnostic
          (deref diag)))]))

;; Emit a source or lowered program as a direct object. The lowered emitter
;; encodes scalar IR.
(define (source-tool-emit-object
  [source : String]
  [program : SourceToolProgram]
  [target : be_state.CompilerBackendTarget]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : ResultSourceToolString
  (match program
    [(Source stdlib-roots cfgs pdb-arg)
      (let
        [lowered : compiler_driver_core.ResultCompilerDriverLowered
          (source-tool-lower-source
            (& source)
            target
            stdlib-roots
            opt-level
            mode
            cfgs
            pdb-arg
            link-inputs)]
        (source-tool-render-object-result
          target
          (compiler_driver_core.compiler-driver-emit-lowered-result-object-image-with-level-mode-entry-and-crt
            source
            lowered
            target
            true
            mode
            opt-level
            true
            (source-tool-linux-crt-entry? target link-inputs)
            (source-tool-link-inputs-empty? link-inputs))))]
    [(Lowered lowered spans lower-state)
      (source-tool-render-object-result
        target
        (compiler_driver_core.compiler-driver-emit-lowered-object-image-with-level-mode-entry-and-crt
          (ast.ast-node-pool-reader-context-current)
          source
          lowered
          spans
          target
          true
          mode
          opt-level
          true
          (source-tool-linux-crt-entry? target link-inputs)
          lower-state))]
    [(Assembly _) (Err "assembly has no direct object route")]))

;; The direct object route, taken only when TYPELISP_{LINUX,WINDOWS}_DIRECT_OBJECT
;; enables it for the target and no debug information is requested. Lowered
;; programs take it in scalar mode or in baseline SSE2 mode when the lowered IR
;; has zero SIMD instructions; SIMD programs go to assembly with their mode
;; intact instead of pairing vector IR with the scalar object encoder (#7030).
(define (source-tool-try-direct-object-and-link
  [tools : (& native_tools.SourceToolBindings)]
  [request : SourceToolLinkRequest])
  (:cold) : SourceToolDirectObjectStatus
  (let
    [lowered : bool (source-tool-program-lowered? (& request.program))]
    [link-inputs : SourceToolLinkInputs request.link-inputs]
    (if (and
      (not request.debug-info)
      tools.direct-object
      (not (source-tool-program-assembly? (& request.program)))
      (or
        (not lowered)
        (be_state.compiler-backend-mode-scalar? request.mode)
        (and
          (be_state.compiler-backend-mode-sse2? request.mode)
          (not (source-tool-program-uses-simd? (& request.program))))))
      (match (source-tool-emit-object
        request.source
        request.program
        request.target
        request.opt-level
        request.mode
        (&mut link-inputs))
        [(Ok obj)
          (source-tool-write-direct-object-and-link
            tools
            request.files.obj
            request.files.bin
            request.target
            (source-tool-link-inputs-with-hydrated-archives link-inputs)
            obj
            (if lowered
              "test: failed to write direct object artifact"
              "source-tool: failed to write direct object artifact"))]
        [(Err message) (Unavailable message)])
      (Unavailable "direct object disabled"))))

;; Emit the final assembly for the target assembler.
(define (source-tool-emit-program-assembly
  [source : String]
  [program : SourceToolProgram]
  [target : be_state.CompilerBackendTarget]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : (&mut SourceToolLinkInputs)])
  (:cold) : ResultSourceToolString
  (match program
    [(Source stdlib-roots cfgs pdb-arg)
      (source-tool-emit-assembly
        source
        target
        stdlib-roots
        opt-level
        mode
        cfgs
        pdb-arg
        link-inputs)]
    [(Lowered lowered spans lower-state)
      (match (compiler_driver_core.compiler-driver-emit-lowered-with-level-and-mode
        source
        lowered
        spans
        target
        true
        mode
        opt-level
        lower-state)
        [(Ok asm advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))
          (Ok (source-tool-augment-assembly-for-target asm target))]
        [(Err diag advisories)
          (compiler_driver_core.compiler-driver-print-advisories (& advisories))
          (Err
            (compiler_driver_core.compiler-driver-render-source-diagnostic
              (deref diag)))])]
    [(Assembly asm) (Ok asm)]))

;; Compile `request`'s program and link it into `request.files.bin`: through a
;; direct object when that route is enabled and the object is linkable, else
;; through the target's assembly route.
(define (source-tool-link-program [request : SourceToolLinkRequest])
  (:cold) : SourceToolCommandStatus
  (let
    [tools : native_tools.SourceToolBindings
      (load.compiler-load-native-bindings
        (compiler_driver_core.compiler-driver-target-cfg-from-backend
          request.target))]
    [lower-owner : i64
      (match (& request.program)
        [(Lowered _ _ owner) owner.address]
        [_ 0])]
    [result : SourceToolCommandStatus
      (match (source-tool-try-direct-object-and-link
        (& tools)
        (owned_view.compiler-owned-shared-view request))
        [(Ok) Ok]
        [(Err message) (Err message)]
        [(Unavailable _)
          (let
            [link-inputs : SourceToolLinkInputs request.link-inputs]
            (match (source-tool-emit-program-assembly
              request.source
              request.program
              request.target
              request.opt-level
              request.mode
              (&mut link-inputs))
              [(Err message) (Err message)]
              [(Ok asm)
                (match (source-tool-write-file
                  request.files.asm
                  (& asm)
                  request.write-context)
                  [(Err message) (Err message)]
                  [(Ok)
                    (let
                      [effective-link-inputs : SourceToolLinkInputs
                        (source-tool-link-inputs-with-hydrated-archives
                          link-inputs)]
                      (source-tool-assemble-text-and-link
                        (& tools)
                        request.target
                        request.files.asm
                        request.files.obj
                        request.files.bin
                        (& asm)
                        effective-link-inputs
                        request.debug-info))])]))])]
    ;; Both direct output and every assembly fallback/error have finished
    ;; reading lowered IR before its exact owner can be retired.
    (unless
      (= lower-owner 0)
      (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
        (compiler_lower.compiler-lower-state-from-address lower-owner)))
    result))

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
            (process.inherit command)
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

;; A Windows `/DEBUG` link names its PDB after `/OUT`. Name it after the
;; destination instead, so the PDB keeps its place and embedded path.
(define (source-tool-pdb-arg-for-destination
  [target : be_state.CompilerBackendTarget]
  [link-dir : (& SourceToolLinkDestination)]
  [destination : (& str)]
  [debug? : bool])
  (:cold) : String
  (match target
    [(Windows)
      (match link-dir
        [(Private _)
          (if debug?
            (str_cat.str-cat
              "/PDB:"
              (source-tool-replace-extension (string.copy destination) ".pdb"))
            "")]
        [_ ""])]
    [(Linux) ""]))

;; Move a privately linked output onto its destination.
(define (source-tool-publish-linked-output
  [link-dir : (& link-dir SourceToolLinkDestination)]
  [linked : (& linked str)]
  [destination : (& destination str)])
  (:cold) : SourceToolCommandStatus
  (match link-dir
    [(Private _)
      (match (fs.try-atomic-replace linked destination)
        [(OkIoUnit) (Ok)]
        [(ErrIoUnit error)
          (Err
            (str_cat.str-cat
              "build: failed to replace "
              (string.copy destination)
              ": "
              (io.error-message error)))])]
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
              [(OkIoString _) (io.print-error message)]
              [(ErrIoString _)
                (io.print-error
                  (compiler_driver_core.compiler-driver-render-source-diagnostic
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
                (source-tool-pdb-arg-for-destination
                  target
                  (& link-dir)
                  (& destination)
                  debug?))
              target
              opt-level
              mode
              debug?
              link-inputs
              (owned_view.compiler-owned-shared-view files)
              "build: failed to write assembly artifact"))
            [(Err message)
              (io.print-error message)
              1]
            [(Ok)
              (match (source-tool-publish-linked-output
                (& link-dir)
                (& files.bin)
                (& destination))
                [(Err message)
                  (io.print-error message)
                  1]
                [(Ok)
                  (unless
                    (user_config.user-config-quiet?)
                    (io.print-format
                      "{}"
                      (str_cat.str-cat "Built " destination "\n")))
                  0])])])]
    (source-tool-clean-temp-files files false)
    (match link-dir
      [(Private dir) (source-tool-remove-private-link-dir (& dir))]
      [_ unit])
    status))

(define (source-tool-build-source
  [source : String]
  [output : String]
  [has-output : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfg-names : cli_svec.Vec]
  [opt-level : i64]
  [mode : be_state.CompilerBackendMode]
  [link-inputs : SourceToolLinkInputs])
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
        temp-dir)]
    [(Err message)
      (io.print-error
        (str_cat.str-cat "build: failed to create temp dir: " message))
      1]))

;: Run a user-facing executable while leaving child stdout/stderr connected to
;: the caller for live progress output.
(define (source-tool-run-executable-inherit
  [bin-path : String]
  [target : be_state.CompilerBackendTarget]
  [runtime-args : process.ProcessStringList])
  (:cold) : process.ResultProcessOutput
  (process.inherit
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
            "")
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
          (io.print-error message)
          1]
        [(Ran output)
          (let
            [status : i64 (process.output-status output)]
            (unless stream-output (source-tool-forward-output output))
            status)]
        [(SpawnFailed error)
          (io.print-error
            (str_cat.str-cat
              "Error: failed to run executable '"
              (owned_view.compiler-owned-shared-view files.bin)
              "' for target "
              (source-tool-target-name target)
              ": "
              (process.error-message error)))
          1])]
    (source-tool-clean-temp-files files true)
    status))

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
        temp-dir)]
    [(Err message)
      (io.print-error
        (str_cat.str-cat "run: failed to create temp dir: " message))
      1]))

(define (source-tool-worker-append-option
  [args : process.ProcessStringList]
  [flag : String]
  [value : String]) : process.ProcessStringList
  (source-tool-args-append (source-tool-args-append args flag) value))

(define (source-tool-worker-append-values
  [args : process.ProcessStringList]
  [roots : (& roots cli_svec.Vec)]
  [flag : String]) : process.ProcessStringList
  (let
    [n : i64 (cli_svec.len (& roots))]
    [out : process.ProcessStringList args]
    (for [i (iterator.range 0 n)]
      (set!
        out
        (source-tool-worker-append-option
          out
          (string.copy (& flag))
          (cli_svec.get (& roots) i ""))))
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
            (source-tool-args-append args "--resolved-dep")
            dep.alias)
          dep.path)
        deps
        (+ index 1)))))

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
            (string.copy field))
          (fs.string-vector-get values index ""))))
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
              (string.copy (& manifest.version)))
            (match manifest.kind
              [(CompilerPkgKindLib) "lib"]
              [(CompilerPkgKindBin) "bin"]))
          (string.copy (& manifest.entry)))
        (string.copy (& manifest.source-digest)))]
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
          (load.resolved-compiler-origin-reason (array-ref scalars i)))))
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

(define (source-tool-worker-append-invocation
  [args : process.ProcessStringList]
  [paths : (& cli_option.CompilerInvocationPaths)]) : process.ProcessStringList
  (let
    [values : (Array String 15)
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
        (string.copy (& paths.native-tools.git)))]
    [out : process.ProcessStringList
      (source-tool-args-append args "--worker-invocation")]
    (for [index (iterator.range 0 (array-length values))]
      (set!
        out
        (source-tool-args-append out (string.copy (& (array-ref values index))))))
    (set!
      out
      (source-tool-worker-append-option
        out
        "--worker-lock-controls"
        (string.copy (& paths.lock-controls.fault))))
    (set!
      out
      (source-tool-args-append out (string.copy (& paths.lock-controls.pause))))
    (set!
      out
      (match (& paths.lock-controls.release-file)
        [(EnvNoString)
          (source-tool-args-append (source-tool-args-append out "0") "")]
        [(EnvSomeString path)
          (source-tool-args-append
            (source-tool-args-append out "1")
            (string.copy path))]))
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
            (process.env-name-ref rows index))
          (process.env-value-ref rows index)))))
  args)

(defenum ResultSourceToolBindings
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
        (source-tool-args-append
          (source-tool-worker-append-option
            args
            "--worker-tools"
            (process.command-executable (& tools.linker)))
          (process.command-executable (& tools.crt-linker)))
        (process.command-executable (& tools.archiver)))
      (if tools.direct-object
        "1"
        "0")))
  (set! args (source-tool-args-append args (string.copy (& tools.cwd))))
  (let
    [origins : (Array String 5)
      (array
        (string.copy (& tools.origins.assembler))
        (string.copy (& tools.origins.linker))
        (string.copy (& tools.origins.crt-linker))
        (string.copy (& tools.origins.archiver))
        (string.copy (& tools.origins.direct-object)))]
    (for [i (iterator.range 0 (array-length origins))]
      (set!
        args
        (source-tool-args-append args (string.copy (& (array-ref origins i)))))))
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
            (load.compiler-load-render-manifest-diagnostic (deref diag)))]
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
            (string.copy path))
          (match manifest.kind
            [(CompilerPkgKindBin) "bin"]
            [(CompilerPkgKindLib) "lib"]))
        (string.copy (& manifest.entry)))
      (string.copy (& manifest.entry-boundary)))
    (string.int->string (string.string-length (& manifest.source-text)))))

(defstruct SourceToolWorkerPayload
  (headers process.ProcessStringList)
  (bytes byte_buf.ByteBuf))

(defenum ResultSourceToolWorkerPayload
  (Ok SourceToolWorkerPayload)
  (Err String))

(define (source-tool-dependency-error [alias : (& str)] [message : String]) : String
  (str_cat.str-cat "dependency `" (string.copy alias) "`: " message))

(define (source-tool-worker-append-input
  [payload : SourceToolWorkerPayload]
  [input : (& load.CompilerPackageManifestInput)]) : ResultSourceToolWorkerPayload
  (match (& input.value)
    [(Rejected alias _ rendered _)
      (Err
        (source-tool-dependency-error
          alias
          (str_cat.str-cat "invalid package manifest: " (string.copy rendered))))]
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
(define (source-tool-frame-worker-command
  [command : process.ProcessCommand]
  [payload : byte_buf.ByteBuf]) : process.ProcessCommand
  (let
    [prefix : i64
      (if (string.eq (& (array-ref command.argv.slots 0)) "build")
        2
        1)]
    [count : i64 (array-length command.argv.slots)]
    [prefs : user_config.UserConfig (user_config.user-config-values)]
    [items : (__tl_dyn-array json.Json)
      (__tl_make-array json.Json (+ 4 (- count prefix)))]
    [argv : cli_svec.Vec (cli_svec.new)]
    (for [i (iterator.range 0 prefix)]
      (cli_svec.push-ref!
        (&mut argv)
        (string.copy (& (array-ref command.argv.slots i)))))
    (set! (array-ref items 0) (json.JsonString (string.int->string prefs.jobs)))
    (set! (array-ref items 1) (json.JsonString prefs.colour))
    (set! (array-ref items 2) (json.JsonString prefs.verbosity))
    (set! (array-ref items 3) (json.JsonString prefs.cache-dir))
    (for [i (iterator.range prefix count)]
      (set!
        (array-ref items (+ 4 (- i prefix)))
        (json.JsonString (string.copy (& (array-ref command.argv.slots i))))))
    (let
      [header : String
        (json.stringify
          (json.JsonArray (box (json.JsonSeq items (+ 4 (- count prefix))))))]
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
              (< items.len 4)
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
            (set! args.next 4)
            (set! args.count items.len)
            (user_config.user-config-install!
              (user_config.UserConfig
                (string.>int (& (cli_svec.get (& args.framed) 0 "")))
                (cli_svec.get (& args.framed) 1 "")
                (cli_svec.get (& args.framed) 2 "")
                (cli_svec.get (& args.framed) 3 ""))))]
        [_ (cli_option.cli-args-fail! args "build: invalid worker header")])]))

(define (source-tool-command-with-manifest-inputs
  [command : process.ProcessCommand]
  [state : (& load.CompilerLoadSessionState)]
  [start : i64]) : ResultSourceToolCommand
  (let
    [payload : SourceToolWorkerPayload
      (SourceToolWorkerPayload (process.args-empty) (byte_buf.new))]
    (for [index (iterator.range start (array-length state.manifests))]
      (match (source-tool-worker-append-input
        payload
        (& (array-ref state.manifests index)))
        [(Ok next) (set! payload next)]
        [(Err message) (return (Err message))]))
    (Ok
      (source-tool-frame-worker-command
        (process.command-with-args command payload.headers)
        payload.bytes))))

(define (source-tool-build-package-deps-only!
  [manifest-path : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [options : (& cli_option.CliCompileOptions)]
  [manifest : (& load.CompilerPkgManifest)])
  (:cold) : SourceToolCommandStatus
  (when
    (or
      (= (load.compiler-pkg-dep-list-count (& manifest.deps.ordered)) 0)
      options.paths.force-dependency-source)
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
        (pkg_profile.package-profile-name
          (pkg_profile.clone-package-profile (& options.profile))))]
    [a2 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append a1 "--manifest-path")
        (string.copy manifest-path))]
    [a3 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append a2 "--target")
        (cli_option.cli-option-target-name target))]
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings
        (& options.paths.native-tools)
        (target_cfg.clone-compiler-target-cfg (& target)))]
    [worker-paths : cli_option.CompilerInvocationPaths
      (cli_option.clone-compiler-invocation-paths (& options.paths))]
    [opts : process.ProcessStringList
      (source-tool-worker-append-manifest a3 manifest)]
    ;; The subprocess runs the unified compiler image with a build subcommand.
    (set! worker-paths.executable (string.copy (& exe)))
    (set!
      worker-paths.origins.program
      (string.copy (& worker-paths.origins.image-path)))
    (set! worker-paths.unified-worker true)
    (set!
      opts
      (source-tool-worker-append-tools
        (source-tool-worker-append-invocation opts (& worker-paths))
        (& tools)))
    (when
      options.has-opt-level
      (set!
        opts
        (source-tool-args-append
          (source-tool-args-append opts "--opt-level")
          (cli_option.cli-option-opt-level-name options.opt-level))))
    (when
      options.has-backend-mode
      (set!
        opts
        (source-tool-args-append
          (source-tool-args-append opts "--backend-mode")
          (cli_option.cli-option-backend-mode-name
            (cli_option.clone-cli-backend-mode (& options.backend-mode))))))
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
        (try
          (source-tool-command-with-manifest-inputs
            (process.command-with-cwd
              (process.command exe args)
              (string.copy (& options.paths.cwd)))
            (& (load.compiler-load-serial-test-session-state))
            1))]
      (match (process.output command)
        [(ErrProcessOutput error)
          (Err
            (str_cat.str-cat
              "failed to build package dependencies: "
              (process.error-message error)))]
        [(OkProcessOutput output)
          (if (= (process.output-status output) 0)
            Ok
            (let
              [stderr-text : String (process.output-stderr output)]
              [stdout-text : String (process.output-stdout output)]
              (Err
                (if (> (string.string-length (& stderr-text)) 0)
                  stderr-text
                  (if (> (string.string-length (& stdout-text)) 0)
                    stdout-text
                    "failed to build package dependencies")))))]))))