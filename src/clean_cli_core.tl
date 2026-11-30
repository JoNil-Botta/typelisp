(import package_profile_core as pkg_profile)

;; clean_cli_core.tl - Selfhost clean command logic.
;;
;; Removes deterministic TypeLisp build artifacts and the dedicated ad-hoc
;; experiment subtree. Source-file cleanup targets default source-adjacent
;; outputs; package cleanup targets the manifest's package output directory;
;; experiment cleanup is constrained to the manifest's target/exp directory.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.io)
(import stdlib.fs)
(import build_cli_core)
(import build_run_core as build_run)
(import cli_option_core as cli_option)
(import compiler_load as load)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)

(defenum CleanConfig
  (Source String bool)
  (Package String bool bool)
  (Experiments String bool bool))

(defenum ResultCleanConfig
  (Ok CleanConfig)
  (Err String))

(define (clean-vcs-metadata-path? [path : (& path str)])
  (:cold) : bool
  (or
    (string.eq path ".git")
    (source_text.starts-with? path ".git/")
    (source_text.starts-with? path ".git\\")
    (string.contains path "/.git/")
    (string.contains path "\\.git\\")
    (source_text.ends-with? path "/.git")
    (source_text.ends-with? path "\\.git")))

(define (clean-dangerous-path? [path : (& path str)])
  (:cold) : bool
  (or
    (= (string.string-length path) 0)
    (string.eq path ".")
    (string.eq path "..")
    (string.eq path "/")
    (string.eq path "\\")
    (clean-vcs-metadata-path? path)))

(define (clean-file-exists? [path : (& path str)])
  (:cold) : bool
  (match (build_run.source-tool-try-file-exists? path)
    [(OkIoBool exists) exists]
    [(ErrIoBool _) false]))

(define (clean-report [dry-run : bool] [path : String])
  (:cold) : unit
  (io.print-format
    "{}"
    (str_cat.str-cat
      (if dry-run
        "Would remove: "
        "Removed: ")
      path
      "\n")))

(define (clean-remove-file [dry-run : bool] [path : String])
  (:cold) : i64
  (if (clean-file-exists? path)
    (if dry-run
      (begin
        (clean-report true path)
        0)
      (match (build_run.source-tool-try-remove-file-if-exists path)
        [(OkIoUnit)
          (clean-report false path)
          0]
        [(ErrIoUnit error)
          (io.print-error
            (str_cat.str-cat
              "clean: failed to remove file "
              path
              ": "
              (io.error-message error)))
          1]))
    0))

(define (clean-remove-dir [dry-run : bool] [path : String])
  (:cold) : i64
  (if (clean-file-exists? path)
    (if dry-run
      (begin
        (clean-report true path)
        0)
      (match (build_run.source-tool-try-remove-dir-if-exists path)
        [(OkIoUnit)
          (clean-report false path)
          0]
        [(ErrIoUnit error)
          (io.print-error
            (str_cat.str-cat
              "clean: failed to remove directory "
              path
              ": "
              (io.error-message error)))
          1]))
    0))

(define (clean-report-error
  [prefix : String]
  [path : String]
  [error : io.IoError])
  (:cold) : i64
  (io.print-error (str_cat.str-cat prefix path ": " (io.error-message error)))
  1)

(define (clean-remove-tree-entry [path : String])
  (:cold) : i64
  (if (clean-vcs-metadata-path? path)
    (begin
      (io.print-error
        (str_cat.str-cat "clean: refusing VCS metadata path " path ""))
      1)
    (match (fs.try-file-kind-no-follow (& path))
      [(ErrFsFileKind error)
        (clean-report-error "clean: failed to inspect " path error)]
      [(OkFsFileKind kind)
        (cond
          [(fs.file-kind-directory? kind) (clean-remove-tree-dir path)]
          [(fs.file-kind-regular? kind)
            (match (build_run.source-tool-try-remove-file-if-exists path)
              [(OkIoUnit) 0]
              [(ErrIoUnit error)
                (clean-report-error "clean: failed to remove file " path error)])]
          [else
            (io.print-error
              (str_cat.str-cat
                "clean: refusing symbolic link or special filesystem node "
                path
                ""))
            1])])))

(define (clean-remove-tree-entries
  [root : (& root str)]
  [entries : fs.FsStringVector])
  (:cold) : i64
  (for [index (iterator.range 0 (fs.string-vector-len (& entries)))]
    (let
      [name : String (fs.string-vector-get (& entries) index "")]
      [path : String (fs.path-join root (& name))]
      [status : i64 (clean-remove-tree-entry path)]
      (unless (= status 0) (return status))))
  0)

(define (clean-remove-tree-dir [path : String])
  (:cold) : i64
  (match (fs.try-read-dir (& path))
    [(ErrIoStringVector error)
      (clean-report-error "clean: failed to read directory " path error)]
    [(OkIoStringVector entries)
      (let
        [status : i64 (clean-remove-tree-entries path entries)]
        (if (not (= status 0))
          status
          (match (build_run.source-tool-try-remove-dir-if-exists path)
            [(OkIoUnit) 0]
            [(ErrIoUnit error)
              (clean-report-error
                "clean: failed to remove directory "
                path
                error)])))]))

(define (clean-remove-tree [dry-run : bool] [path : String])
  (:cold) : i64
  (if (not (clean-file-exists? path))
    0
    (if dry-run
      (begin
        (clean-report true path)
        0)
      (let
        [status : i64
          (clean-remove-tree-entry (owned_view.compiler-owned-shared-view path))]
        (if (= status 0)
          (begin
            (clean-report false path)
            0)
          status)))))

(define (clean-merge-status [left : i64] [right : i64])
  (:cold) : i64
  (if (= left 0)
    right
    left))

(define (clean-source-artifact-safe? [source : String] [path : (& path str)])
  (:cold) : bool
  (and
    (not (clean-dangerous-path? path))
    (not (string.eq source path))
    (not (source_text.ends-with? path ".tl"))))

(define (clean-remove-source-artifact
  [source : String]
  [dry-run : bool]
  [path : String])
  (:cold) : i64
  (if (clean-source-artifact-safe? source path)
    (clean-remove-file dry-run path)
    0))

(define (clean-source [source : String] [dry-run : bool])
  (:cold) : i64
  (let
    [status : i64 0]
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension
            (owned_view.compiler-owned-shared-view source)
            ".s"))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension
            (owned_view.compiler-owned-shared-view source)
            ".ir"))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension
            (owned_view.compiler-owned-shared-view source)
            ".o"))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension
            (owned_view.compiler-owned-shared-view source)
            ".obj"))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension
            (owned_view.compiler-owned-shared-view source)
            ""))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-source-artifact
          (owned_view.compiler-owned-shared-view source)
          dry-run
          (build_run.source-tool-replace-extension source ".exe"))))
    status))

(define (clean-package-name-safe? [name : String])
  (:cold) : bool
  (and
    (load.compiler-load-package-token-valid? (& name))
    (not (string.contains name "/"))
    (not (string.contains name "\\"))))

(define (clean-package-artifact-safe?
  [manifest-dir : String]
  [name : (& name str)]
  [path : (& path str)])
  (:cold) : bool
  (let
    [release-dir : String
      (build_cli_core.build-package-output-dir-profile
        (string.copy (& manifest-dir))
        name
        (pkg_profile.PackageProfile.Release))]
    [release-prefix : String
      (str_cat.str-cat (string.copy (& release-dir)) "/")]
    [dev-dir : String
      (build_cli_core.build-package-output-dir-profile
        manifest-dir
        name
        (pkg_profile.PackageProfile.Dev))]
    [dev-prefix : String (str_cat.str-cat (string.copy (& dev-dir)) "/")]
    (and
      (not (clean-dangerous-path? path))
      (or
        (string.eq path release-dir)
        (source_text.starts-with? path release-prefix)
        (string.eq path dev-dir)
        (source_text.starts-with? path dev-prefix)))))

(define (clean-remove-package-file
  [manifest-dir : String]
  [name : (& name str)]
  [dry-run : bool]
  [path : String])
  (:cold) : i64
  (if (clean-package-artifact-safe? manifest-dir name path)
    (clean-remove-file dry-run path)
    (begin
      (io.print-error
        (str_cat.str-cat "clean: refusing unsafe artifact path " path ""))
      1)))

(define (clean-remove-package-runtime-artifact
  [manifest-dir : String]
  [name : (& name str)]
  [dry-run : bool]
  [path : String])
  (:cold) : i64
  (clean-merge-status
    (clean-remove-package-file
      (owned_view.compiler-owned-shared-view manifest-dir)
      name
      dry-run
      (owned_view.compiler-owned-shared-view path))
    (clean-remove-package-file
      manifest-dir
      name
      dry-run
      (build_cli_core.build-package-runtime-fingerprint-path path))))

(define (clean-remove-package-dir
  [manifest-dir : String]
  [name : (& name str)]
  [dry-run : bool]
  [path : String])
  (:cold) : i64
  (if (clean-package-artifact-safe? manifest-dir name path)
    (clean-remove-dir dry-run path)
    (begin
      (io.print-error
        (str_cat.str-cat "clean: refusing unsafe artifact path " path ""))
      1)))

(define (clean-package-profile
  [manifest-dir : String]
  [name : String]
  [dry-run : bool]
  [profile : pkg_profile.PackageProfile])
  (:cold) : i64
  (let
    [status : i64 0]
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-file
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-asm-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-file
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-obj-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Linux)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-file
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-obj-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Windows)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-runtime-artifact
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-bin-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Linux)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-runtime-artifact
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-bin-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Windows)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-runtime-artifact
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-lib-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Linux)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-runtime-artifact
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-lib-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile
            (Windows)))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-file
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-tlci-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-file
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-tli-path-profile
            (string.copy (& manifest-dir))
            (string.copy (& name))
            profile))))
    (set!
      status
      (clean-merge-status
        status
        (clean-remove-package-dir
          (string.copy (& manifest-dir))
          (string.copy (& name))
          dry-run
          (build_cli_core.build-package-output-dir-profile
            manifest-dir
            (& name)
            profile))))
    status))

(define (clean-package-from-path [manifest-path : String] [dry-run : bool])
  (:cold) : i64
  (match (build_cli_core.build-load-manifest
    (owned_view.compiler-owned-shared-view manifest-path))
    [(Err failure)
      (build_cli_core.build-package-print-failure failure)
      1]
    [(Ok manifest)
      (let
        [manifest-dir : String (load.compiler-load-dirname manifest-path)]
        [name : String manifest.name]
        (if (not
          (clean-package-name-safe?
            (owned_view.compiler-owned-shared-view name)))
          (begin
            (io.print-error
              (str_cat.str-cat "clean: refusing unsafe package name " name ""))
            1)
          (clean-merge-status
            (clean-package-profile
              (string.copy (& manifest-dir))
              (string.copy (& name))
              dry-run
              (pkg_profile.PackageProfile.Dev))
            (clean-package-profile
              manifest-dir
              name
              dry-run
              (pkg_profile.PackageProfile.Release)))))]))

(define (clean-package
  [manifest-path : String]
  [has-manifest : bool]
  [dry-run : bool])
  (:cold) : i64
  (let
    [resolved-manifest : load.CompilerLoadMaybePath
      (load.compiler-load-select-manifest-path manifest-path has-manifest)]
    (match resolved-manifest
      [(CompilerLoadNoPath)
        (io.print-error
          (load.compiler-load-render-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "clean: could not find typelisp.pkg from '.' or any parent directory")))
        1]
      [(CompilerLoadSomePath path) (clean-package-from-path path dry-run)])))

(define (clean-experiments-artifact-path
  [manifest-path : (& manifest-path str)])
  (:cold) : String
  (load.compiler-load-normalize-path
    (load.compiler-load-join-root-path
      (load.compiler-load-dirname manifest-path)
      "target/exp")))

(define (clean-experiments-artifact-safe?
  [manifest-path : String]
  [path : (& path str)])
  (:cold) : bool
  (let
    [expected : String (clean-experiments-artifact-path manifest-path)]
    [normalized : String (load.compiler-load-normalize-path path)]
    (and
      (not (clean-dangerous-path? normalized))
      (string.eq normalized expected)
      (or
        (string.eq expected "target/exp")
        (source_text.ends-with? expected "/target/exp")
        (source_text.ends-with? expected "\\target\\exp")))))

(define (clean-experiments-from-path [manifest-path : String] [dry-run : bool])
  (:cold) : i64
  (match (build_cli_core.build-load-manifest
    (owned_view.compiler-owned-shared-view manifest-path))
    [(Err failure)
      (build_cli_core.build-package-print-failure failure)
      1]
    [(Ok _)
      (let
        [path : String (clean-experiments-artifact-path manifest-path)]
        (if (clean-experiments-artifact-safe? manifest-path path)
          (clean-remove-tree dry-run path)
          (begin
            (io.print-error
              (str_cat.str-cat
                "clean: refusing unsafe experiment artifact path "
                path
                ""))
            1)))]))

(define (clean-experiments
  [manifest-path : String]
  [has-manifest : bool]
  [dry-run : bool])
  (:cold) : i64
  (let
    [resolved-manifest : load.CompilerLoadMaybePath
      (load.compiler-load-select-manifest-path manifest-path has-manifest)]
    (match resolved-manifest
      [(CompilerLoadNoPath)
        (io.print-error
          (load.compiler-load-render-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "clean: could not find typelisp.pkg from '.' or any parent directory")))
        1]
      [(CompilerLoadSomePath path) (clean-experiments-from-path path dry-run)])))

(define (clean-config-from [idx : i64] [count : i64])
  (:cold) : ResultCleanConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "clean"
        "--dry-run --experiments --manifest-path <file>"
        idx
        count)]
    [source : String ""]
    [has-source : bool false]
    [manifest : String ""]
    [has-manifest : bool false]
    [experiments : bool false]
    [dry-run : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--dry-run") (set! dry-run true)]
        [(string.eq args.name "--experiments")
          (if experiments
            (cli_option.cli-args-fail!
              (&mut args)
              "clean: --experiments was provided more than once")
            (set! experiments true))]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "clean: --manifest-path was provided more than once")
            (begin
              (set! manifest (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "clean: unknown flag ")]
        [has-source
          (cli_option.cli-args-fail!
            (&mut args)
            "clean: accepts only one source file")]
        [else
          (set! source (string.copy (& args.arg)))
          (set! has-source true)]))
    (cond
      [args.failed (Err args.error)]
      [(and has-source has-manifest)
        (Err "clean: cannot combine a source file with --manifest-path")]
      [(and has-source experiments)
        (Err "clean: cannot combine a source file with --experiments")]
      [has-source (Ok (Source source dry-run))]
      [experiments (Ok (Experiments manifest has-manifest dry-run))]
      [else (Ok (Package manifest has-manifest dry-run))])))

(define (clean-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (match (clean-config-from idx count)
    [(Ok config)
      (match config
        [(Source source dry-run) (clean-source source dry-run)]
        [(Package manifest has-manifest dry-run)
          (clean-package manifest has-manifest dry-run)]
        [(Experiments manifest has-manifest dry-run)
          (clean-experiments manifest has-manifest dry-run)])]
    [(Err message)
      (io.print-error message)
      1]))