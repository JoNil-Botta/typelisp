(import package_profile_core as pkg_profile)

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
(import stdlib.byte_buf)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_diagnostic as cdiag)
(import stdlib.clone as clone_gen)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import compiler_target_cfg_core as target_cfg)
(import compiler_opt_level as opt_level)

(defstruct CliArgs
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
  (CliArgs command specs count start start "" "" "" false false))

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
      [arg : String (io.arg index)]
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
                (string.eq args.name "--profile")
                (cli-flag? (& (io.arg (+ index 1))))))
            (cli-args-fail!
              args
              (cli-option-missing-value-message (& args.command) (& arg))))])
      (set! args.arg arg)
      (not args.failed))))

;; The first (or `n`th) value of the current option.
(define (cli-args-value [args : (& args CliArgs)])
  (:cold) : String
  (io.arg (+ args.index 1)))

(define (cli-args-value-at [args : (& args CliArgs)] [n : i64])
  (:cold) : String
  (io.arg (+ args.index n)))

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
  (Ok CliBackendMode)
  (Err String))

;; Presence records survive parsing so later
;; configuration resolution can distinguish an explicit value from a default.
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
  (has-profile bool))

(define (cli-compile-options)
  (:cold) : CliCompileOptions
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
    false))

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
  (match target
    [(Linux) "linux-x86_64"]
    [(Windows) "windows-x86_64"]))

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

(define (cli-option-duplicate! [args : (&mut args CliArgs)])
  (:cold) : unit
  (cli-args-fail!
    args
    (string.concat3-borrowed "" (& args.name) " was provided more than once")))

(define (cli-package-profile-options)
  (:cold) : String
  " --profile <dev|release> --release ")

(define cli-package-profile-mode-error : String
  "--profile and --release are only valid in package mode")

(define (cli-package-profile-option!
  [options : (&mut options CliCompileOptions)]
  [args : (&mut args CliArgs)])
  (:cold) : bool
  (let
    [release : bool (string.eq args.name "--release")]
    (if (or release (string.eq args.name "--profile"))
      (let
        [name : String
          (if release
            "release"
            (cli-args-value args))]
        (cond
          [options.has-profile
            (cli-args-fail! args "profile was provided more than once")]
          [(string.eq name "release")
            (set! options.profile (pkg_profile.PackageProfile.Release))
            (set! options.has-profile true)]
          [(string.eq name "dev")
            (set! options.profile (pkg_profile.PackageProfile.Dev))
            (set! options.has-profile true)]
          [else
            (cli-args-fail!
              args
              (string.concat3-borrowed
                "unknown profile '"
                (& name)
                "'; expected dev or release"))])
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
          [else (cli_svec.push-ref! (&mut options.stdlib-roots) value)])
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
  (cfg
    windows
    (cli-tool-check-stdout (io.format-stdout-write-raw 0 text))
    ;; Block SIGPIPE for this thread so a closed reader reports EPIPE.
    ;; On failure we exit with the signal still blocked.
    (let
      [sigpipe : i64 4096]
      [previous : i64 0]
      (unsafe
        (let
          [mask : i64
            (io.linux-ptr-arg (ptr-cast (ptr-addr-of sigpipe) : (Ptr u8)))]
          [old : i64
            (io.linux-ptr-arg (ptr-cast (ptr-addr-of previous) : (Ptr u8)))]
          (cli-tool-check-stdout (syscall 14 0 mask old 8))
          (cli-tool-check-stdout (io.write-string-fd-status 1 (& text)))
          (cli-tool-check-stdout (syscall 14 2 old 0 8)))))))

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