;; Built-in project templates and publication for new/init.
(import stdlib.iterator)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.string_utf8 as utf8)
(cfg windows (import stdlib.fs_rooted_windows as win))
(cfg (not windows) (import stdlib.fs_rooted_linux as linuxfs))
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
  (not (scaffold-device-name? name)))

(define (scaffold-device-name? [name : (& str)]) : bool
  (let
    [n (string.string-length name)]
    (unless (or (= n 3) (= n 4)) (return false))
    (let
      [lower (overlay.compiler-source-ascii-lower name)]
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
          (<= (string.string-ref lower 3) '9'))))))

;; The `typelisp.pkg` manifest text, matching the `(package ...)` form parsed by
;; compiler_load.tl: name, version, kind ("bin"|"staticlib"), and entry path.
(define (scaffold-manifest
  [name : (& str)]
  [kind : (& str)]
  [entry : (& str)]
  [lint-policy : bool])
  (:cold) : String
  (str_cat.str-cat
    "(package (name \""
    (string.copy name)
    "\") (version \"0.1.0\") (kind \""
    (string.copy kind)
    "\") (entry \""
    (string.copy entry)
    "\")"
    (if lint-policy
      "\n  (lint (rule redundant-begin deny))"
      "")
    ")\n"))

(define (scaffold-bin-source)
  (:cold) : String
  "(import stdlib.io)\n(cfg test (import stdlib.test))\n\n(define (answer) : i64\n  42)\n\n(test answer-is-42 (test.assert-i64-eq (answer) 42 \"answer should be 42\"))\n\n(define (main) : i64\n  (io.print-format \"{}\" \"Hello, TypeLisp!\\n\")\n  0)")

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
  (lint-policy bool)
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
          (cd target/toolchain && scripts/fetch-stage0.sh && target/stage0/typelisp build --release --stdlib-root stdlib)
          export PATH=\"$PWD/target/toolchain/target/release:$PATH\"
          export TYPELISP_STDLIB_ROOT=\"$PWD/target/toolchain/stdlib\"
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
      "(import stdlib.io)\n\n(define (main) : i64\n  (io.print-format \"{}\" \"Hello, TypeLisp!\\n\")\n  0)")))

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
        (scaffold-manifest (& options.name) kind (& entry) options.lint-policy)))))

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

(define (scaffold-separator? [c : char]) : bool
  (cfg windows (fs.path-separator? c) (= c '/')))

(define (scaffold-leaf-start [path : (& str)]) : i64
  (let
    [i (string.string-length path)]
    (while (and
      (> i 0)
      (not (scaffold-separator? (string.string-ref path (- i 1)))))
      (-= i 1))
    i))

(define (scaffold-parent [path : (& str)]) : String
  (let
    [end (scaffold-leaf-start path)]
    (when (= end 0) (return "."))
    (let
      [minimum : i64
        (cfg
          windows
          (if (fs.path-drive-qualified? path)
            3
            1)
          1)]
      (while (and
        (> end minimum)
        (scaffold-separator? (string.string-ref path (- end 1))))
        (-= end 1))
      (string.substring path 0 end))))

(define (scaffold-basename [path : (& str)]) : String
  (let
    [start (scaffold-leaf-start path)]
    (string.substring path start (- (string.string-length path) start))))

(cfg
  windows
  (define (scaffold-win-leaf-ok? [leaf : (& str)]) : bool
    (let
      [n (string.string-length leaf)]
      [dot (string.index-of-byte leaf 0 (cast '.' : u8))]
      (when (= n 0) (return false))
      ;; CreateFile normalizes these spellings while native relative opens
      ;; would create a different literal child.
      (and
        (!= (string.string-ref leaf (- n 1)) '.')
        (!= (string.string-ref leaf (- n 1)) ' ')
        (not
          (scaffold-device-name?
            (string.substring-view
              leaf
              0
              (if (< dot 0)
                n
                dot))))
        (not (>= (string.index-of-byte leaf 0 (cast ':' : u8)) 0))))))

;; The host path API, the native relative open and the event stream must
;; interpret the operand as the same sequence of characters.
(define (scaffold-path-ok? [path : (& str)]) : bool
  (match (utf8.validate path)
    [(Invalid _) (return false)]
    [(Valid) unit])
  (cfg
    windows
    (unsafe
      (let
        [bytes (io.c-string path)]
        [codepage : u32
          (if (= (fs.fs-win-are-file-apis-ansi) 0)
            (cast 1 : u32)
            (cast 0 : u32))]
        (match (win.wide-name path false 32766)
          [(Rejected _) (return false)]
          [(Encoded unicode)
            (let
              [units (array-length unicode)]
              [native (__tl_make-array u16 units)]
              (unless
                (=
                  (cast
                    (fs.fs-win-multi-byte-to-wide-char
                      codepage
                      8
                      (io.array-const-ptr bytes)
                      -1
                      (__tl_array-data native)
                      (cast units : i32))
                    : i64)
                  units)
                (return false))
              (for [i (iterator.range 0 units)]
                (when
                  (!= (array-ref native i) (array-ref unicode i))
                  (return false))))]))))
  true)

;; Return a verified directory handle for the user-selected prefix or for a
;; binding check. Only the trusted parent prefix may follow its final link.
(define (scaffold-open-dir [path : (& str)] [prefix? : bool]) : i64
  (unsafe
    (let
      [bytes (io.c-string path)]
      [handle
        (cfg
          windows
          (fs.fs-win-create-file
            (io.array-const-ptr bytes)
            (cast win.root-access : i64)
            3
            0
            3
            (if prefix?
              0x02000000
              0x02200000)
            0)
          (linuxfs.linux-rooted-raw-openat
            fs.fs-linux-at-fdcwd
            (io.array-const-ptr bytes)
            (bit-or
              linuxfs.fs-linux-rooted-o-path
              linuxfs.fs-linux-rooted-o-directory
              linuxfs.fs-linux-rooted-o-cloexec
              (if prefix?
                (cast 0 : u64)
                linuxfs.fs-linux-rooted-o-nofollow))))]
      (cfg windows (scaffold-admit-dir handle) handle))))

(cfg
  windows
  (define (scaffold-never-cancelled) : bool
    false))

(define (scaffold-close [handle : i64]) : bool
  (unsafe
    (cfg
      windows
      (!= (fs.fs-win-close-handle handle) 0)
      (= (io.platform-close handle) 0))))

;; name is one native basename. Descendants are fixed scaffold components.
(define (scaffold-child
  [parent : i64]
  [name : (& str)]
  [dir? : bool]
  [create? : bool]) : i64
  (when (< parent 0) (return -1))
  (unsafe
    (cfg
      windows
      (match (win.wide-name name true 255)
        [(Rejected _) -1]
        [(Encoded wide)
          (let
            [handle
              (fs.windows-nt-create-handle-or
                (fs.windows-nt-create-file-relative
                  parent
                  (__tl_array-data wide)
                  (cast (* 2 (array-length wide)) : u16)
                  (if dir?
                    win.directory-access
                    (bit-or fs.fs-windows-synchronize (cast 2 : u32)))
                  3
                  (if create?
                    fs.fs-windows-file-create
                    fs.fs-windows-file-open)
                  (bit-or
                    fs.fs-windows-file-synchronous-io-nonalert
                    (if dir?
                      fs.fs-windows-file-directory-file
                      fs.fs-windows-file-non-directory-file)))
                -1)]
            (if dir?
              (scaffold-admit-dir handle)
              handle))])
      (let
        [bytes (io.c-string name)]
        [ptr (io.array-const-ptr bytes)]
        (when
          (and
            dir?
            create?
            (!= (linuxfs.linux-rooted-raw-mkdirat parent ptr 448) 0))
          (return -1))
        (let
          [flags
            (if dir?
              (bit-or
                linuxfs.fs-linux-rooted-o-path
                linuxfs.fs-linux-rooted-directory-open-flags)
              linuxfs.fs-linux-rooted-file-create-flags)]
          ;; Existing directory components may be mount points. A new child
          ;; must stay on the parent's mount, including mkdir's subsequent open.
          (if create?
            (linuxfs.linux-rooted-raw-openat2
              parent
              ptr
              (linuxfs.FsLinuxOpenHow
                flags
                (if dir?
                  (cast 0 : u64)
                  (cast (io.open-mode) : u64))
                linuxfs.fs-linux-rooted-resolve-policy))
            (linuxfs.linux-rooted-raw-openat parent ptr flags)))))))

(define (scaffold-handle-id [handle : i64]) : fs.FsFileIdentity
  (unsafe
    (cfg
      windows
      (let
        [data (__tl_make-array u8 52)]
        ;; BY_HANDLE_FILE_INFORMATION includes attributes and the volume/file ID.
        (if (or
          (= (fs.fs-win-get-file-information handle (io.array-ptr data)) 0)
          (!= (bit-and (fs.metadata-read-u32-from (& data) 0) 0x410) 0x10))
          (fs.FsFileIdentity 0 0)
          (fs.FsFileIdentity
            (cast (fs.metadata-read-u32-from (& data) 28) : u64)
            (bit-or
              (shl (cast (fs.metadata-read-u32-from (& data) 44) : u64) 32)
              (cast (fs.metadata-read-u32-from (& data) 48) : u64)))))
      (let
        [data (__tl_make-array u8 fs.fs-linux-stat-buffer-size)]
        (if (< (linuxfs.linux-rooted-raw-fstat handle (io.array-ptr data)) 0)
          (fs.FsFileIdentity 0 0)
          (fs.FsFileIdentity
            (cast
              (fs.metadata-read-i64-from
                (& data)
                fs.fs-linux-stat-device-offset)
              : u64)
            (cast
              (fs.metadata-read-i64-from (& data) fs.fs-linux-stat-inode-offset)
              : u64)))))))

(cfg
  windows
  (define (scaffold-admit-dir [handle : i64]) : i64
    (when (< handle 0) (return -1))
    (if (= (scaffold-handle-id handle).file 0)
      (begin
        (scaffold-close handle)
        -1)
      handle)))

(define (scaffold-bound? [path : (& str)] [handle : i64]) : bool
  (let
    [current (scaffold-open-dir path false)]
    (when (< current 0) (return false))
    (let
      [before (scaffold-handle-id handle)]
      [now (scaffold-handle-id current)]
      (and
        (scaffold-close current)
        (!= before.file 0)
        (= before.device now.device)
        (= before.file now.file)))))

(define (scaffold-write [parent : i64] [name : (& str)] [contents : (& str)]) : bool
  (let
    [handle (scaffold-child parent name false true)]
    (when (< handle 0) (return false))
    (let
      [written
        (unsafe
          (cfg
            windows
            (match (win.write-contents
              handle
              (byte_buf.str-as-bytes contents)
              (string.string-length contents)
              false
              scaffold-never-cancelled)
              [(Ok) true]
              [_ false])
            (= (io.write-string-fd-status handle contents) 0)))]
      (and (scaffold-close handle) written))))

;; Event paths are relative to the package root and always use `/`.
(define (scaffold-preview
  [path : (& str)]
  [item : (& ScaffoldItem)]
  [name : (& str)]) : unit
  (if (events.enabled?)
    (let
      [out : events.EventRecord (events.begin-record "scaffold-plan")]
      (events.string-field (&mut out) "package" name)
      (events.string-field (&mut out) "artifact_kind" (& item.kind))
      (events.string-field (&mut out) "path" (& item.relative))
      (events.finish-record! out))
    (events.write-report (& (str_cat.str-cat "would create " path "\n")))))

(define (scaffold-artifact!
  [item : (& ScaffoldItem)]
  [name : (& str)]
  [created : bool]) : unit
  (when
    (events.enabled?)
    (events.finish-record!
      (events.artifact-record-with-state
        name
        ""
        ""
        (& item.kind)
        (& item.relative)
        false
        (if created
          "created"
          "skipped")))))

(define (scaffold-root-state [root : (& str)] [is-init : bool]) : i64
  (match (fs.try-file-kind-no-follow root)
    [(ErrFsFileKind (IoNotFound _))
      (cfg
        windows
        (match (win.wide-name (& (scaffold-basename root)) true 255)
          [(Rejected _)
            (scaffold-failure
              (str_cat.str-cat "could not create directory: " root))
            (return -1)]
          [_ unit]))
      0]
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

(defstruct ScaffoldDirectory
  (bound bool)
  (relative String)
  (handle i64))

;; Slot zero owns the root. A directory item owns slot i+1. Empty slots
;; represent omitted or as-yet uncreated directories.
(defstruct ScaffoldDirectories
  (slots (Array ScaffoldDirectory 10)))

(define (scaffold-bind!
  [dirs : (&mut ScaffoldDirectories)]
  [slot : i64]
  [relative : (& str)]
  [handle : i64]) : bool
  (when (< handle 0) (return false))
  (set!
    (array-ref dirs.slots slot)
    (ScaffoldDirectory true (string.copy relative) handle))
  true)

(define (scaffold-parent-handle
  [dirs : (& ScaffoldDirectories)]
  [relative : (& str)]) : i64
  (let
    [parent (fs.dirname relative)]
    (for [i (iterator.range 0 (length dirs.slots))]
      (when
        (and
          (array-ref dirs.slots i).bound
          (string.eq (& (array-ref dirs.slots i).relative) (& parent)))
        (return (array-ref dirs.slots i).handle)))
    -1))

(define (scaffold-check-bindings
  [dirs : (& ScaffoldDirectories)]
  [root : (& str)]) : bool
  (for [i (iterator.range 0 (length dirs.slots))]
    (when
      (array-ref dirs.slots i).bound
      (let
        [path
          (if (= i 0)
            (string.copy root)
            (str_cat.str-cat
              (string.copy root)
              "/"
              (string.copy (& (array-ref dirs.slots i).relative))))]
        (unless
          (scaffold-bound? (& path) (array-ref dirs.slots i).handle)
          (scaffold-failure
            (str_cat.str-cat "directory binding changed: " path))
          (return false)))))
  true)

(define (scaffold-interrupted [path : (& str)]) : i64
  (scaffold-failure
    (str_cat.str-cat
      "creation interrupted; inspect files and retry with init --resume: "
      path))
  1)

(define (scaffold-run
  [root : (& str)]
  [options : (& ScaffoldOptions)]
  [is-init : bool]
  [parent : i64]
  [dirs : (&mut ScaffoldDirectories)]) : i64
  (let
    [kind : String
      (if options.library
        "staticlib"
        "bin")]
    [items (scaffold-plan options (& kind))]
    [reuse (make-array bool 9)]
    [leaf (scaffold-basename root)]
    [pinned? (scaffold-bind! dirs 0 "." (scaffold-open-dir root false))]
    [root-state (scaffold-root-state root is-init)]
    (when (< root-state 0) (return 1))
    (unless (= pinned? (= root-state 1)) (return (scaffold-interrupted root)))
    ;; Report an existing package first, even if its sources also collide.
    (for [n (iterator.range 0 (length items))]
      (let
        [i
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
            (when
              (= state 1)
              (set! (array-ref reuse i) true)
              (when
                (string.eq item.kind "directory")
                (unless
                  (scaffold-bind!
                    dirs
                    (+ i 1)
                    (& item.relative)
                    (scaffold-child
                      (scaffold-parent-handle dirs (& item.relative))
                      (& (fs.basename (& item.relative)))
                      true
                      false))
                  (return (scaffold-interrupted (& path))))))))))
    (when
      (and (= root-state 0) (not options.dry-run))
      (unless
        (scaffold-bind! dirs 0 "." (scaffold-child parent (& leaf) true true))
        (scaffold-failure (str_cat.str-cat "could not create directory: " root))
        (return 1)))
    (unless (scaffold-check-bindings dirs root) (return 1))
    (for [i (iterator.range 0 (length items))]
      (let
        [item (& (array-ref items i))]
        (when
          (= i (- (length items) 1))
          (unless (scaffold-check-bindings dirs root) (return 1)))
        (when
          (and
            (array-ref reuse i)
            (not options.dry-run)
            (not (string.eq item.kind "directory")))
          (scaffold-artifact! item (& options.name) false))
        (unless
          (or (string.eq item.relative "") (array-ref reuse i))
          (let
            [path (str_cat.str-cat root "/" item.relative)]
            [dir? (string.eq item.kind "directory")]
            (if options.dry-run
              (unless dir? (scaffold-preview (& path) item (& options.name)))
              (let
                [parent-fd (scaffold-parent-handle dirs (& item.relative))]
                [name (fs.basename (& item.relative))]
                (if dir?
                  (unless
                    (scaffold-bind!
                      dirs
                      (+ i 1)
                      (& item.relative)
                      (scaffold-child parent-fd (& name) true true))
                    (return (scaffold-interrupted (& path))))
                  (begin
                    (unless
                      (scaffold-write parent-fd (& name) (& item.contents))
                      (return (scaffold-interrupted (& path))))
                    (when
                      (= i (- (length items) 1))
                      (unless (scaffold-check-bindings dirs root) (return 1)))
                    (scaffold-artifact! item (& options.name) true)))))))))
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

(define (scaffold-emit
  [root : (& str)]
  [options : (& ScaffoldOptions)]
  [is-init : bool]) : i64
  (let
    [parent (scaffold-open-dir (& (scaffold-parent root)) true)]
    [dirs (ScaffoldDirectories (make-array ScaffoldDirectory 10))]
    (when
      (< parent 0)
      (scaffold-failure
        (str_cat.str-cat "destination parent must exist: " root))
      (return 1))
    (let
      [result (scaffold-run root options is-init parent (&mut dirs))]
      (for [i (iterator.range 0 (length dirs.slots))]
        (when
          (array-ref dirs.slots i).bound
          (unless
            (scaffold-close (array-ref dirs.slots i).handle)
            (set! result 1))))
      (unless (scaffold-close parent) (set! result 1))
      result)))

(define (scaffold-cli-options) : String
  "--lib --name <name> --layout <src|flat> --readme --license <0BSD> --ci <github> --lint-policy --no-tests --dry-run --resume")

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
      (ScaffoldOptions "" false false false false false false true false false)]
    [operand : String ""]
    [explicit-name false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--lint-policy") (set! options.lint-policy true)]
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
        (if is-init
          "usage: init [options] (<name> | --name <name>)"
          "usage: new [options] <destination>"))
      (return 2))
    (let
      [root
        (if is-init
          "."
          (string.copy (& operand)))]
      (unless
        (scaffold-path-ok? (& root))
        (scaffold-failure
          "destination must be losslessly representable as UTF-8")
        (return 2))
      (unless
        is-init
        (let
          [end (string.string-length (& root))]
          (while (and
            (> end 1)
            (scaffold-separator? (string.string-ref root (- end 1))))
            (-= end 1))
          (set! root (string.substring (& operand) 0 end))))
      (unless
        is-init
        (let
          [leaf (scaffold-basename (& root))]
          (when
            (or
              (string.eq leaf "")
              (string.eq leaf ".")
              (string.eq leaf "..")
              (cfg windows (not (scaffold-win-leaf-ok? (& leaf))) false)
              (and
                (cfg windows (fs.path-drive-qualified? (& root)) false)
                (not (fs.path-absolute? (& root)))))
            (scaffold-failure "new requires a destination directory name")
            (return 2))))
      (unless
        explicit-name
        (set!
          options.name
          (if is-init
            (string.copy (& operand))
            (scaffold-basename (& root)))))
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