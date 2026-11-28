;; Native tool selections acquired before compiler or package work begins.
(import stdlib.clone as clone_gen)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.msvc)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.iterator)
(import compiler_target_cfg_core as target_cfg)

(defstruct CompilerHostSetting
  (value String)
  (origin String))

(define (compiler-invocation-path [path : (& str)] [cwd : (& str)]) : String
  (if (fs.path-absolute? path)
    (fs.path-normalize path)
    (fs.path-normalize (& (fs.path-join cwd path)))))

(define (source-tool-has-path-separator? [path : (& path str)]) : bool
  (let
    [n : i64 (string.string-length path)]
    [i : i64 0]
    [found : bool false]
    (while (and (< i n) (not found))
      (if (fs.path-separator? (string.string-ref path i))
        (set! found true)
        unit)
      (+= i 1))
    found))

(define (source-tool-path-command-exists? [candidate : (& candidate str)]) : bool
  (match (io.try-file-exists? candidate)
    [(OkIoBool exists) exists]
    [(ErrIoBool _) false]))

(define (source-tool-find-command-on-path
  [tool : (& str)]
  [paths : (& env.EnvStringList)]
  [cwd : (& str)]) : String
  (for [index (iterator.range 0 (env.string-list-count paths))]
    (let
      [dir : String
        (compiler-invocation-path (& (env.string-list-ref paths index)) cwd)]
      [candidate : String (fs.path-join (& dir) tool)]
      (when (source-tool-path-command-exists? (& candidate)) (return candidate))
      (when
        (fs.windows?)
        (let
          [executable : String (str_cat.str-cat candidate ".exe")]
          (when
            (source-tool-path-command-exists? (& executable))
            (return executable))))))
  (string.copy tool))

(define (source-tool-environment-setting
  [name : String]
  [fallback : CompilerHostSetting]) : CompilerHostSetting
  (let
    [value : String (env.var-value (& name))]
    (if (string.eq value "")
      fallback
      (CompilerHostSetting value name))))

(define (source-tool-env-command-set? [name : String]) : bool
  (match (env.get (& name))
    [(EnvSomeString value) (not (string.eq value ""))]
    [(EnvNoString) false]))

(define (source-tool-linux-direct-object-env-name) : String
  "TYPELISP_LINUX_DIRECT_OBJECT")

(define (source-tool-linux-direct-object-enabled?) : bool
  (source-tool-env-command-set? (source-tool-linux-direct-object-env-name)))

(define (source-tool-windows-direct-object-env-name) : String
  "TYPELISP_WINDOWS_DIRECT_OBJECT")

(define (source-tool-windows-direct-object-enabled?) : bool
  (source-tool-env-command-set? (source-tool-windows-direct-object-env-name)))

(defstruct SourceToolOrigins
  (assembler String)
  (linker String)
  (crt-linker String)
  (archiver String)
  (direct-object String))

(clone_gen.gen-clone SourceToolOrigins)

(defstruct SourceToolBindings
  (assembler process.ProcessCommand)
  (linker process.ProcessCommand)
  (crt-linker process.ProcessCommand)
  (archiver process.ProcessCommand)
  (direct-object bool)
  (cwd String)
  (inherited-env process.ProcessEnvList)
  (origins SourceToolOrigins))

(clone_gen.gen-clone SourceToolBindings)

(define (source-tool-captured-command
  [tool : String]
  [cwd : (& str)]
  [path : (& env.EnvMaybeStringList)]) : process.ProcessCommand
  (let
    [resolved : String
      (if (source-tool-has-path-separator? tool)
        tool
        (match path
          [(EnvSomeStringList paths)
            (source-tool-find-command-on-path (& tool) paths cwd)]
          [(EnvNoStringList) (string.copy (& tool))]))]
    (process.command
      (if (source-tool-has-path-separator? resolved)
        (compiler-invocation-path (& resolved) cwd)
        resolved)
      (process.args-empty))))

(defstruct SourceToolSelection
  (command process.ProcessCommand)
  (origin String))

(define (source-tool-windows-binding
  [variable : String]
  [msvc-tool : String]
  [fallback : String]
  [cwd : (& str)]
  [path : (& env.EnvMaybeStringList)]) : SourceToolSelection
  (let
    [override : String (env.var-value (& variable))]
    (if (not (string.eq override ""))
      (SourceToolSelection
        (source-tool-captured-command override cwd path)
        variable)
      (match (msvc.find-tool "x86_64-pc-windows-msvc" (& msvc-tool))
        [(OkMsvcTool tool)
          (SourceToolSelection
            (process.command-with-env-list
              (source-tool-captured-command
                (msvc.tool-executable tool)
                cwd
                path)
              (msvc.tool-process-env tool))
            "MSVC toolchain discovery")]
        [(ErrMsvcTool _)
          (SourceToolSelection
            (source-tool-captured-command fallback cwd path)
            "target default")]))))

(define (inherited-names) : (Array String 8)
  (array
    "PATH"
    "LIB"
    "LIBPATH"
    "LIBRARY_PATH"
    "LD_LIBRARY_PATH"
    "COMPILER_PATH"
    "GCC_EXEC_PREFIX"
    "SDKROOT"))

(define (inherited-value [rows : (& process.ProcessEnvList)] [name : (& str)]) : env.EnvMaybeString
  (for [index (iterator.range 0 (process.env-count rows))]
    (when
      (process.env-name-same? (& (process.env-name-ref rows index)) name)
      (return (EnvSomeString (process.env-value-ref rows index)))))
  EnvNoString)

(define (source-tool-inherited-env [path : (& env.EnvMaybeString)]) : process.ProcessEnvList
  (let
    [names : (Array String 8) (inherited-names)]
    [out : process.ProcessEnvList (process.env-empty)]
    (for [offset (iterator.range 0 (- (array-length names) 1))]
      (let
        [index : i64 (- (- (array-length names) 1) offset)]
        [name : String (string.copy (& (array-ref names index)))]
        (match (env.get (& name))
          [(EnvSomeString value) (set! out (process.env-cons name value out))]
          [EnvNoString unit])))
    (match path
      [(EnvSomeString value) (process.env-cons "PATH" (string.copy value) out)]
      [EnvNoString out])))

(define (select-bindings
  [target : target_cfg.CompilerTargetCfg]
  [cwd : (& str)]
  [path : (& env.EnvMaybeStringList)]
  [inherited-env : process.ProcessEnvList]) : SourceToolBindings
  (match target
    [(Linux)
      (let
        [cc : CompilerHostSetting
          (source-tool-environment-setting
            "TYPELISP_LINUX_CC"
            (source-tool-environment-setting
              "CC"
              (CompilerHostSetting "cc" "target default")))]
        [direct : bool (source-tool-linux-direct-object-enabled?)]
        (SourceToolBindings
          (process.command "" (process.args-empty))
          (source-tool-captured-command "ld" cwd path)
          (source-tool-captured-command cc.value cwd path)
          (source-tool-captured-command "ar" cwd path)
          direct
          (string.copy cwd)
          inherited-env
          (SourceToolOrigins
            "in-process Linux assembler"
            "target default"
            cc.origin
            "target default"
            (if direct
              (source-tool-linux-direct-object-env-name)
              "target default"))))]
    [(Windows)
      (let
        [clang : CompilerHostSetting
          (source-tool-environment-setting
            "TYPELISP_WINDOWS_CLANG"
            (CompilerHostSetting "clang" "target default"))]
        [link : SourceToolSelection
          (source-tool-windows-binding
            "TYPELISP_WINDOWS_LINK"
            "link.exe"
            "lld-link"
            cwd
            path)]
        [lib : SourceToolSelection
          (source-tool-windows-binding
            "TYPELISP_WINDOWS_LIB"
            "lib.exe"
            "llvm-ar"
            cwd
            path)]
        [direct : bool (source-tool-windows-direct-object-enabled?)]
        (SourceToolBindings
          (source-tool-captured-command clang.value cwd path)
          link.command
          (process.command "" (process.args-empty))
          lib.command
          direct
          (string.copy cwd)
          inherited-env
          (SourceToolOrigins
            clang.origin
            link.origin
            "unused on Windows"
            lib.origin
            (if direct
              (source-tool-windows-direct-object-env-name)
              "target default"))))]))

(defstruct InvocationNativeTools
  (linux SourceToolBindings)
  (windows SourceToolBindings)
  (git String))

(clone_gen.gen-clone InvocationNativeTools)

(define (empty-bindings) : SourceToolBindings
  (SourceToolBindings
    (process.command "" (process.args-empty))
    (process.command "" (process.args-empty))
    (process.command "" (process.args-empty))
    (process.command "" (process.args-empty))
    false
    ""
    (process.env-empty)
    (SourceToolOrigins "" "" "" "" "")))

(define (empty) : InvocationNativeTools
  (InvocationNativeTools (empty-bindings) (empty-bindings) ""))

(define (capture [cwd : (& str)]) : InvocationNativeTools
  (let
    [path-value : env.EnvMaybeString (env.get "PATH")]
    [rows : process.ProcessEnvList (source-tool-inherited-env (& path-value))]
    [path : env.EnvMaybeStringList
      (match path-value
        [(EnvSomeString text) (EnvSomeStringList (env.path-split (& text)))]
        [(EnvNoString) (EnvNoStringList)])]
    (InvocationNativeTools
      (select-bindings
        Linux
        cwd
        (& path)
        (process.clone-process-env-list (& rows)))
      (select-bindings Windows cwd (& path) rows)
      (process.command-executable
        (& (source-tool-captured-command "git" cwd (& path)))))))

(define (bindings
  [tools : (& InvocationNativeTools)]
  [target : target_cfg.CompilerTargetCfg]) : SourceToolBindings
  (match target
    [(Linux) (clone-source-tool-bindings (& tools.linux))]
    [(Windows) (clone-source-tool-bindings (& tools.windows))]))