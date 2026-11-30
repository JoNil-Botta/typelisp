;; scaffold_cli_core.tl - selfhost `typelisp new` / `typelisp init` command logic.
;;
;; Shared by the unified `main.tl` dispatcher and `cli_core_tests.tl`.
;; `new [--lib] <name>` creates a package skeleton
;; in `<name>/`;
;; `init [--lib] <name>` creates the skeleton in the current directory. Both
;; refuse to clobber an existing manifest or entry source.
(import stdlib.iterator)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.str_cat)
(import stdlib.string)

;; A package name must be non-empty and contain only name-safe characters
;; (alphanumerics, `-`, `_`): no path separators or whitespace.
(define (scaffold-name-bad-char? [name : (& name str)])
  (:cold) : bool
  (for [idx (iterator.range 0 (string.string-length name))]
    (let
      [c : char (string.string-ref name idx)]
      (unless
        (or
          (and (>= c 'a') (<= c 'z'))
          (and (>= c 'A') (<= c 'Z'))
          (and (>= c '0') (<= c '9'))
          (= c '-')
          (= c '_'))
        (return true))))
  false)

(define (scaffold-name-ok? [name : (& name str)])
  (:cold) : bool
  (and (> (string.string-length name) 0) (not (scaffold-name-bad-char? name))))

;; The `typelisp.pkg` manifest text, matching the `(package ...)` form parsed by
;; compiler_load.tl: name, version, kind ("bin"|"staticlib"), and entry path.
(define (scaffold-manifest [name : String] [kind : String] [entry : String])
  (:cold) : String
  (str_cat.str-cat
    "(package (name \""
    name
    "\") (version \"0.1.0\") (kind \""
    kind
    "\") (entry \""
    entry
    "\"))\n"))

(define (scaffold-bin-source)
  (:cold) : String
  "(import stdlib.io)\n(cfg test (import stdlib.test))\n\n(define (answer) : i64\n  42)\n\n(test answer-is-42 (test.assert-i64-eq (answer) 42 \"answer should be 42\"))\n\n(define (main) : i64\n  (begin\n    (io.print-format \"{}\" \"Hello, TypeLisp!\\n\")\n    0))")

(define (scaffold-lib-source)
  (:cold) : String
  "(cfg test (import stdlib.test))\n\n(define (answer) : i64\n  42)\n\n(test answer-is-42 (test.assert-i64-eq (answer) 42 \"answer should be 42\"))")

(define (scaffold-try-mkdir [path : (& path str)])
  (:cold) : io.ResultIoUnit
  (fs.try-mkdir path))

(define (scaffold-try-write-file [path : (& path str)] [contents : String])
  (:cold) : io.ResultIoUnit
  (io.try-write-file path (byte_buf.str-as-bytes (& contents))))

;; Create a directory, treating an already-existing one as success. A genuine
;; create failure is an error.
(define (scaffold-ensure-dir [path : String])
  (:cold) : io.ResultIoUnit
  (match (scaffold-try-mkdir path)
    [(OkIoUnit) OkIoUnit]
    [(ErrIoUnit _)
      (if (io.file-exists? (owned_view.compiler-owned-shared-view path))
        OkIoUnit
        (scaffold-try-mkdir path))]))

;; Write `contents` to `path`, refusing to overwrite an existing file.
(define (scaffold-write-new
  [path : String]
  [contents : String]
  [name : (& str)]
  [artifact-kind : (& str)])
  (:cold) : i64
  (if (io.file-exists? (owned_view.compiler-owned-shared-view path))
    (begin
      (events.report-error
        (str_cat.str-cat
          "scaffold: refusing to overwrite existing file: "
          path
          "\n"))
      1)
    (match (scaffold-try-write-file path contents)
      [(OkIoUnit)
        (events.artifact! name "" "" artifact-kind path true)
        0]
      [(ErrIoUnit _)
        (events.report-error
          (str_cat.str-cat "scaffold: could not write " path "\n"))
        1])))

;; Create the package-local build-output ignore without changing an existing
;; repository policy during `typelisp init`.
(define (scaffold-write-gitignore [path : String] [name : (& str)])
  (:cold) : i64
  (if (io.file-exists? (owned_view.compiler-owned-shared-view path))
    0
    (scaffold-write-new path "/target/\n" name "scaffold-ignore")))

;; Create `root/src/`, then write the manifest, entry source, and build-output
;; ignore.
(define (scaffold-emit [root : String] [name : String] [is-lib : bool])
  (:cold) : i64
  (let
    [kind : String
      (if is-lib
        "staticlib"
        "bin")]
    [entry : String
      (if is-lib
        "src/lib.tl"
        "src/main.tl")]
    [src-dir : String (str_cat.str-cat root "/src")]
    [pkg-path : String (str_cat.str-cat root "/typelisp.pkg")]
    [src-path : String (str_cat.str-cat root "/" entry)]
    [gitignore-path : String (str_cat.str-cat root "/.gitignore")]
    [source : String
      (if is-lib
        (scaffold-lib-source)
        (scaffold-bin-source))]
    (match (scaffold-ensure-dir (owned_view.compiler-owned-shared-view src-dir))
      [(ErrIoUnit _)
        (events.report-error
          (str_cat.str-cat "scaffold: could not create directory " src-dir "\n"))
        1]
      [(OkIoUnit)
        (let
          [pkg-code : i64
            (scaffold-write-new
              pkg-path
              (scaffold-manifest
                (owned_view.compiler-owned-shared-view name)
                (owned_view.compiler-owned-shared-view kind)
                entry)
              (& name)
              "package-manifest")]
          (if (= pkg-code 0)
            (let
              [src-code : i64
                (scaffold-write-new src-path source (& name) "package-source")]
              (if (= src-code 0)
                (let
                  [gitignore-code : i64
                    (scaffold-write-gitignore gitignore-path (& name))]
                  (if (= gitignore-code 0)
                    (begin
                      (events.write-report
                        (&
                          (str_cat.str-cat
                            "scaffold: created "
                            kind
                            " package "
                            name
                            "\n")))
                      0)
                    gitignore-code))
                src-code))
            pkg-code))])))

(define (scaffold-new [name : String] [is-lib : bool])
  (:cold) : i64
  (if (not (scaffold-name-ok? name))
    (begin
      (events.report-error
        (str_cat.str-cat "scaffold: invalid package name: " name "\n"))
      2)
    (match (scaffold-ensure-dir (owned_view.compiler-owned-shared-view name))
      [(ErrIoUnit _)
        (events.report-error
          (str_cat.str-cat "scaffold: could not create directory " name "\n"))
        1]
      [(OkIoUnit)
        (scaffold-emit (owned_view.compiler-owned-shared-view name) name is-lib)])))

(define (scaffold-init [name : String] [is-lib : bool])
  (:cold) : i64
  (if (not (scaffold-name-ok? name))
    (begin
      (events.report-error
        (str_cat.str-cat "scaffold: invalid package name: " name "\n"))
      2)
    (scaffold-emit "." name is-lib)))

(define (scaffold-usage)
  (:cold) : i64
  (events.report-error "scaffold: usage: (new|init) [--lib] <name>\n")
  2)

;; Parse `[--lib] <name>` from argv starting at `idx`, bounded by `count`, then
;; dispatch to `new` or `init`.
(define (scaffold-dispatch-from
  [is-init : bool]
  [idx : i64]
  [count : i64]
  [is-lib : bool])
  (:cold) : i64
  (if (>= idx count)
    (scaffold-usage)
    (let
      [current : String (cli_option.cli-argv idx)]
      (if (string.eq current "--lib")
        (scaffold-dispatch-from is-init (+ idx 1) count true)
        (if (= (+ idx 1) count)
          (if is-init
            (scaffold-init current is-lib)
            (scaffold-new current is-lib))
          (scaffold-usage))))))

(define (scaffold-new-run-from [start : i64] [count : i64])
  (:cold) : i64
  (scaffold-dispatch-from false start count false))

(define (scaffold-init-run-from [start : i64] [count : i64])
  (:cold) : i64
  (scaffold-dispatch-from true start count false))

(define (scaffold-cli-options) : String
  "--lib")