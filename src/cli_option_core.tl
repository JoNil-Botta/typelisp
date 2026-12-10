(import cli_event_core as events)
(import native_tool_config_core as native_tools)
(import package_lock_controls_core as lock_controls)
(import package_cache_core as pkg_cache)
(import package_profile_core as pkg_profile)
(import package_policy_core as pkg_policy)

;; cli_option_core.tl - The declarative option layer every command parses
;; its arguments with.
;;
;; A command declares the options it accepts as a spec table: a string of
;; whitespace-separated entries, each an option spelling (aliases joined by
;; `|`, the first being the canonical name) followed by one `<metavar>` per
;; value the option takes, for example
;;
;;   "--debug|-g|--backtrace --target <target> --manifest-path <file>"
;;
;; `CliArgs` checks arity and canonicalizes aliases before command dispatch.
;; Common compile options go through `cli-compile-option!`; command-specific
;; options retain their own validation. Optional or irregular value lists use
;; a flag entry and advance the cursor explicitly.
(import stdlib.io)
(import stdlib.fs)
(import stdlib.env)
(import stdlib.byte_buf)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_diagnostic as cdiag)
(import stdlib.clone as clone_gen)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import compiler_target_cfg_core as target_cfg)
(import compiler_opt_level as opt_level)

(defstruct CliArgs
  (framed cli_svec.Vec)
  (command String)
  (specs String)
  (count i64)
  ;; argv index of the current argument, and of the argument after its values.
  (index i64)
  (next i64)
  ;; The current argument as written, and the canonical name of the option it
  ;; matched ("" when it matched none).
  (arg String)
  (name String)
  (error String)
  (failed bool)
  (stopped bool))

(defenum CliOptionMatch
  (None)
  (Found String i64))

(define (cli-args
  [command : String]
  [specs : String]
  [start : i64]
  [count : i64])
  (:cold) : CliArgs
  (CliArgs (cli_svec.new) command specs count start start "" "" "" false false))

;; The public dispatcher removes this common option before handing the rest
;; of argv to a command. Private framed worker arguments have their own index.
(define cli-message-index : i64
  0)

(define (cli-argv [index : i64]) : String
  (io.arg
    (if (and (> cli-message-index 0) (>= index cli-message-index))
      (+ index 2)
      index)))

(define (cli-argv-count) : i64
  (-
    (io.arg-count)
    (if (> cli-message-index 0)
      2
      0)))

(define (cli-option-rejects-flag-value? [name : (& str)]) : bool
  (string.eq name "--profile"))

;; Walk the command's own arities so an option value that happens to match
;; the format flag is left alone. A repeated format is a usage error.
(define (cli-message-arguments-with-positionals!
  [option-specs : (-> String)]
  [start : i64]
  [count : i64]
  [positionals : i64]
  [compiler-telemetry? : bool]) : bool
  (let
    [index : i64 start]
    (while (and
      (< index count)
      (not (string.eq (io.arg index) "--message-format")))
      (+= index 1))
    (when (= index count) (return true))
    (set! index start)
    (let
      [specs : String (option-specs)]
      (while (< index count)
        (let
          [arg : String (io.arg index)]
          (if (string.eq arg "--message-format")
            (let
              [value : String
                (if (< (+ index 1) count)
                  (io.arg (+ index 1))
                  "")]
              [telemetry? : bool
                (and compiler-telemetry? (string.eq value "json-telemetry"))]
              (cond
                [(> cli-message-index 0)
                  (events.report-error "typelisp: duplicate --message-format\n")
                  (return false)]
                [(not
                  (or
                    telemetry?
                    (string.eq value "json")
                    (string.eq value "human")))
                  (events.report-error
                    (if compiler-telemetry?
                      "typelisp: --message-format requires human, json, or json-telemetry\n"
                      "typelisp: --message-format requires human or json\n"))
                  (return false)]
                [else
                  (set! cli-message-index index)
                  (if telemetry?
                    (events.enable-compiler-telemetry! false)
                    (when (string.eq value "json") (events.enable! false)))
                  (+= index 2)]))
            (if (> positionals 0)
              (begin
                (-= positionals 1)
                (+= index 1))
              (match (cli-option-lookup (& specs) (& arg))
                [(Found name arity)
                  (if (and
                    (cli-option-rejects-flag-value? (& name))
                    (< (+ index 1) count)
                    (cli-flag? (& (io.arg (+ index 1)))))
                    (+= index 1)
                    (+= index (+ arity 1)))]
                [(None) (+= index 1)])))))
      true)))

(define (cli-message-arguments!
  [option-specs : (-> String)]
  [start : i64]
  [count : i64]
  [compiler-telemetry? : bool]) : bool
  (cli-message-arguments-with-positionals!
    option-specs
    start
    count
    0
    compiler-telemetry?))

(define (cli-args-at [args : (& CliArgs)] [index : i64]) : String
  (if (> (cli_svec.len (& args.framed)) 0)
    (cli_svec.get (& args.framed) index "")
    (cli-argv index)))

;; A leading `-` marks a flag: parsers reject unknown ones and treat anything
;; else as a positional argument.
(define (cli-flag? [value : (& value str)])
  (:cold) : bool
  (and (> (string.string-length value) 0) (= (string.string-ref value 0) '-')))

(define (cli-spec-space? [c : char])
  (:cold) : bool
  (or (= c ' ') (= c '\n')))

(define (cli-spec-skip-space [specs : (& specs str)] [start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length specs)]
    [i : i64 start]
    (while (and (< i n) (cli-spec-space? (string.string-ref specs i)))
      (+= i 1))
    i))

(define (cli-spec-token-end [specs : (& specs str)] [start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length specs)]
    [i : i64 start]
    (while (and (< i n) (not (cli-spec-space? (string.string-ref specs i))))
      (+= i 1))
    i))

;; End of the `|`-separated spelling at `start` in an entry ending at `end`.
(define (cli-spec-alias-end [specs : (& specs str)] [start : i64] [end : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    (while (and (< i end) (not (= (string.string-ref specs i) '|')))
      (+= i 1))
    i))

(define (cli-spec-entry-names?
  [specs : (& specs str)]
  [start : i64]
  [end : i64]
  [arg : (& arg str)])
  (:cold) : bool
  (let
    [alias : i64 start]
    [found : bool false]
    (while (and (not found) (< alias end))
      (let
        [alias-end : i64 (cli-spec-alias-end specs alias end)]
        (set!
          found
          (and
            (= (- alias-end alias) (string.string-length arg))
            (string.is-string-prefix-at specs arg alias)))
        (set! alias (+ alias-end 1))))
    found))

;; Find `arg` in a spec table: its canonical name and how many values it takes.
(define (cli-option-lookup [specs : (& specs str)] [arg : (& arg str)])
  (:cold) : CliOptionMatch
  (let
    [n : i64 (string.string-length specs)]
    [i : i64 (cli-spec-skip-space specs 0)]
    [result : CliOptionMatch (None)]
    [found : bool false]
    (while (and (not found) (< i n))
      (let
        [end : i64 (cli-spec-token-end specs i)]
        (when
          (and
            (not (= (string.string-ref specs i) '<'))
            (cli-spec-entry-names? specs i end arg))
          (let
            [value : i64 (cli-spec-skip-space specs end)]
            [arity : i64 0]
            (while (and (< value n) (= (string.string-ref specs value) '<'))
              (+= arity 1)
              (set!
                value
                (cli-spec-skip-space specs (cli-spec-token-end specs value))))
            (set!
              result
              (Found
                (string.substring
                  specs
                  i
                  (- (cli-spec-alias-end specs i end) i))
                arity))
            (set! found true)))
        (set! i (cli-spec-skip-space specs end))))
    result))

(define (cli-option-missing-value-message
  [command : (& command str)]
  [option : (& option str)])
  (:cold) : String
  (if (or (cli-compile-option? option) (string.eq option "--profile"))
    (string.concat3-borrowed "" option " requires a value")
    (string.concat4-borrowed command ": " option " requires a value")))

(define (cli-args-fail! [args : (&mut args CliArgs)] [message : String])
  (:cold) : unit
  (set! args.error message)
  (set! args.failed true))

;; Fail with `prefix` followed by the current argument, as in
;; "clean: unknown flag --bogus".
(define (cli-args-fail-arg!
  [args : (&mut args CliArgs)]
  [prefix : (& prefix str)])
  (:cold) : unit
  (let
    [message : String (string.concat3-borrowed prefix (& args.arg) "")]
    (cli-args-fail! args message)))

;; Stop before the next argument, leaving the rest of argv to the caller.
(define (cli-args-stop! [args : (&mut args CliArgs)])
  (:cold) : unit
  (set! args.stopped true))

;; Step to the next argument. False at the end of argv, after a failure, or
;; after `cli-args-stop!`.
(define (cli-args-next! [args : (&mut args CliArgs)])
  (:cold) : bool
  (if (or args.failed args.stopped (>= args.next args.count))
    false
    (let
      [index : i64 args.next]
      [arg : String (cli-args-at args index)]
      (set! args.index index)
      (match (cli-option-lookup (& args.specs) (& arg))
        [(None)
          (set! args.name "")
          (set! args.next (+ index 1))]
        [(Found name arity)
          (set! args.name name)
          (set! args.next (+ index (+ arity 1)))
          (when
            (or
              (> args.next args.count)
              (and
                (cli-option-rejects-flag-value? (& args.name))
                (or
                  (and
                    (= (cli_svec.len (& args.framed)) 0)
                    (= (+ index 1) cli-message-index))
                  (cli-flag? (& (cli-args-at args (+ index 1)))))))
            (cli-args-fail!
              args
              (cli-option-missing-value-message (& args.command) (& arg))))])
      (set! args.arg arg)
      (not args.failed))))

;; The first (or `n`th) value of the current option.
(define (cli-args-value [args : (& args CliArgs)])
  (:cold) : String
  (cli-args-at args (+ args.index 1)))

(define (cli-args-value-at [args : (& args CliArgs)] [n : i64])
  (:cold) : String
  (cli-args-at args (+ args.index n)))

;; Shared value validators.
(define (cli-option-opt-level [value : (& value str)])
  (:cold) : i64
  (cond
    [(string.eq value "0") 0]
    [(string.eq value "1") 1]
    [(string.eq value "2") 2]
    [(string.eq value "s") 3]
    [else -1]))

(define (cli-option-opt-level-name [level : i64])
  (:cold) : String
  (if (opt_level.opt-level-size? level)
    "s"
    (string.int->string level)))

(defenum CliBackendMode
  (Scalar)
  (Sse2)
  (Avx2)
  (Avx512))

(clone_gen.gen-clone CliBackendMode)

(defenum ResultCliBackendMode
  (:must-use)
  (Ok CliBackendMode)
  (Err String))

;; Presence records survive parsing so later
;; configuration resolution can distinguish an explicit value from a default.
(cfg
  windows
  (unsafe
    (extern (tli-get-module-file-name
      [module : u64]
      [buffer : (MutPtr u16)]
      [capacity : u32]) : u32 (:symbol "GetModuleFileNameW"))))

(cfg
  windows
  (unsafe
    (extern (tli-wide-char-to-multi-byte
      [code-page : u32]
      [flags : u32]
      [input : (Ptr u16)]
      [input-count : i32]
      [output : (MutPtr u8)]
      [output-count : i32]
      [default-char : u64]
      [used-default-char : u64]) : i32 (:symbol "WideCharToMultiByte"))))

(cfg
  windows
  (define (compiler-image-path) : String
    (let
      [capacity : i64 32768]
      [wide : (__tl_dyn-array u16) (__tl_make-array u16 capacity)]
      [len : i64
        (unsafe
          (cast
            (tli-get-module-file-name
              0
              (__tl_array-data wide)
              (cast capacity : u32))
            : i64))]
      (if (or (<= len 0) (>= len capacity))
        ""
        (let
          [bytes : (__tl_dyn-array u8) (__tl_make-array u8 (* len 3))]
          [size : i64
            (unsafe
              (cast
                (tli-wide-char-to-multi-byte
                  65001
                  128
                  (ptr-cast (__tl_array-data wide) : (Ptr u16))
                  (cast len : i32)
                  (__tl_array-data bytes)
                  (cast (* len 3) : i32)
                  0
                  0)
                : i64))]
          (if (<= size 0)
            ""
            (unsafe
              (string-from-bytes
                (ptr-cast (__tl_array-data bytes) : (Ptr u8))
                size))))))))

(cfg
  (not windows)
  (define (compiler-image-path) : String
    (read-link "/proc/self/exe")))

;: The target text of the symlink at `path` (Linux `readlink`), or empty
;: when `path` is not a symlink or its target exceeds 4095 bytes.
(cfg
  (not windows)
  (define (read-link [path : (& str)]) : String
    (let
      [name : (__tl_dyn-array u8) (io.c-string path)]
      [capacity : i64 4096]
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
      [size : i64
        (unsafe
          (syscall
            89
            (io.linux-ptr-arg (ptr-cast (__tl_array-data name) : (Ptr u8)))
            (io.linux-ptr-arg (ptr-cast (__tl_array-data bytes) : (Ptr u8)))
            capacity))]
      (if (or (<= size 0) (>= size capacity))
        ""
        (unsafe
          (string-from-bytes (ptr-cast (__tl_array-data bytes) : (Ptr u8)) size))))))

;: Windows has no POSIX symlink text here; nothing resolves.
(cfg
  windows
  (define (read-link [_path : (& str)]) : String
    ""))

(defstruct TliSysrootOptions
  (explicit-root String)
  (disabled bool)
  (environment-root String)
  (environment-stdlib-root String)
  (image-path String)
  (directory String))

(define (tli-sysroot-options-clone [options : (& TliSysrootOptions)]) : TliSysrootOptions
  (TliSysrootOptions
    (string.copy (& options.explicit-root))
    options.disabled
    (string.copy (& options.environment-root))
    (string.copy (& options.environment-stdlib-root))
    (string.copy (& options.image-path))
    (string.copy (& options.directory))))

(defstruct CompilerInvocationOrigins
  (temp-root String)
  (lazy-imports String)
  (image-path String)
  (program String))

(clone_gen.gen-clone CompilerInvocationOrigins)

(defstruct CompilerInvocationPaths
  (cwd String)
  (stdlib-fallback String)
  (embedded-stdlib-source-manifest String)
  (executable String)
  (debug-path-remap String)
  (debug-info bool)
  (temp-root String)
  (lazy-imports bool)
  (unified-worker bool)
  (sysroot TliSysrootOptions)
  (extra-tli-paths cli_svec.Vec)
  (extra-tli-select-cfg bool)
  (stdlib-root-spellings cli_svec.Vec)
  (verify-dependency-tlci bool)
  (force-dependency-source bool)
  (origins CompilerInvocationOrigins)
  (fetched-sources pkg_cache.PackageSourceInputs)
  (lock-controls lock_controls.PackageLockTestControls)
  (native-tools native_tools.InvocationNativeTools)
  (package-policy pkg_policy.PackagePolicy)
  ;; Each compiled root's error budget (`--max-errors`).
  (max-errors i64))

(define (compiler-invocation-path [path : (& str)] [cwd : (& str)]) : String
  (native_tools.compiler-invocation-path path cwd))

;; The part of normalized absolute `path` below `root`, or "" when `root`
;; does not hold it.
(define (cli-path-below-root [root : (& str)] [path : (& str)] [cwd : (& str)])
  (:cold) : String
  (let
    [prefix : String (compiler-invocation-path root cwd)]
    [rooted : String
      (if (string.eq (& prefix) "/")
        prefix
        (str_cat.str-cat prefix "/"))]
    [length : i64 (string.string-length (& rooted))]
    [count : i64 (string.string-length path)]
    (if (and
      (> count length)
      (string.eq (& (string.substring (string.copy path) 0 length)) (& rooted)))
      (string.substring (string.copy path) length (- count length))
      "")))

;; The components of `path` between separators, empty ones dropped.
(define (cli-path-components [path : (& str)])
  (:cold) : cli_svec.Vec
  (let
    [parts : cli_svec.Vec (cli_svec.new)]
    [count : i64 (string.string-length path)]
    [start : i64 0]
    (for [index (iterator.range 0 (+ count 1))]
      (when
        (or (= index count) (fs.path-separator? (string.string-ref path index)))
        (when
          (> index start)
          (cli_svec.push-ref!
            (&mut parts)
            (string.substring path start (- index start))))
        (set! start (+ index 1))))
    parts))

;; `parts` from `first` on, joined by `/` after `prefix`.
(define (cli-path-join-from
  [prefix : String]
  [parts : (& cli_svec.Vec)]
  [first : i64])
  (:cold) : String
  (let
    [out : String prefix]
    (for [index (iterator.range first (cli_svec.len parts))]
      (set!
        out
        (str_cat.str-cat
          out
          (if (= index first)
            ""
            "/")
          (cli_svec.get parts index ""))))
    out))

;; Normalized absolute `path` relative to normalized absolute `base`, climbing
;; with `..`, or "" when the two share no root (another drive).
(define (cli-path-relative-to [path : (& str)] [base : (& str)])
  (:cold) : String
  (let
    [to : cli_svec.Vec (cli-path-components path)]
    [from : cli_svec.Vec (cli-path-components base)]
    [shared : i64 0]
    [up : String ""]
    (while (and
      (< shared (cli_svec.len (& to)))
      (< shared (cli_svec.len (& from)))
      (string.eq
        (& (cli_svec.get (& to) shared ""))
        (& (cli_svec.get (& from) shared ""))))
      (+= shared 1))
    (when
      (and
        (= shared 0)
        (> (string.string-length path) 0)
        (not (fs.path-separator? (string.string-ref path 0))))
      (return ""))
    (for [_ (iterator.range shared (cli_svec.len (& from)))]
      (set! up (str_cat.str-cat up "../")))
    (cli-path-join-from up (& to) shared)))

;: `path` as machine output reports it: `/`-separated and relative to `cwd`,
;: or else to the first of `roots` that holds it, or else to `cwd` through
;: `..` steps, so a record does not depend on the checkout location or the
;: host's separator. Only a path on another drive than `cwd` keeps its
;: spelling, with `/` separators.
(define (cli-portable-path
  [path : (& str)]
  [cwd : (& str)]
  [roots : (& cli_svec.Vec)])
  (:cold) : String
  (let
    [absolute : String (compiler-invocation-path path cwd)]
    [relative : String (cli-path-below-root cwd (& absolute) cwd)]
    [index : i64 0]
    (while (and (string.eq (& relative) "") (< index (cli_svec.len roots)))
      (set!
        relative
        (cli-path-below-root (& (cli_svec.get roots index "")) (& absolute) cwd))
      (+= index 1))
    (when
      (string.eq (& relative) "")
      (set!
        relative
        (cli-path-relative-to
          (& absolute)
          (& (compiler-invocation-path cwd cwd)))))
    (if (string.eq (& relative) "")
      (cli-path-join-from
        (if (and
          (> (string.string-length path) 0)
          (fs.path-separator? (string.string-ref path 0)))
          "/"
          "")
        (& (cli-path-components path))
        0)
      relative)))

(define (compiler-invocation-lazy-disabled? [name : (& str)]) : bool
  (let
    [value : String (env.var-value name)]
    (or (string.eq value "0") (string.eq value "false") (string.eq value "off"))))

(define (compiler-temp-root-setting) : native_tools.CompilerHostSetting
  (if (fs.windows?)
    (match (env.get "TEMP")
      [(EnvSomeString value) (native_tools.CompilerHostSetting value "TEMP")]
      [(EnvNoString)
        (match (env.get "TMP")
          [(EnvSomeString value) (native_tools.CompilerHostSetting value "TMP")]
          [(EnvNoString) (native_tools.CompilerHostSetting "." "host default")])])
    (match (env.get "TMPDIR")
      [(EnvSomeString value) (native_tools.CompilerHostSetting value "TMPDIR")]
      [(EnvNoString) (native_tools.CompilerHostSetting "/tmp" "host default")])))

(defenum CompilerInvocationField
  (WorkingDirectory)
  (StdlibFallback)
  (WorkerProgram)
  (DebugPathRemap)
  (TemporaryRoot)
  (LazyImports)
  (UnifiedWorker)
  (Sysroot)
  (CompilerImage)
  (ExtraTliPaths)
  (VerifyDependencyTlci)
  (ForceDependencySource)
  (LockFault)
  (LockPause)
  (LockReleaseFile))

(define (compiler-invocation-origin
  [paths : (& CompilerInvocationPaths)]
  [field : CompilerInvocationField]) : String
  (match field
    [(WorkingDirectory) "process working directory"]
    [(WorkerProgram) (string.copy (& paths.origins.program))]
    [(CompilerImage) (string.copy (& paths.origins.image-path))]
    [(UnifiedWorker) "invoked command"]
    [(TemporaryRoot) (string.copy (& paths.origins.temp-root))]
    [(LazyImports) (string.copy (& paths.origins.lazy-imports))]
    [(Sysroot)
      (cond
        [paths.sysroot.disabled "--no-prebuilt-stdlib"]
        [(not (string.eq paths.sysroot.explicit-root "")) "--sysroot"]
        [(not (string.eq paths.sysroot.environment-root "")) "TYPELISP_SYSROOT"]
        [else "compiler image directory"])]
    [(StdlibFallback)
      (if (string.eq paths.stdlib-fallback "")
        "compiler default"
        "TYPELISP_STDLIB_ROOT")]
    [(DebugPathRemap)
      (if (string.eq paths.debug-path-remap "")
        "compiler default"
        "TYPELISP_REMAP_PATH_PREFIX")]
    [(ExtraTliPaths)
      (if (cli_svec.is-empty? (& paths.extra-tli-paths))
        "compiler default"
        "--extra-tli")]
    [(VerifyDependencyTlci)
      (if paths.verify-dependency-tlci
        "TYPELISP_DEPENDENCY_TLCI_VERIFY"
        "compiler default")]
    [(LockFault)
      (if (string.eq paths.lock-controls.fault "")
        "compiler default"
        "TYPELISP_PACKAGE_LOCK_TEST_FAULT")]
    [(LockPause)
      (if (string.eq paths.lock-controls.pause "")
        "compiler default"
        "TYPELISP_PACKAGE_LOCK_TEST_PAUSE")]
    [(LockReleaseFile)
      (match (& paths.lock-controls.release-file)
        [(EnvNoString) "compiler default"]
        [(EnvSomeString _) "TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE"])]
    [(ForceDependencySource)
      (if paths.force-dependency-source
        "TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE"
        "compiler default")]))

(define (compiler-invocation-paths) : CompilerInvocationPaths
  (let
    [cwd : String (fs.current-dir)]
    [root : String (env.var-value "TYPELISP_STDLIB_ROOT")]
    [fallback : String
      (if (= (string.string-length (& root)) 0)
        ""
        (compiler-invocation-path (& root) (& cwd)))]
    [command : String
      (if (> (io.arg-count) 1)
        (io.arg 1)
        "")]
    [image : String (compiler-image-path)]
    [program : String (io.arg 0)]
    [temp : native_tools.CompilerHostSetting (compiler-temp-root-setting)]
    [lazy-origin : String
      (cond
        [(compiler-invocation-lazy-disabled? "TYPELISP_LAZY_IMPORTS")
          "TYPELISP_LAZY_IMPORTS"]
        [(compiler-invocation-lazy-disabled? "TYPELISP_LAZY_DOTTED_IMPORTS")
          "TYPELISP_LAZY_DOTTED_IMPORTS"]
        [else "compiler default"])]
    [program-has-directory : bool
      (not (string.eq (fs.basename (& program)) program))]
    [use-image : bool
      (and (not program-has-directory) (not (string.eq image "")))]
    [worker-program : String
      (if use-image
        (string.copy (& image))
        (compiler-invocation-path (& program) (& cwd)))]
    [sysroot : String (env.var-value "TYPELISP_SYSROOT")]
    [sysroot-binding : String
      (if (or (string.eq sysroot "") (string.eq sysroot "none"))
        sysroot
        (compiler-invocation-path (& sysroot) (& cwd)))]
    [absolute-temp-root : String
      (compiler-invocation-path (& temp.value) (& cwd))]
    [native-tools : native_tools.InvocationNativeTools
      (native_tools.capture (& cwd))]
    [lock-inputs : lock_controls.PackageLockTestControls
      (lock_controls.capture (& cwd))]
    [source-manifest : String
      (env.var-value "TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST")]
    (CompilerInvocationPaths
      (string.copy (& cwd))
      (string.copy (& fallback))
      (if (string.eq source-manifest "")
        source-manifest
        (compiler-invocation-path (& source-manifest) (& cwd)))
      (string.copy (& worker-program))
      (env.var-value "TYPELISP_REMAP_PATH_PREFIX")
      false
      absolute-temp-root
      (string.eq lazy-origin "compiler default")
      (or (string.eq command "build") (string.eq command "run"))
      (TliSysrootOptions
        ""
        false
        sysroot-binding
        fallback
        (if (string.eq image "")
          worker-program
          (string.copy (& image)))
        cwd)
      (cli_svec.new)
      false
      (cli_svec.new)
      (cfg
        dependency-tlci-verification
        (string.eq (env.var-value "TYPELISP_DEPENDENCY_TLCI_VERIFY") "1")
        false)
      (cfg
        dependency-tlci-verification
        (string.eq (env.var-value "TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE") "1")
        false)
      (CompilerInvocationOrigins
        temp.origin
        lazy-origin
        (if (string.eq image "")
          "argv[0]"
          "process executable image")
        (if use-image
          "process executable image"
          "argv[0]"))
      (pkg_cache.package-source-inputs-empty)
      lock-inputs
      native-tools
      (pkg_policy.package-policy-default)
      cdiag.compiler-error-budget-default)))

(define (clone-compiler-invocation-paths [paths : (& CompilerInvocationPaths)]) : CompilerInvocationPaths
  (CompilerInvocationPaths
    (string.copy (& paths.cwd))
    (string.copy (& paths.stdlib-fallback))
    (string.copy (& paths.embedded-stdlib-source-manifest))
    (string.copy (& paths.executable))
    (string.copy (& paths.debug-path-remap))
    paths.debug-info
    (string.copy (& paths.temp-root))
    paths.lazy-imports
    paths.unified-worker
    (tli-sysroot-options-clone (& paths.sysroot))
    (cli_svec.clone-vec (& paths.extra-tli-paths))
    paths.extra-tli-select-cfg
    (cli_svec.clone-vec (& paths.stdlib-root-spellings))
    paths.verify-dependency-tlci
    paths.force-dependency-source
    (clone-compiler-invocation-origins (& paths.origins))
    (pkg_cache.clone-package-source-inputs (& paths.fetched-sources))
    (lock_controls.clone-controls (& paths.lock-controls))
    (native_tools.clone-invocation-native-tools (& paths.native-tools))
    (pkg_policy.clone-package-policy (& paths.package-policy))
    paths.max-errors))

(define (compiler-invocation-paths-with-debug
  [paths : (& CompilerInvocationPaths)]
  [debug-info : bool]) : CompilerInvocationPaths
  (let
    [invocation : CompilerInvocationPaths
      (clone-compiler-invocation-paths paths)]
    (set! invocation.debug-info debug-info)
    invocation))

(defstruct CliCompileOptions
  (target target_cfg.CompilerTargetCfg)
  (has-target bool)
  (backend-mode CliBackendMode)
  (has-backend-mode bool)
  (opt-level i64)
  (has-opt-level bool)
  (stdlib-roots cli_svec.Vec)
  (cfgs cli_svec.Vec)
  (debug bool)
  (has-debug bool)
  (profile pkg_profile.PackageProfile)
  (has-profile bool)
  (has-max-errors bool)
  (paths CompilerInvocationPaths))

(define (cli-compile-options)
  (:cold) : CliCompileOptions
  (cli-compile-options-with-paths (compiler-invocation-paths)))

(define (cli-compile-options-with-paths [paths : CompilerInvocationPaths]) : CliCompileOptions
  (CliCompileOptions
    (target_cfg.compiler-target-cfg-host)
    false
    Sse2
    false
    1
    false
    (cli_svec.new)
    (cli_svec.new)
    false
    false
    (pkg_profile.package-default-profile)
    false
    false
    paths))

(define (clone-cli-compile-options [options : (& CliCompileOptions)]) : CliCompileOptions
  (CliCompileOptions
    (target_cfg.clone-compiler-target-cfg (& options.target))
    options.has-target
    (clone-cli-backend-mode (& options.backend-mode))
    options.has-backend-mode
    options.opt-level
    options.has-opt-level
    (cli_svec.clone-vec (& options.stdlib-roots))
    (cli_svec.clone-vec (& options.cfgs))
    options.debug
    options.has-debug
    (pkg_profile.clone-package-profile (& options.profile))
    options.has-profile
    options.has-max-errors
    (clone-compiler-invocation-paths (& options.paths))))

;; Size-optimized builds default SPMD lowering to scalar (avoiding vector and
;; masked-tail loop duplication) unless `--backend-mode` was explicit.
(define (cli-compile-options-backend-mode
  [mode : CliBackendMode]
  [has-mode : bool]
  [opt-level : i64])
  (:cold) : CliBackendMode
  (if (and (not has-mode) (opt_level.opt-level-size? opt-level))
    Scalar
    mode))

(define (cli-compile-option? [name : (& name str)])
  (:cold) : bool
  (or
    (string.eq name "--target")
    (string.eq name "--backend-mode")
    (string.eq name "--opt-level")
    (string.eq name "-Os")
    (string.eq name "--stdlib-root")
    (string.eq name "--cfg")
    (string.eq name "--debug")
    (string.eq name "-g")
    (string.eq name "--backtrace")))

(define (cli-option-target [value : String])
  (:cold) : target_cfg.ResultCompilerTargetCfg
  (cond
    [(or (string.eq value "linux-x86_64") (string.eq value "linux_x86_64"))
      (Ok Linux)]
    [(or (string.eq value "windows-x86_64") (string.eq value "windows_x86_64"))
      (Ok Windows)]
    [else
      (Err
        (string.concat3-borrowed
          "invalid --target '"
          (& value)
          "'; expected linux-x86_64 or windows-x86_64"))]))

(define (cli-option-target-name [target : target_cfg.CompilerTargetCfg])
  (:cold) : String
  (target_cfg.compiler-target-name target))

;; Some commands already assign a diagnostic code to every option error.
(define (cli-option-validate-target-cfg!
  [args : (&mut CliArgs)]
  [options : (& CliCompileOptions)]
  [render-code : bool]) : unit
  (unless
    args.failed
    (match (target_cfg.compiler-target-cfg-conflict
      (target_cfg.clone-compiler-target-cfg (& options.target))
      (& options.cfgs))
      [(None) unit]
      [(OpposingAlias alias target required-target)
        (let
          [message : String
            (target_cfg.compiler-target-cfg-conflict-message
              alias
              target
              required-target)]
          (cli-args-fail!
            args
            (if render-code
              (cdiag.compiler-diagnostic-tool-message (ToolUsage) message)
              message)))])))

(define (cli-option-backend-mode [value : String])
  (:cold) : ResultCliBackendMode
  (cond
    [(string.eq value "scalar") (Ok Scalar)]
    [(string.eq value "sse2") (Ok Sse2)]
    [(string.eq value "avx2") (Ok Avx2)]
    [(string.eq value "avx512") (Ok Avx512)]
    [else
      (Err
        (string.concat3-borrowed
          "invalid --backend-mode '"
          (& value)
          "'; expected scalar, sse2, avx2, or avx512"))]))

(define (cli-option-backend-mode-name [mode : CliBackendMode])
  (:cold) : String
  (match mode
    [(Scalar) "scalar"]
    [(Sse2) "sse2"]
    [(Avx2) "avx2"]
    [(Avx512) "avx512"]))

;; `--max-errors` takes decimal digits only (leading zeros allowed) from 1 to
;; `compiler-error-budget-max`; -1 for anything else. The cap is checked per
;; digit, so no input can overflow.
(define (cli-option-max-errors [value : (& value str)])
  (:cold) : i64
  (let
    [count : i64 (string.string-length value)]
    [index : i64 0]
    [result : i64 0]
    [ok : bool (> count 0)]
    (while (and ok (< index count))
      (let
        [c : char (string.string-ref value index)]
        (if (and (>= c '0') (<= c '9'))
          (begin
            (set! result (+ (* result 10) (- (cast c : i64) (cast '0' : i64))))
            (when (> result cdiag.compiler-error-budget-max) (set! ok false)))
          (set! ok false)))
      (+= index 1))
    (if (and ok (> result 0))
      result
      -1)))

;; The one wording every compiling command reports for `--max-errors`.
(define (cli-option-max-errors!
  [options : (&mut options CliCompileOptions)]
  [args : (&mut args CliArgs)])
  (:cold) : unit
  (let
    [limit : i64 (cli-option-max-errors (& (cli-args-value args)))]
    (cond
      [options.has-max-errors
        (cli-args-fail!
          args
          (string.concat3-borrowed
            (& args.command)
            ": --max-errors"
            " was provided more than once"))]
      [(< limit 0)
        (cli-args-fail!
          args
          (string.concat3-borrowed
            (& args.command)
            ": --max-errors"
            " expects an integer from 1 to 1000000"))]
      [else
        (set! options.paths.max-errors limit)
        (set! options.has-max-errors true)])))

(define (cli-option-duplicate! [args : (&mut args CliArgs)])
  (:cold) : unit
  (cli-args-fail!
    args
    (string.concat3-borrowed "" (& args.name) " was provided more than once")))

;: Package-mode options shared by every package consumer: the build profile
;: and the package policy (`package_policy_core`).
(define (cli-package-options)
  (:cold) : String
  (str_cat.str-cat-scoped
    " --profile <dev|release> --release"
    (pkg_policy.package-policy-cli-options)))

(define cli-package-mode-error : String
  "--profile, --release, --locked, --offline, --frozen and --update-lock are only valid in package mode")

;: Whether a package-only option (profile or package policy) was given.
(define (cli-package-mode-options? [options : (& CliCompileOptions)]) : bool
  (or
    options.has-profile
    (pkg_policy.package-policy-given? (& options.paths.package-policy))))

(define (cli-package-option!
  [options : (&mut options CliCompileOptions)]
  [args : (&mut args CliArgs)])
  (:cold) : bool
  (let
    [release : bool (string.eq args.name "--release")]
    (when
      (pkg_policy.package-policy-flag? (& args.name))
      (let
        [error : String
          (pkg_policy.package-policy-option!
            (&mut options.paths.package-policy)
            (& args.name))]
        (unless (string.eq (& error) "") (cli-args-fail! args error))
        (return true)))
    (if (or release (string.eq args.name "--profile"))
      (let
        [name : String
          (if release
            "release"
            (cli-args-value args))]
        (if options.has-profile
          (cli-args-fail! args "profile was provided more than once")
          (match (pkg_profile.package-profile-parse (& name))
            [(Ok profile)
              (set! options.profile profile)
              (set! options.has-profile true)]
            [(Err message) (cli-args-fail! args message)]))
        true)
      false)))

(define (cli-package-opt-level [options : (& CliCompileOptions)])
  (:cold) : i64
  (if options.has-opt-level
    options.opt-level
    (pkg_profile.package-profile-opt-level (& options.profile))))

;; Repeatable roots/cfgs retain order; singleton aliases share one presence bit.
;; Parsing has no compiler-global side effects, including on rejected input.
(define (cli-compile-option!
  [options : (&mut options CliCompileOptions)]
  [args : (&mut args CliArgs)])
  (:cold) : bool
  (cond
    [(string.eq args.name "--max-errors")
      (cli-option-max-errors! options args)
      true]
    [(not (cli-compile-option? (& args.name))) false]
    [(string.eq args.name "--debug")
      (if options.has-debug
        (cli-option-duplicate! args)
        (begin
          (set! options.debug true)
          (set! options.has-debug true)))
      true]
    [(string.eq args.name "-Os")
      (if options.has-opt-level
        (cli-option-duplicate! args)
        (begin
          (set! options.opt-level (cli-option-opt-level "s"))
          (set! options.has-opt-level true)))
      true]
    [else
      (let
        [value : String (cli-args-value args)]
        (cond
          [(cli-flag? (& value))
            (cli-args-fail!
              args
              (cli-option-missing-value-message (& args.command) (& args.name)))]
          [(string.eq args.name "--target")
            (if options.has-target
              (cli-option-duplicate! args)
              (match (cli-option-target value)
                [(Ok target)
                  (set! options.target target)
                  (set! options.has-target true)]
                [(Err message) (cli-args-fail! args message)]))]
          [(string.eq args.name "--backend-mode")
            (if options.has-backend-mode
              (cli-option-duplicate! args)
              (match (cli-option-backend-mode value)
                [(Ok mode)
                  (set! options.backend-mode mode)
                  (set! options.has-backend-mode true)]
                [(Err message) (cli-args-fail! args message)]))]
          [(string.eq args.name "--opt-level")
            (let
              [level : i64 (cli-option-opt-level (& value))]
              (cond
                [options.has-opt-level (cli-option-duplicate! args)]
                [(< level 0)
                  (cli-args-fail!
                    args
                    (string.concat3-borrowed
                      "invalid --opt-level '"
                      (& value)
                      "'; expected 0, 1, 2, or s"))]
                [else
                  (set! options.opt-level level)
                  (set! options.has-opt-level true)]))]
          [(= (string.string-length (& value)) 0)
            (cli-args-fail!
              args
              (string.concat3-borrowed
                ""
                (& args.name)
                " requires a non-empty value"))]
          [(string.eq args.name "--cfg")
            (cli_svec.push-ref! (&mut options.cfgs) value)]
          [else
            (cli_svec.push-ref!
              (&mut options.paths.stdlib-root-spellings)
              (string.copy (& value)))
            (cli_svec.push-ref! (&mut options.stdlib-roots) value)])
        true)]))

(define (cli-tool-check-stdout [status : i64])
  (:cold) : unit
  (unless
    (= status 0)
    (io.panic
      (cdiag.compiler-diagnostic-tool-message
        (ToolWrite)
        (str_cat.str-cat
          "failed to write stdout: "
          (string.int->string status)
          "\n")))))

(define (cli-tool-write-report [text : String])
  (:cold) : unit
  (when (= (string.string-length (& text)) 0) (return unit))
  (if (events.machine?)
    (events.write-progress (& text))
    (cli-tool-check-stdout (events.write-guarded 1 (& text)))))

(define (cli-tool-panic-read [error : io.IoError])
  (:cold) : never
  (io.panic
    (cdiag.compiler-diagnostic-tool-message
      (ToolRead)
      (str_cat.str-cat "tl: read-file failed: " (io.error-message error) "\n"))))

;; These source tools historically abort on whole-file read failures.
(define (cli-tool-read-source [path : (& str)]) : String
  (match (io.try-read-file path)
    [(OkIoBytes contents) (byte_buf.to-string contents)]
    [(ErrIoBytes error) (cli-tool-panic-read error)]))