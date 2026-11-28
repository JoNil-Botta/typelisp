(import compiler_dependency_tlci)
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
(import tli_cli_core as tli_cli)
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
(import stdlib.env)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.msvc)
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
  (source-tool-resolve-command "git"))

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

(define (source-tool-has-path-separator? [path : (& path str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length path)]
    [i : i64 0]
    [found : bool false]
    (while (and (< i n) (not found))
      (if (source-tool-path-separator? (string.string-ref path i))
        (set! found true)
        unit)
      (+= i 1))
    found))

(define (source-tool-path-entry-command [dir : String] [tool : String])
  (:cold) : String
  (if (= (string.string-length dir) 0)
    tool
    (source-tool-fs-path-join dir tool)))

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

(define (source-tool-path-command-exists? [candidate : (& candidate str)])
  (:cold) : bool
  (match (source-tool-try-file-exists? candidate)
    [(OkIoBool exists) exists]
    [(ErrIoBool _) false]))

(define (source-tool-windows-host?)
  (:cold) : bool
  (string.eq (env.path-separator) ";"))

(define (source-tool-windows-exe-candidate [candidate : String])
  (:cold) : String
  (if (source-tool-windows-host?)
    (str_cat.str-cat candidate ".exe")
    candidate))

(define (source-tool-find-command-on-path-from
  [tool : String]
  [paths : env.EnvStringList])
  (:cold) : String
  (for [index (iterator.range 0 (env.string-list-count paths))]
    (let
      [candidate : String
        (source-tool-path-entry-command
          (env.string-list-ref paths index)
          (owned_view.compiler-owned-shared-view tool))]
      (if (source-tool-path-command-exists? candidate)
        (return candidate)
        (let
          [exe-candidate : String
            (source-tool-windows-exe-candidate
              (owned_view.compiler-owned-shared-view candidate))]
          (when
            (and
              (not (string.eq exe-candidate candidate))
              (source-tool-path-command-exists? exe-candidate))
            (return exe-candidate))))))
  tool)

(define (source-tool-find-command-on-path
  [tool : String]
  [paths : env.EnvStringList])
  (:cold) : String
  (source-tool-find-command-on-path-from tool paths))

(define (source-tool-resolve-command [tool : String])
  (:cold) : String
  (if (source-tool-has-path-separator? tool)
    tool
    (let
      [name : String "PATH"]
      (match (env.path-list (& name))
        [(EnvSomeStringList paths)
          (source-tool-find-command-on-path tool paths)]
        [(EnvNoStringList) tool]))))

(define (source-tool-env-command-or-default
  [name : String]
  [default-command : String])
  (:cold) : String
  (match (env.get (& name))
    [(EnvSomeString value)
      (if (string.eq value "")
        default-command
        value)]
    [(EnvNoString) default-command]))

(define (source-tool-resolved-env-command-or-default
  [name : String]
  [default-command : String])
  (:cold) : String
  (source-tool-resolve-command
    (source-tool-env-command-or-default name default-command)))

(define (source-tool-env-command-set? [name : String])
  (:cold) : bool
  (match (env.get (& name))
    [(EnvSomeString value) (not (string.eq value ""))]
    [(EnvNoString) false]))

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
  (match (fs.try-create-temp-dir (& prefix))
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

(define (source-tool-linux-direct-object-env-name)
  (:cold) : String
  "TYPELISP_LINUX_DIRECT_OBJECT")

(define (source-tool-linux-direct-object-enabled?)
  (:cold) : bool
  (source-tool-env-command-set? (source-tool-linux-direct-object-env-name)))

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

(define (source-tool-windows-direct-object-env-name)
  (:cold) : String
  "TYPELISP_WINDOWS_DIRECT_OBJECT")

(define (source-tool-windows-direct-object-enabled?)
  (:cold) : bool
  (source-tool-env-command-set? (source-tool-windows-direct-object-env-name)))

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
  [role : String]
  [target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand])
  (:cold) : SourceToolCommandStatus
  (source-tool-run-command-for
    role
    target
    command
    (source-tool-link-inputs-empty)))

;; Run `command`; a failed linker names the declarations behind the libraries
;; it could not find (source-tool-link-failure-notes).
(define (source-tool-run-command-for
  [role : String]
  [target : be_state.CompilerBackendTarget]
  [command : process.ProcessCommand]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : SourceToolCommandStatus
  (let
    [tool : String (process.command-executable command)]
    [command-to-run : process.ProcessCommand
      (source-tool-command-for-target target command)]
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
      (process.command
        (source-tool-env-command-or-default
          "TYPELISP_LINUX_CC"
          (source-tool-env-command-or-default
            "CC"
            (source-tool-resolve-command "cc")))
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
        (process.command
          (source-tool-resolve-command "ld")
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
  [link-inputs : SourceToolLinkInputs])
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
          (if (ir.compiler-debug-info-enabled?)
            (process.args-cons "/DEBUG" args)
            args))))))

(define (source-tool-windows-linker-fallback-command
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : process.ProcessCommand
  (process.command
    (source-tool-resolved-env-command-or-default
      "TYPELISP_WINDOWS_LINK"
      (source-tool-resolve-command "lld-link"))
    (source-tool-windows-linker-args obj-path bin-path link-inputs)))

(define (source-tool-windows-linker-command
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : ResultSourceToolCommand
  (if (source-tool-env-command-set? "TYPELISP_WINDOWS_LINK")
    (Ok
      (source-tool-windows-linker-fallback-command
        obj-path
        bin-path
        link-inputs))
    (let
      [target : String "x86_64-pc-windows-msvc"]
      [tool : String "link.exe"]
      (match (msvc.find-tool (& target) (& tool))
        [(OkMsvcTool resolved-tool)
          (Ok
            (process.command-with-env-list
              (process.command
                (msvc.tool-executable resolved-tool)
                (source-tool-windows-linker-args obj-path bin-path link-inputs))
              (msvc.tool-process-env resolved-tool)))]
        [(ErrMsvcTool _)
          (Ok
            (source-tool-windows-linker-fallback-command
              obj-path
              bin-path
              link-inputs))]))))

(define (source-tool-archiver-command-many
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (process.command
    (source-tool-resolve-command "ar")
    (process.args-cons "rcsD" (process.args-cons archive-path obj-paths))))

(define (source-tool-archiver-command
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (source-tool-archiver-command-many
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

(define (source-tool-windows-llvm-archiver-command
  [command : String]
  [obj-path : String]
  [archive-path : String])
  (:cold) : process.ProcessCommand
  (process.command
    command
    (source-tool-windows-llvm-archiver-args obj-path archive-path)))

(define (source-tool-windows-override-archiver-command-many
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (let
    [name : String "TYPELISP_WINDOWS_LIB"]
    [command : String
      (source-tool-resolved-env-command-or-default
        name
        (source-tool-resolve-command "llvm-ar"))]
    (cond
      [(source-tool-windows-llvm-archiver-name? command)
        (Ok
          (process.command
            command
            (source-tool-windows-llvm-archiver-args-many obj-paths archive-path)))]
      [(source-tool-windows-msvc-archiver-name? command)
        (Ok
          (process.command
            command
            (source-tool-windows-msvc-archiver-args-many obj-paths archive-path)))]
      [else
        (Err
          "TYPELISP_WINDOWS_LIB must resolve to llvm-ar(.exe) or MSVC lib(.exe); deterministic Windows archives require llvm-ar --format=coff rcsD or lib.exe /Brepro")])))

(define (source-tool-windows-archiver-command-many
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (if (source-tool-env-command-set? "TYPELISP_WINDOWS_LIB")
    (source-tool-windows-override-archiver-command-many obj-paths archive-path)
    (let
      [target : String "x86_64-pc-windows-msvc"]
      [tool : String "lib.exe"]
      (match (msvc.find-tool (& target) (& tool))
        [(OkMsvcTool resolved-tool)
          (Ok
            (process.command-with-env-list
              (process.command
                (msvc.tool-executable resolved-tool)
                (source-tool-windows-msvc-archiver-args-many
                  obj-paths
                  archive-path))
              (msvc.tool-process-env resolved-tool)))]
        [(ErrMsvcTool _)
          (Ok
            (process.command
              (source-tool-resolve-command "llvm-ar")
              (source-tool-windows-llvm-archiver-args-many
                obj-paths
                archive-path)))]))))

(define (source-tool-windows-archiver-command
  [obj-path : String]
  [archive-path : String])
  (:cold) : ResultSourceToolCommand
  (source-tool-windows-archiver-command-many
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
  [target : be_state.CompilerBackendTarget]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : SourceToolCommandStatus
  (match target
    [(Linux)
      (source-tool-run-command-for
        "linker"
        target
        (source-tool-linker-command
          obj-path
          bin-path
          (owned_view.compiler-owned-shared-view link-inputs))
        link-inputs)]
    [(Windows)
      (let
        [command
          (try
            (source-tool-windows-linker-command
              obj-path
              bin-path
              (owned_view.compiler-owned-shared-view link-inputs)))]
        (source-tool-run-command-for "linker" target command link-inputs))]))

(define (source-tool-archive-many
  [target : be_state.CompilerBackendTarget]
  [obj-paths : process.ProcessStringList]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (match target
    [(Linux)
      (source-tool-run-command
        "archiver (deterministic Linux archives require rcsD support; use GNU ar or llvm-ar)"
        target
        (source-tool-archiver-command-many obj-paths archive-path))]
    [(Windows)
      (let
        [command
          (try
            (source-tool-windows-archiver-command-many obj-paths archive-path))]
        (source-tool-run-command "archiver" target command))]))

(define (source-tool-archive
  [target : be_state.CompilerBackendTarget]
  [obj-path : String]
  [archive-path : String])
  (:cold) : SourceToolCommandStatus
  (source-tool-archive-many
    target
    (process.args-cons obj-path (process.args-empty))
    archive-path))

(define (source-tool-assemble-and-link
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (source-tool-assemble
          target
          asm-path
          (owned_view.compiler-owned-shared-view obj-path)))]
    (source-tool-link target obj-path bin-path link-inputs)))

(define (source-tool-assemble-text-and-link
  [target : be_state.CompilerBackendTarget]
  [asm-path : String]
  [obj-path : String]
  [bin-path : String]
  [asm : (& asm str)]
  [link-inputs : SourceToolLinkInputs])
  (:cold) : SourceToolCommandStatus
  (let
    [_
      (try
        (with-scratch
          (source-tool-assemble-text target (& asm-path) (& obj-path) asm)))]
    (source-tool-link target obj-path bin-path link-inputs)))

(define (source-tool-assemble-and-archive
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
    (source-tool-archive target obj-path archive-path)))

(define (source-tool-write-direct-object-and-link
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
      (match (source-tool-link target obj-path bin-path link-inputs)
        [(Ok) Ok]
        [(Err message) (Err message)])]))

(define (source-tool-write-direct-object-and-archive
  [obj-path : String]
  [archive-path : String]
  [target : be_state.CompilerBackendTarget]
  [obj : String]
  [context : String])
  (:cold) : SourceToolDirectObjectStatus
  (match (source-tool-write-file obj-path obj context)
    [(Err message) (Err message)]
    [(Ok)
      (match (source-tool-archive target obj-path archive-path)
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
  [request : SourceToolLinkRequest])
  (:cold) : SourceToolDirectObjectStatus
  (let
    [lowered : bool (source-tool-program-lowered? (& request.program))]
    [link-inputs : SourceToolLinkInputs request.link-inputs]
    (if (and
      (not (ir.compiler-debug-info-enabled?))
      (match request.target
        [(Linux) (source-tool-linux-direct-object-enabled?)]
        [(Windows) (source-tool-windows-direct-object-enabled?)])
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
    [lower-owner : i64
      (match (& request.program)
        [(Lowered _ _ owner) owner.address]
        [_ 0])]
    [result : SourceToolCommandStatus
      (match (source-tool-try-direct-object-and-link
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
                        request.target
                        request.files.asm
                        request.files.obj
                        request.files.bin
                        (& asm)
                        effective-link-inputs))])]))])]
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
  [destination : (& str)])
  (:cold) : String
  (match target
    [(Windows)
      (match link-dir
        [(Private _)
          (if (ir.compiler-debug-info-enabled?)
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
                  (& destination)))
              target
              opt-level
              mode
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
                  (io.print-format
                    "{}"
                    (str_cat.str-cat "Built " destination "\n"))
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

(define (source-tool-append-opt-values
  [args : process.ProcessStringList]
  [flag : String]
  [values : (& cli_svec.Vec)])
  (:cold) : process.ProcessStringList
  (let
    [out : process.ProcessStringList args]
    (for [i (iterator.range 0 (cli_svec.len values))]
      (set!
        out
        (source-tool-args-append
          (source-tool-args-append out (string.copy (& flag)))
          (cli_svec.get values i ""))))
    out))

(define (source-tool-build-package-deps-only!
  [manifest-path : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [options : (& cli_option.CliCompileOptions)]
  [deps : (& load.CompilerPkgDeps)])
  (:cold) : SourceToolCommandStatus
  (when
    (or
      (= (load.compiler-pkg-dep-list-count (& deps.ordered)) 0)
      (compiler_dependency_tlci.compiler-dependency-tlci-force-source?))
    (return (Ok)))
  (let
    [exe-raw : String (tli_cli.tli-executable-path)]
    [exe : String
      (if (> (string.string-length (& exe-raw)) 0)
        exe-raw
        (io.arg 0))]
    [a0 : process.ProcessStringList
      (source-tool-args-append (process.args-empty) "build")]
    [a1 : process.ProcessStringList
      (source-tool-args-append
        (source-tool-args-append
          (source-tool-args-append a0 "--deps-only")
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
    [sysroot : tli_cli.TliSysrootOptions (tli_cli.tli-active-sysroot-options)]
    [a5 : process.ProcessStringList
      (if (> (string.string-length (& sysroot.explicit-root)) 0)
        (source-tool-args-append
          (source-tool-args-append a3 "--sysroot")
          sysroot.explicit-root)
        a3)]
    [a6 : process.ProcessStringList
      (if sysroot.disabled
        (source-tool-args-append a5 "--no-prebuilt-stdlib")
        a5)]
    [opts : process.ProcessStringList a6]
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
      (set! opts (source-tool-args-append opts "--debug")))
    (let
      [a7 : process.ProcessStringList
        (source-tool-append-opt-values
          opts
          "--stdlib-root"
          (& options.stdlib-roots))]
      [args : process.ProcessStringList
        (source-tool-append-opt-values a7 "--cfg" (& options.cfgs))]
      (match (process.output (process.command exe args))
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