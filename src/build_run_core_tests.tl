(import native_tool_config_core as native_tools)

;; build_run_core_tests.tl - White-box tests for source-tool builds: link
;; inputs and the Windows linker options.
(import stdlib.iterator)
(import compiler_backend_state as be_state)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import compiler_parse_core as parser)
(import compiler_ast_types as ast)
(import stdlib.process)
(import stdlib.string)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.test)
(import build_run_core as build_run)
(import package_policy_core as pkg_policy)
(import compiler_backend_source_tests as source_tests)
(import compiler_backend_final_tests as final_tests)

(define (source-tool-string-list-eq?
  [left : process.ProcessStringList]
  [right : process.ProcessStringList]) : bool
  (let
    [n : i64 (process.args-count left)]
    [i : i64 0]
    [same : bool (= n (process.args-count right))]
    (while (and same (< i n))
      (if (string.eq (process.args-ref left i) (process.args-ref right i))
        unit
        (set! same false))
      (+= i 1))
    same))

(define (source-tool-link-inputs-eq?
  [left : build_run.SourceToolLinkInputs]
  [right : build_run.SourceToolLinkInputs]) : bool
  (and
    (source-tool-string-list-eq?
      (build_run.source-tool-link-inputs-libs left)
      (build_run.source-tool-link-inputs-libs right))
    (source-tool-string-list-eq?
      (build_run.source-tool-link-inputs-search-dirs left)
      (build_run.source-tool-link-inputs-search-dirs right))
    (source-tool-string-list-eq?
      (build_run.source-tool-link-inputs-raw-args left)
      (build_run.source-tool-link-inputs-raw-args right))
    (source-tool-string-list-eq?
      (build_run.source-tool-link-inputs-archives left)
      (build_run.source-tool-link-inputs-archives right))))

(define (source-tool-link-inputs-dedupe-smoke-ok?) : bool
  (let
    [metadata-inputs : build_run.SourceToolLinkInputs
      (match (parser.parse-ast-source
        "(extern (first) : i64 (:link-lib \"m\"))
         (extern (second) : i64 (:link-lib \"m\") (:link-search \"native\") (:link-arg \"-Wl,a\"))
         (extern (unannotated) : i64)")
        [(Ok (Program decls))
          (build_run.source-tool-link-inputs-from-decls
            (& (deref decls))
            (& (ast.ast-decl-path-list-new)))]
        [_ (return false)])]
    [explicit-inputs : build_run.SourceToolLinkInputs
      (build_run.source-tool-link-inputs-add-raw-arg
        (build_run.source-tool-link-inputs-add-raw-arg
          (build_run.source-tool-link-inputs-add-search-dir
            (build_run.source-tool-link-inputs-add-search-dir
              (build_run.source-tool-link-inputs-add-lib
                (build_run.source-tool-link-inputs-add-lib
                  (build_run.source-tool-link-inputs-empty)
                  "m")
                "z")
              "native")
            "cli")
          "-Wl,a")
        "-Wl,b")]
    [expected : build_run.SourceToolLinkInputs
      (build_run.SourceToolLinkInputs
        (process.args-cons "m" (process.args-cons "z" (process.args-empty)))
        (process.args-cons
          "native"
          (process.args-cons "cli" (process.args-empty)))
        (process.args-cons
          "-Wl,a"
          (process.args-cons "-Wl,b" (process.args-empty)))
        (process.args-empty)
        (build_run.source-tool-link-origins-empty)
        "")]
    (source-tool-link-inputs-eq?
      (build_run.source-tool-link-inputs-merge-with
        (& metadata-inputs)
        (& explicit-inputs)
        true)
      expected)))

(define (source-tool-windows-system-libs-smoke-ok?) : bool
  (let
    [libs : process.ProcessStringList (build_run.source-tool-windows-link-libs)]
    (and
      (= (process.args-count libs) 2)
      (string.eq (process.args-ref libs 0) "kernel32.lib")
      (string.eq (process.args-ref libs 1) "ntdll.lib"))))

(define (source-tool-windows-stack-reserve-smoke-ok?) : bool
  (let
    [linker-args
      (build_run.source-tool-windows-linker-args
        "input.obj"
        "output.exe"
        (build_run.source-tool-link-inputs-empty)
        false
        "")]
    (build_run.source-tool-string-list-contains?
      linker-args
      (& (build_run.source-tool-windows-stack-reserve-arg)))))

(define (source-tool-windows-reproducible-linker-smoke-ok?) : bool
  (let
    [linker-args
      (build_run.source-tool-windows-linker-args
        "input.obj"
        "output.exe"
        (build_run.source-tool-link-inputs-empty)
        false
        "")]
    (build_run.source-tool-string-list-contains? linker-args "/Brepro")))

(define (source-tool-windows-debug-linker-smoke-ok?) : bool
  (let
    [debug-args
      (build_run.source-tool-windows-linker-args
        "input.obj"
        "output.exe"
        (build_run.source-tool-link-inputs-empty)
        true
        "app.pdb")]
    [release-args
      (build_run.source-tool-windows-linker-args
        "input.obj"
        "output.exe"
        (build_run.source-tool-link-inputs-empty)
        false
        "")]
    (and
      (build_run.source-tool-string-list-contains? debug-args "/DEBUG")
      (build_run.source-tool-string-list-contains?
        debug-args
        "/PDBALTPATH:app.pdb")
      (not (build_run.source-tool-string-list-contains? release-args "/DEBUG")))))

(define (source-tool-linux-assembly-object-smoke-ok?) : bool
  (match (source_tests.assemble-source-for-target
    "(define answer : i64 40)
(define (inc [x : i64]) : i64 (+ x 1))
(define (main) : i64 (inc answer))"
    (Linux))
    [(Ok obj)
      (and
        (>= (final_tests.elf-section (& obj) ".text") 0)
        (string.contains (& obj) "_tl_start"))]
    [(Err _) false]))

(define (source-tool-windows-assembly-object-smoke-ok?) : bool
  (match (source_tests.assemble-source-for-target
    "(extern (unused-direct [value : i64]) : i64
  (:symbol \"typelisp_unused_direct\"))
(extern unused-data (:symbol \"typelisp_unused_data\") : i64)
(extern unused-fnptr (:symbol \"typelisp_unused_fnptr\") : (CFunc non-null (-> i64 i64)))
(define (main) : i64 0)"
    (Windows))
    [(Ok obj)
      (and
        (final_tests.coff-defined-symbol-once? (& obj) "_tl_start")
        (not (string.contains (& obj) "typelisp_unused_direct"))
        (not (string.contains (& obj) "typelisp_unused_data"))
        (not (string.contains (& obj) "typelisp_unused_fnptr")))]
    [(Err _) false]))

(define (source-tool-windows-allocation-object-smoke-ok?) : bool
  (match (source_tests.assemble-source-for-target
    "(define (main) : i64
  (let [items : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (array-length items)))"
    (Windows))
    [(Ok obj) (final_tests.coff-defined-symbol-once? (& obj) "tl_alloc")]
    [(Err _) false]))

(define (source-tool-windows-extern-relocations-smoke-ok?) : bool
  (match (source_tests.assemble-source-for-target
    "(extern (a) : i64 (:symbol \"GetStdHandle\"))
(extern (b) : i64 (:symbol \"NtCreateFile\"))
(extern (c) : i64 (:symbol \"GetCurrentProcessId\"))
(extern (d) : i64 (:symbol \"NtOpenFile\"))
(define (main) : i64 (+ (a) (b) (c) (d)))"
    (Windows))
    [(Ok obj)
      (and
        (final_tests.coff-text-relocation-to? (& obj) "GetStdHandle")
        (final_tests.coff-text-relocation-to? (& obj) "NtCreateFile")
        (final_tests.coff-text-relocation-to? (& obj) "GetCurrentProcessId")
        (final_tests.coff-text-relocation-to? (& obj) "NtOpenFile"))]
    [(Err _) false]))

(define (source-tool-test-list [items : cli_svec.Vec]) : process.ProcessStringList
  (let
    [out : process.ProcessStringList (process.args-empty)]
    (for [index (iterator.range 0 (cli_svec.len (& items)))]
      (set!
        out
        (process.args-append
          out
          (process.args-single (cli_svec.get (& items) index "")))))
    out))

(define (source-tool-test-strings2 [a : String] [b : String]) : process.ProcessStringList
  (process.args-cons a (process.args-single b)))

;; A dependency section: one library, search path, raw argument and two
;; archives, each declared by a package.
(define (source-tool-dependency-section-inputs) : build_run.SourceToolLinkInputs
  (build_run.source-tool-link-inputs-add-origin
    (build_run.source-tool-link-inputs-merge-with
      (&
        (build_run.source-tool-link-inputs-add-raw-arg
          (build_run.source-tool-link-inputs-add-search-dir
            (build_run.source-tool-link-inputs-add-lib
              (build_run.source-tool-link-inputs-empty)
              "m")
            "native dir")
          "-Wl,--as-needed"))
      (&
        (build_run.source-tool-link-inputs-from-archives
          (source-tool-test-strings2 "wa.a" "wb.a")))
      true)
    "library"
    "m"
    "package `wa` (wa/typelisp.pkg) field `linux-libraries`"))

;; Linux groups the dependency section so archives and libraries resolve in any
;; order; without archives the command keeps its historical shape. Windows
;; appends the archives after the raw arguments.
(define (source-tool-link-dependency-rendering-smoke-ok?) : bool
  (let
    [inputs : build_run.SourceToolLinkInputs
      (source-tool-dependency-section-inputs)]
    [linux : process.ProcessStringList
      (build_run.source-tool-link-inputs-linux-args (& inputs))]
    [windows : process.ProcessStringList
      (build_run.source-tool-link-inputs-windows-args (& inputs))]
    [no-archives : process.ProcessStringList
      (build_run.source-tool-link-inputs-linux-args
        (&
          (build_run.source-tool-link-inputs-add-lib
            (build_run.source-tool-link-inputs-empty)
            "m")))]
    [expected-linux : cli_svec.Vec (cli_svec.new)]
    [expected-windows : cli_svec.Vec (cli_svec.new)]
    (cli_svec.push-ref! (&mut expected-linux) "-Lnative dir")
    (cli_svec.push-ref! (&mut expected-linux) "-Wl,--start-group")
    (cli_svec.push-ref! (&mut expected-linux) "-lm")
    (cli_svec.push-ref! (&mut expected-linux) "-Wl,--as-needed")
    (cli_svec.push-ref! (&mut expected-linux) "wa.a")
    (cli_svec.push-ref! (&mut expected-linux) "wb.a")
    (cli_svec.push-ref! (&mut expected-linux) "-Wl,--end-group")
    (cli_svec.push-ref! (&mut expected-windows) "/LIBPATH:native dir")
    (cli_svec.push-ref! (&mut expected-windows) "m.lib")
    (cli_svec.push-ref! (&mut expected-windows) "-Wl,--as-needed")
    (cli_svec.push-ref! (&mut expected-windows) "wa.a")
    (cli_svec.push-ref! (&mut expected-windows) "wb.a")
    (and
      (source-tool-string-list-eq? linux (source-tool-test-list expected-linux))
      (source-tool-string-list-eq?
        windows
        (source-tool-test-list expected-windows))
      (source-tool-string-list-eq? no-archives (process.args-single "-lm")))))

;; Libraries, search paths and archives merge once; raw arguments merge once
;; only when asked, since another package's copy may be half of a positional
;; pair; every origin is kept.
(define (source-tool-link-dependency-merge-smoke-ok?) : bool
  (let
    [left : build_run.SourceToolLinkInputs
      (source-tool-dependency-section-inputs)]
    [right : build_run.SourceToolLinkInputs
      (source-tool-dependency-section-inputs)]
    [kept : build_run.SourceToolLinkInputs
      (build_run.source-tool-link-inputs-merge-with (& left) (& right) false)]
    [deduped : build_run.SourceToolLinkInputs
      (build_run.source-tool-link-inputs-merge-with (& left) (& right) true)]
    [origins : build_run.SourceToolLinkOrigins
      (build_run.source-tool-link-inputs-origins (& kept))]
    (and
      (source-tool-string-list-eq?
        (build_run.source-tool-link-inputs-libs (& kept))
        (process.args-single "m"))
      (source-tool-string-list-eq?
        (build_run.source-tool-link-inputs-search-dirs (& kept))
        (process.args-single "native dir"))
      (source-tool-string-list-eq?
        (build_run.source-tool-link-inputs-archives (& kept))
        (source-tool-test-strings2 "wa.a" "wb.a"))
      (source-tool-string-list-eq?
        (build_run.source-tool-link-inputs-raw-args (& kept))
        (source-tool-test-strings2 "-Wl,--as-needed" "-Wl,--as-needed"))
      (source-tool-string-list-eq?
        (build_run.source-tool-link-inputs-raw-args (& deduped))
        (process.args-single "-Wl,--as-needed"))
      (= (process.args-count origins.kinds) 2))))

;; A linker's missing-library report names the declarations that asked for it
;; and the quoted search paths; other failures get no notes.
(define (source-tool-link-failure-notes-smoke-ok?) : bool
  (let
    [inputs : build_run.SourceToolLinkInputs
      (build_run.source-tool-link-inputs-add-search-dir
        (source-tool-dependency-section-inputs)
        "it's")]
    [gnu : String "/usr/bin/ld: cannot find -lm: No such file or directory\n"]
    [lld : String "ld.lld: error: unable to find library -lm\n"]
    [msvc : String
      "LINK : fatal error LNK1181: cannot open input file 'm.lib'\n"]
    [other : String "/usr/bin/ld: main.o: undefined reference to `f'\n"]
    [expected : String
      "\nnote: native library `m` is required by package `wa` (wa/typelisp.pkg) field `linux-libraries`\nnote: search paths: 'native dir' 'it'\\''s' and the linker's defaults"]
    (and
      (string.eq
        (build_run.source-tool-link-failure-notes (& gnu) (& inputs))
        (& expected))
      (string.eq
        (build_run.source-tool-link-failure-notes (& lld) (& inputs))
        (& expected))
      (string.eq
        (build_run.source-tool-link-failure-notes (& msvc) (& inputs))
        (& expected))
      (string.eq
        (build_run.source-tool-link-failure-notes (& other) (& inputs))
        "")
      (string.eq
        (build_run.source-tool-missing-library-in-line "cannot find -l")
        "")
      (string.eq
        (build_run.source-tool-missing-library-in-line
          "cannot open input file 'x.obj'")
        "x.obj"))))

(define (source-tool-link-dependency-section-smoke-ok?) : bool
  (and
    (source-tool-link-dependency-rendering-smoke-ok?)
    (source-tool-link-dependency-merge-smoke-ok?)
    (source-tool-link-failure-notes-smoke-ok?)))

(test
  source-tool-deterministic-archive-argv
  (let
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings (& (native_tools.capture ".")) Linux)]
    [command : process.ProcessCommand
      (build_run.source-tool-archiver-command
        (& tools)
        "input object.o"
        "output archive.a")]
    (if (and
      (string.eq
        (process.command-executable (& command))
        (process.command-executable (& tools.archiver)))
      (source-tool-string-list-eq?
        (process.command-argv (& command))
        (process.args-cons
          "rcsD"
          (process.args-cons
            "output archive.a"
            (process.args-single "input object.o"))))
      (source-tool-string-list-eq?
        (build_run.source-tool-windows-msvc-archiver-args
          "input object.obj"
          "output archive.lib")
        (process.args-cons
          "/NOLOGO"
          (process.args-cons
            "/Brepro"
            (process.args-cons
              "/OUT:output archive.lib"
              (process.args-single "input object.obj")))))
      (source-tool-string-list-eq?
        (build_run.source-tool-windows-llvm-archiver-args
          "input object.obj"
          "output archive.lib")
        (process.args-cons
          "--format=coff"
          (process.args-cons
            "rcsD"
            (process.args-cons
              "output archive.lib"
              (process.args-single "input object.obj"))))))
      unit
      (begin
        (/ 1 0)
        unit))))

(test
  source-tool-external-archiver-rejects-unknown-windows-command
  (let
    [tools : native_tools.SourceToolBindings (native_tools.empty-bindings)]
    (set! tools.archiver (process.command "llvm-lib.exe" (process.args-empty)))
    (match (build_run.source-tool-windows-archiver-command
      (& tools)
      "input.obj"
      "output.lib")
      [(Err message)
        (if (string.is-string-prefix-at
          (& message)
          "TYPELISP_WINDOWS_LIB must resolve to"
          0)
          unit
          (begin
            (/ 1 0)
            unit))]
      [(Ok _)
        (/ 1 0)
        unit])))

(define (assert-archive-member-errors [target : be_state.CompilerBackendTarget]) : unit
  (match (build_run.source-tool-assemble-archive-member-text
    target
    "valid.o"
    "input.s"
    ".text\nfrobnicate\n")
    [(Err reason)
      (test.assert-true
        (and
          (string.contains (& reason) "error[E0730]")
          (string.contains (& reason) "input.s")
          (string.contains (& reason) "frobnicate"))
        reason)]
    [(Ok _) (test.assert-true false "encoder accepted an invalid instruction")])
  (match (build_run.source-tool-assemble-archive-member-text
    target
    "bad/name"
    "input.s"
    ".text\nret\n")
    [(Err reason)
      (test.assert-string-eq
        (& reason)
        "invalid archive member name or object size: bad/name"
        "archive validation should preserve its own error")]
    [(Ok _) (test.assert-true false "archive accepted an invalid member name")]))

(test
  archive-member-encoder-and-validation-errors
  (assert-archive-member-errors (Linux))
  (assert-archive-member-errors (Windows)))

(define (source-tool-cleanup-test-ok
  [result : io.ResultIoUnit]
  [what : (& str)]) : unit
  (match result
    [(OkIoUnit) unit]
    [(ErrIoUnit error)
      (test.assert-true
        false
        (str_cat.str-cat (string.copy what) ": " (io.error-message error)))]))

(define (source-tool-cleanup-test-run
  [root : (& str)]
  [asm : (& str)]
  [obj : (& str)]
  [bin : (& str)]) : build_run.SourceToolCommandStatus
  (build_run.source-tool-clean-temp-files
    (build_run.SourceToolTempFiles
      (string.copy root)
      (string.copy asm)
      (string.copy obj)
      (string.copy bin))
    true))

;; A non-empty directory at the assembly path makes the first removal fail.
;; Cleanup still removes the later files and returns that first failure. After
;; success the failure fails the command; after a failure the status stands.
(test
  source-tool-temp-cleanup-keeps-first-error
  (let
    [root : String
      (match (fs.try-create-temp-dir "typelisp source tool cleanup")
        [(OkIoString path) path]
        [(ErrIoString error) (io.panic (io.error-message error))])]
    [asm : String (fs.path-join (& root) "program.s")]
    [inner : String (fs.path-join (& asm) "inner")]
    [obj : String (fs.path-join (& root) "program.o")]
    [bin : String (fs.path-join (& root) "program")]
    (source-tool-cleanup-test-ok (fs.try-mkdir (& asm)) "mkdir assembly path")
    (source-tool-cleanup-test-ok
      (io.try-write-file (& inner) (byte_buf.str-as-bytes "x"))
      "write blocker")
    (source-tool-cleanup-test-ok
      (io.try-write-file (& obj) (byte_buf.str-as-bytes "x"))
      "write object")
    (source-tool-cleanup-test-ok
      (io.try-write-file (& bin) (byte_buf.str-as-bytes "x"))
      "write binary")
    (match (source-tool-cleanup-test-run (& root) (& asm) (& obj) (& bin))
      [(Ok) (test.assert-true false "cleanup ignored a failed removal")]
      [(Err message)
        (test.assert-true (string.contains (& message) (& asm)) message)])
    (test.assert-true
      (not (io.file-exists? (string.copy (& obj))))
      "cleanup stopped before removing the object")
    (test.assert-true
      (not (io.file-exists? (string.copy (& bin))))
      "cleanup stopped before removing the binary")
    (test.assert-true
      (=
        (build_run.source-tool-temp-cleanup-status
          0
          (source-tool-cleanup-test-run (& root) (& asm) (& obj) (& bin)))
        1)
      "cleanup failure after success did not fail the command")
    (test.assert-true
      (=
        (build_run.source-tool-temp-cleanup-status
          3
          (source-tool-cleanup-test-run (& root) (& asm) (& obj) (& bin)))
        3)
      "cleanup failure replaced the primary status")
    (source-tool-cleanup-test-ok
      (fs.try-remove-file-if-exists (& inner))
      "remove blocker")
    (source-tool-cleanup-test-ok
      (fs.try-remove-dir-if-exists (& asm))
      "remove assembly path")
    (source-tool-cleanup-test-ok
      (fs.try-remove-dir-if-exists (& root))
      "remove root")))

(define (build-run-test-policy [flag : (& str)]) : pkg_policy.PackagePolicy
  (let
    [policy : pkg_policy.PackagePolicy (pkg_policy.package-policy-default)]
    [_applied : String
      (if (string.eq flag "")
        ""
        (pkg_policy.package-policy-option! (&mut policy) flag))]
    policy))

(test
  build-run-deps-worker-needed-by-policy
  (let
    [default : pkg_policy.PackagePolicy (build-run-test-policy "")]
    [locked : pkg_policy.PackagePolicy (build-run-test-policy "--locked")]
    [frozen : pkg_policy.PackagePolicy (build-run-test-policy "--frozen")]
    [update : pkg_policy.PackagePolicy (build-run-test-policy "--update-lock")]
    (unless
      (and
        (build_run.source-tool-deps-worker-needed?
          1
          false
          (& default)
          true
          true)
        (not
          (build_run.source-tool-deps-worker-needed?
            1
            true
            (& default)
            true
            true))
        (not
          (build_run.source-tool-deps-worker-needed?
            0
            false
            (& default)
            true
            true))
        ;; A local-only package without a lock starts no worker, even frozen.
        (not
          (build_run.source-tool-deps-worker-needed?
            0
            false
            (& frozen)
            false
            false))
        (not
          (build_run.source-tool-deps-worker-needed?
            0
            false
            (& locked)
            false
            false))
        (build_run.source-tool-deps-worker-needed?
          0
          false
          (& locked)
          true
          false)
        (build_run.source-tool-deps-worker-needed?
          0
          false
          (& frozen)
          false
          true)
        (build_run.source-tool-deps-worker-needed? 0 true (& update) true false))
      (io.panic "dependency worker policy table changed"))))