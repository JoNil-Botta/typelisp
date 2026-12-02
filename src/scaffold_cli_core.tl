;; Built-in project templates and publication for new/init.
(import stdlib.iterator)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.str_cat)
(import stdlib.string)
(import compiler_load as loader)
(import compiler_source_overlay as overlay)

;; Package names also become build output basenames on both hosts.
(define (scaffold-name-ok? [name : (& str)]) : bool
  (when
    (or
      (string.eq name "")
      (cli_option.cli-flag? name)
      (not (loader.compiler-load-package-token-valid? name)))
    (return false))
  (let
    [n (string.string-length name)]
    (unless (or (= n 3) (= n 4)) (return true))
    (let
      [lower (overlay.compiler-source-ascii-lower name)]
      (not
        (or
          (string.eq lower "con")
          (string.eq lower "prn")
          (string.eq lower "aux")
          (string.eq lower "nul")
          (and
            (= n 4)
            (or
              (string.is-string-prefix-at lower "com" 0)
              (string.is-string-prefix-at lower "lpt" 0))
            (>= (string.string-ref lower 3) '1')
            (<= (string.string-ref lower 3) '9')))))))

;; The `typelisp.pkg` manifest text, matching the `(package ...)` form parsed by
;; compiler_load.tl: name, version, kind ("bin"|"staticlib"), and entry path.
(define (scaffold-manifest [name : (& str)] [kind : (& str)] [entry : (& str)])
  (:cold) : String
  (str_cat.str-cat
    "(package (name \""
    (string.copy name)
    "\") (version \"0.1.0\") (kind \""
    (string.copy kind)
    "\") (entry \""
    (string.copy entry)
    "\"))\n"))

(define (scaffold-bin-source)
  (:cold) : String
  "(import stdlib.io)\n(cfg test (import stdlib.test))\n\n(define (answer) : i64\n  42)\n\n(test answer-is-42 (test.assert-i64-eq (answer) 42 \"answer should be 42\"))\n\n(define (main) : i64\n  (begin\n    (io.print-format \"{}\" \"Hello, TypeLisp!\\n\")\n    0))")

(define (scaffold-lib-source)
  (:cold) : String
  "(cfg test (import stdlib.test))\n\n(define (answer) : i64\n  42)\n\n(test answer-is-42 (test.assert-i64-eq (answer) 42 \"answer should be 42\"))")

(defstruct ScaffoldOptions
  (name String)
  (library bool)
  (flat bool)
  (readme bool)
  (license bool)
  (ci bool)
  (tests bool)
  (dry-run bool)
  (resume bool))

(define (scaffold-ci) : String
  "name: TypeLisp
on: [push, pull_request]
permissions:
  contents: read
jobs:
  project:
    strategy:
      matrix:
        os: [ubuntu-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
      - uses: actions/checkout@v4
        with:
          repository: JoNil-Botta/typelisp
          path: target/toolchain
      - shell: bash
        run: |
          set -eu
          target/toolchain/scripts/fetch-stage0.sh
          export PATH=\"$PWD/target/toolchain/target/stage0:$PATH\"
          typelisp check
          typelisp test
          typelisp fmt --check
          typelisp lint --check
          typelisp build
")

(define (scaffold-license) : String
  "SPDX-License-Identifier: 0BSD

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted.

THE SOFTWARE IS PROVIDED \"AS IS\" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY
AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM
LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR
OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
PERFORMANCE OF THIS SOFTWARE.
")

(define (scaffold-source [options : (& ScaffoldOptions)]) : String
  (if options.tests
    (if options.library
      (scaffold-lib-source)
      (scaffold-bin-source))
    (if options.library
      "(define (answer) : i64\n  42)"
      "(import stdlib.io)\n\n(define (main) : i64\n  (begin\n    (io.print-format \"{}\" \"Hello, TypeLisp!\\n\")\n    0))")))

;; An empty relative path leaves the optional item out. Directory entries
;; precede their children. The manifest is the last file published.
(defstruct ScaffoldItem
  (relative String)
  (kind String)
  (contents String))

(define (scaffold-plan [options : (& ScaffoldOptions)] [kind : (& str)]) : (Array
    ScaffoldItem
    9)
  (let
    [leaf : String
      (if options.library
        "lib.tl"
        "main.tl")]
    [entry : String
      (if options.flat
        (string.copy (& leaf))
        (str_cat.str-cat "src/" leaf))]
    (array
      (ScaffoldItem
        (if options.flat
          ""
          "src")
        "directory"
        "")
      (ScaffoldItem
        (string.copy (& entry))
        "package-source"
        (scaffold-source options))
      (ScaffoldItem ".gitignore" "scaffold-ignore" "/target/\n")
      (ScaffoldItem
        (if options.readme
          "README.md"
          "")
        "scaffold-readme"
        (str_cat.str-cat
          "# "
          (string.copy (& options.name))
          "\n\n"
          (string.copy kind)
          " package with entry `"
          (string.copy (& entry))
          "`.\n\n```sh\ntypelisp check\ntypelisp test\ntypelisp fmt --check\ntypelisp lint --check\ntypelisp build\n```\n"))
      (ScaffoldItem
        (if options.license
          "LICENSE"
          "")
        "scaffold-license"
        (scaffold-license))
      (ScaffoldItem
        (if options.ci
          ".github"
          "")
        "directory"
        "")
      (ScaffoldItem
        (if options.ci
          ".github/workflows"
          "")
        "directory"
        "")
      (ScaffoldItem
        (if options.ci
          ".github/workflows/typelisp.yml"
          "")
        "scaffold-ci"
        (scaffold-ci))
      (ScaffoldItem
        "typelisp.pkg"
        "package-manifest"
        (scaffold-manifest (& options.name) kind (& entry))))))

(define (scaffold-failure [message : String]) : unit
  (events.report-error (str_cat.str-cat "scaffold: " message "\n")))

(define (scaffold-io-failure [prefix : (& str)] [error : io.IoError]) : i64
  (scaffold-failure
    (str_cat.str-cat (string.copy prefix) (io.error-message error)))
  1)

;; Return 0 for a missing node, 1 for an existing reusable node, -1 on conflict.
(define (scaffold-probe
  [path : (& str)]
  [item : (& ScaffoldItem)]
  [resume : bool]) : i64
  (match (fs.try-file-metadata-no-follow path)
    [(ErrFsMetadata (IoNotFound _)) (return 0)]
    [(ErrFsMetadata error)
      (scaffold-io-failure "could not inspect file: " error)
      (return -1)]
    [(OkFsMetadata metadata)
      (when
        (and
          (fs.file-kind-directory? metadata.kind)
          (string.eq item.kind "directory"))
        (return 1))
      (when
        (fs.file-kind-regular? metadata.kind)
        (when (string.eq item.kind "scaffold-ignore") (return 1))
        (when
          (and
            resume
            (= metadata.size (string.string-length (& item.contents))))
          (match (io.try-read-file path)
            [(OkIoBytes data)
              (when
                (string.eq (byte_buf.to-string data) (& item.contents))
                (return 1))]
            [(ErrIoBytes error)
              (scaffold-io-failure "could not read file: " error)
              (return -1)])))])
  (scaffold-failure
    (str_cat.str-cat "refusing to overwrite existing file: " path))
  -1)

(define (scaffold-write [path : (& str)] [contents : (& str)]) : io.ResultIoUnit
  (match (io.file-open path (OpenWriteCreateNew))
    [(ErrIoFile error) (ErrIoUnit error)]
    [(OkIoFile handle)
      (match (io.file-write handle (byte_buf.str-as-bytes contents))
        [(ErrIoUnit error)
          (io.file-close handle)
          (ErrIoUnit error)]
        [(OkIoUnit) (io.file-close handle)])]))

(define (scaffold-preview [path : (& str)] [kind : (& str)] [name : (& str)]) : unit
  (if (events.enabled?)
    (let
      [out : events.EventRecord (events.begin-record "scaffold-plan")]
      (events.string-field (&mut out) "package" name)
      (events.string-field (&mut out) "artifact_kind" kind)
      (events.cache-path-field (&mut out) "path" path)
      (events.finish-record! out))
    (events.write-report (& (str_cat.str-cat "would create " path "\n")))))

(define (scaffold-root-state [root : (& str)] [is-init : bool]) : i64
  (match (fs.try-file-kind-no-follow root)
    [(ErrFsFileKind (IoNotFound _))
      (match (fs.try-file-kind (& (fs.dirname root)))
        [(OkFsFileKind parent)
          (when (fs.file-kind-directory? parent) (return 0))]
        [_ unit])
      (scaffold-failure
        (str_cat.str-cat "destination parent must exist: " root))
      -1]
    [(ErrFsFileKind error)
      (scaffold-io-failure "could not create directory: " error)
      -1]
    [(OkFsFileKind node)
      (unless
        (fs.file-kind-directory? node)
        (scaffold-failure
          (str_cat.str-cat "destination must be a directory: " root))
        (return -1))
      (unless
        is-init
        (match (fs.try-read-dir root)
          [(OkIoStringVector entries)
            (when
              (> (fs.string-vector-len (& entries)) 0)
              (scaffold-failure
                (str_cat.str-cat "destination is not empty: " root))
              (return -1))]
          [(ErrIoStringVector error)
            (scaffold-io-failure "could not inspect directory: " error)
            (return -1)]))
      1]))

(define (scaffold-emit
  [root : (& str)]
  [options : (& ScaffoldOptions)]
  [is-init : bool]) : i64
  (let
    [kind : String
      (if options.library
        "staticlib"
        "bin")]
    [root-state : i64 (scaffold-root-state root is-init)]
    [items (scaffold-plan options (& kind))]
    (when (< root-state 0) (return 1))
    ;; Report an existing package first, even if its sources also collide.
    (for [n (iterator.range 0 (length items))]
      (let
        [i : i64
          (if (= n 0)
            (- (length items) 1)
            (- n 1))]
        [item (& (array-ref items i))]
        (unless
          (string.eq item.relative "")
          (let
            [path (str_cat.str-cat root "/" item.relative)]
            [state (scaffold-probe (& path) item options.resume)]
            (when (< state 0) (return 1))
            (when (= state 1) (set! (array-ref items i).relative ""))))))
    (when
      (and (= root-state 0) (not options.dry-run))
      (match (fs.try-mkdir root)
        [(OkIoUnit) unit]
        [(ErrIoUnit error)
          (return (scaffold-io-failure "could not create directory: " error))]))
    (for [i (iterator.range 0 (length items))]
      (when
        (not (string.eq (& (array-ref items i).relative) ""))
        (let
          [item (& (array-ref items i))]
          [path (str_cat.str-cat root "/" item.relative)]
          [dir? (string.eq item.kind "directory")]
          (if options.dry-run
            (unless
              dir?
              (scaffold-preview (& path) (& item.kind) (& options.name)))
            (match (if dir?
              (fs.try-mkdir (& path))
              (scaffold-write (& path) (& item.contents)))
              [(ErrIoUnit error)
                (return
                  (scaffold-io-failure
                    "creation interrupted; inspect files and retry with init --resume: "
                    error))]
              [(OkIoUnit)
                (unless
                  dir?
                  (events.artifact!
                    (& options.name)
                    ""
                    ""
                    (& item.kind)
                    (& path)
                    true))])))))
    (unless
      options.dry-run
      (events.write-report
        (&
          (str_cat.str-cat
            "scaffold: created "
            kind
            " package "
            options.name
            "\n"))))
    0))

(define (scaffold-cli-options) : String
  "--lib --name <name> --layout <src|flat> --readme --license <0BSD> --ci <github> --no-tests --dry-run --resume")

(define (scaffold-dispatch-from [is-init : bool] [idx : i64] [count : i64]) : i64
  (let
    [args
      (cli_option.cli-args
        (if is-init
          "init"
          "new")
        (scaffold-cli-options)
        idx
        count)]
    [options
      (ScaffoldOptions "" false false false false false true false false)]
    [operand : String ""]
    [explicit-name false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--lib") (set! options.library true)]
        [(string.eq args.name "--dry-run") (set! options.dry-run true)]
        [(string.eq args.name "--resume") (set! options.resume true)]
        [(string.eq args.name "--no-tests") (set! options.tests false)]
        [(string.eq args.name "--readme") (set! options.readme true)]
        [(string.eq args.name "--name")
          (when
            explicit-name
            (cli_option.cli-args-fail! (&mut args) "duplicate --name"))
          (set! explicit-name true)
          (set! options.name (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--layout")
          (let
            [v (cli_option.cli-args-value (& args))]
            (set! options.flat (string.eq v "flat"))
            (unless
              (or options.flat (string.eq v "src"))
              (cli_option.cli-args-fail!
                (&mut args)
                "--layout requires src or flat")))]
        [(string.eq args.name "--license")
          (set!
            options.license
            (string.eq (cli_option.cli-args-value (& args)) "0BSD"))
          (unless
            options.license
            (cli_option.cli-args-fail! (&mut args) "--license requires 0BSD"))]
        [(string.eq args.name "--ci")
          (set!
            options.ci
            (string.eq (cli_option.cli-args-value (& args)) "github"))
          (unless
            options.ci
            (cli_option.cli-args-fail! (&mut args) "--ci requires github"))]
        [(cli_option.cli-flag? (& args.arg))
          (cli_option.cli-args-fail-arg! (&mut args) "unknown flag ")]
        [(or (not (string.eq operand "")) (string.eq args.arg ""))
          (cli_option.cli-args-fail!
            (&mut args)
            "expected one non-empty operand")]
        [else (set! operand (string.copy (& args.arg)))]))
    (when args.failed (scaffold-failure args.error) (return 2))
    (when
      (and options.resume (not is-init))
      (scaffold-failure "--resume requires init")
      (return 2))
    (when
      (if is-init
        (= explicit-name (not (string.eq operand "")))
        (string.eq operand ""))
      (scaffold-failure
        "usage: new [options] <destination> or init [options] <name>")
      (return 2))
    (let
      [root
        (if is-init
          "."
          (string.copy (& operand)))]
      (unless
        is-init
        (let
          [end (string.string-length (& root))]
          (while (and
            (> end 1)
            (fs.path-separator? (string.string-ref root (- end 1))))
            (-= end 1))
          (set! root (string.substring (& operand) 0 end))))
      (unless
        is-init
        (let
          [leaf (fs.basename (& root))]
          (when
            (or
              (string.eq leaf "")
              (string.eq leaf ".")
              (string.eq leaf "..")
              (and
                (fs.path-drive-qualified? (& root))
                (not (fs.path-absolute? (& root)))))
            (scaffold-failure "new requires a destination directory name")
            (return 2))))
      (unless
        explicit-name
        (set!
          options.name
          (if is-init
            (string.copy (& operand))
            (fs.basename (& root)))))
      (unless
        (scaffold-name-ok? (& options.name))
        (scaffold-failure
          (str_cat.str-cat "invalid package name: " options.name))
        (return 2))
      (scaffold-emit (& root) (& options) is-init))))

(define (scaffold-new-run-from [start : i64] [count : i64])
  (:cold) : i64
  (scaffold-dispatch-from false start count))

(define (scaffold-init-run-from [start : i64] [count : i64])
  (:cold) : i64
  (scaffold-dispatch-from true start count))