;; compiler_runtime_bindings_tests.tl - The runtime binding table against its
;; producers and native Win64 relocations.
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.test)
(import compiler_runtime_bindings as bindings)
(import compiler_backend_source_tests as source_tests)
(import compiler_backend_final_tests as final_tests)
(import compiler_backend_runtime_common as runtime_common)
(import compiler_backend_runtime_linux as runtime_linux)
(import compiler_backend_runtime_windows as runtime_windows)

;; --- table schema validation (test-only; table lives in compiler_runtime_bindings) ---
(define (runtime-binding-compiler-owned? [name : (& name str)]) : bool
  (or
    (and
      (>= (string.string-length name) 3)
      (string.eq (string.substring name 0 3) "tl_"))
    (and
      (>= (string.string-length name) 4)
      (string.eq (string.substring name 0 4) "_tl_"))))

(define (runtime-binding-row-error
  [text : (& text str)]
  [start : i64]
  [end : i64]) : String
  (let
    [fields : i64 1]
    [target : String (bindings.compiler-runtime-binding-field text start end 0)]
    [name : String (bindings.compiler-runtime-binding-field text start end 1)]
    [kind : String (bindings.compiler-runtime-binding-field text start end 2)]
    [provider : String
      (bindings.compiler-runtime-binding-field text start end 3)]
    [feature : String
      (bindings.compiler-runtime-binding-field text start end 4)]
    [plen : i64 (string.string-length (& provider))]
    (for [index (iterator.range start end)]
      (when (= (string.char-at text index) '\t') (+= fields 1)))
    (cond
      [(!= fields 5) "expected 5 tab-separated fields"]
      [(not
          (or
            (string.eq (& target) "windows-x86_64")
            (string.eq (& target) "linux-x86_64")))
        "unknown target"]
      [(= (string.string-length (& name)) 0) "empty name"]
      [(runtime-binding-compiler-owned? (& name))
        (str_cat.str-cat "compiler-owned runtime name " name)]
      [(not (or (string.eq kind "function") (string.eq kind "data")))
        "unknown kind"]
      [(not
          (if (string.eq (& target) "windows-x86_64")
            (and
              (> plen 4)
              (string.eq (string.substring (& provider) (- plen 4) 4) ".lib"))
            (string.eq (& provider) "-")))
        "unknown provider"]
      [(not
          (or
            (string.eq feature "always")
            (string.eq feature "startup-profile")
            (string.eq feature "abi-fixture")))
        "unknown feature"]
      [else ""])))

(define (runtime-bindings-error [text : (& text str)]) : String
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [row : i64 1]
    (while (< start length)
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end text start)]
        [reason : String
          (if (= end start)
            "empty row"
            (runtime-binding-row-error text start end))]
        [target : String
          (bindings.compiler-runtime-binding-field text start end 0)]
        [name : String
          (bindings.compiler-runtime-binding-field text start end 1)]
        (when
          (> (string.string-length (& reason)) 0)
          (return (str_cat.str-cat "row " (string.int->string row) ": " reason)))
        (let
          [prev : i64 0]
          (while (< prev start)
            (let
              [pend : i64
                (bindings.compiler-runtime-binding-line-end text prev)]
              (when
                (and
                  (string.eq
                    (bindings.compiler-runtime-binding-field text prev pend 0)
                    (& target))
                  (string.eq
                    (bindings.compiler-runtime-binding-field text prev pend 1)
                    (& name)))
                (return
                  (str_cat.str-cat
                    "row "
                    (string.int->string row)
                    ": duplicate binding "
                    name)))
              (set! prev (+ pend 1)))))
        (set! start (+ end 1))
        (+= row 1)))
    ""))

;; The COFF batch ABI fixture calls NtCreateFile.
(define (runtime-bindings-test-fixture-externs) : String
  "NtCreateFile\n")

;; --- a small name set: one `\n`-terminated name per entry -----------------
(define (runtime-bindings-test-set-has?
  [set : (& set str)]
  [name : (& name str)]) : bool
  (let
    [needle : String (str_cat.str-cat "\n" (string.copy name) "\n")]
    [haystack : String (str_cat.str-cat "\n" (string.copy set))]
    [n : i64 (string.string-length (& needle))]
    [limit : i64 (- (string.string-length (& haystack)) n)]
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (<= index limit))
      (when
        (string.eq (string.substring (& haystack) index n) needle)
        (set! found true))
      (+= index 1))
    found))

(define (runtime-bindings-test-set-add [set : String] [name : String]) : String
  (if (runtime-bindings-test-set-has? (& set) (& name))
    set
    (str_cat.str-cat set name "\n")))

(define (runtime-bindings-test-identifier-char? [c : char]) : bool
  (or
    (and (>= c 'a') (<= c 'z'))
    (and (>= c 'A') (<= c 'Z'))
    (and (>= c '0') (<= c '9'))
    (= c '_')
    (= c '.')
    (= c '$')))

;; The identifier at `start` of `text`.
(define (runtime-bindings-test-word [text : (& text str)] [start : i64]) : String
  (let
    [end : i64 start]
    (while (and
      (< end (string.string-length text))
      (runtime-bindings-test-identifier-char? (string.char-at text end)))
      (+= end 1))
    (string.substring text start (- end start))))

;; Names `.extern`-declared, defined as labels, and called or jumped to in
;; assembly `text`, as three sets.
(defstruct RuntimeBindingsTestScan
  (externs String)
  (labels String)
  (calls String))

(define (runtime-bindings-test-scan [text : (& text str)]) : RuntimeBindingsTestScan
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [externs : String ""]
    [labels : String ""]
    [calls : String ""]
    (while (< start length)
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end text start)]
        [first : i64 start]
        (while (and
          (< first end)
          (or
            (= (string.char-at text first) ' ')
            (= (string.char-at text first) '\t')))
          (+= first 1))
        (let
          [word : String (runtime-bindings-test-word text first)]
          [after : i64 (+ first (string.string-length (& word)))]
          (cond
            [(string.eq word ".extern")
              (set!
                externs
                (runtime-bindings-test-set-add
                  externs
                  (runtime-bindings-test-word text (+ after 1))))]
            [(or (string.eq word "call") (string.eq word "jmp"))
              (let
                [target : String (runtime-bindings-test-word text (+ after 1))]
                (when
                  (> (string.string-length (& target)) 0)
                  (set! calls (runtime-bindings-test-set-add calls target))))]
            [(and
                (> (string.string-length (& word)) 0)
                (< after end)
                (= (string.char-at text after) ':'))
              (set! labels (runtime-bindings-test-set-add labels word))]
            [else unit]))
        (set! start (+ end 1))))
    (RuntimeBindingsTestScan externs labels calls)))

(define (runtime-bindings-test-features [on : bool] [startup-profile : bool]) : runtime_common.CompilerBackendRuntimeFeatures
  (runtime_common.CompilerBackendRuntimeFeatures
    on
    on
    on
    on
    on
    on
    startup-profile
    on
    (if on
      -1
      0)))

(define (runtime-bindings-test-runtime-text
  [features : runtime_common.CompilerBackendRuntimeFeatures]) : String
  (str_cat.str-cat
    (runtime_windows.compiler-backend-runtime-functions (& features))
    (runtime_windows.compiler-backend-runtime-externs (& features))))

(define (runtime-bindings-test-linux-runtime-text
  [features : runtime_common.CompilerBackendRuntimeFeatures]) : String
  (str_cat.str-cat
    (runtime_linux.compiler-backend-runtime-functions (& features))
    (runtime_linux.compiler-backend-runtime-externs (& features))))

;; A name the compiler's own program output defines: `main`, or a TypeLisp
;; runtime label.
(define (runtime-bindings-test-program-name? [name : (& name str)]) : bool
  (or (string.eq name "main") (runtime-binding-compiler-owned? name)))

;; Every external name runtime assembly `text` uses: its `.extern` declarations
;; and the calls and jumps to names it does not define.
(define (runtime-bindings-test-text-externals [text : (& text str)]) : String
  (let
    [scan : RuntimeBindingsTestScan (runtime-bindings-test-scan text)]
    [out : String scan.externs]
    [start : i64 0]
    [calls : String scan.calls]
    (while (< start (string.string-length (& calls)))
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end (& calls) start)]
        [name : String (string.substring (& calls) start (- end start))]
        (unless
          (or
            (runtime-bindings-test-set-has? (& scan.labels) (& name))
            (runtime-bindings-test-program-name? (& name)))
          (set! out (runtime-bindings-test-set-add out name)))
        (set! start (+ end 1))))
    out))

;; Every external name the Windows runtime text uses with `features`.
(define (runtime-bindings-test-runtime-externals
  [features : runtime_common.CompilerBackendRuntimeFeatures]) : String
  (runtime-bindings-test-text-externals
    (& (runtime-bindings-test-runtime-text features))))

;; The binding table's rows for `target` with `feature` (or any feature for
;; ""), as a name set.
(define (runtime-bindings-test-rows-in
  [text : (& text str)]
  [target : String]
  [feature : String]) : String
  (let
    [start : i64 0]
    [out : String ""]
    (while (< start (string.string-length text))
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end text start)]
        (when
          (and
            (string.eq
              (bindings.compiler-runtime-binding-field text start end 0)
              target)
            (or
              (= (string.string-length (& feature)) 0)
              (string.eq
                (bindings.compiler-runtime-binding-field text start end 4)
                feature)))
          (set!
            out
            (runtime-bindings-test-set-add
              out
              (bindings.compiler-runtime-binding-field text start end 1))))
        (set! start (+ end 1))))
    out))

(define (runtime-bindings-test-rows [target : String] [feature : String]) : String
  (runtime-bindings-test-rows-in
    (& bindings.compiler-runtime-bindings-text)
    target
    feature))

;; The first name of `names` that `set` lacks, or "".
(define (runtime-bindings-test-first-missing
  [names : (& names str)]
  [set : (& set str)]) : String
  (let
    [start : i64 0]
    [missing : String ""]
    (while (and
      (< start (string.string-length names))
      (= (string.string-length (& missing)) 0))
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end names start)]
        [name : String (string.substring names start (- end start))]
        (unless
          (runtime-bindings-test-set-has? set (& name))
          (set! missing name))
        (set! start (+ end 1))))
    missing))

(define (runtime-bindings-test-union [a : (& a str)] [b : (& b str)]) : String
  (let
    [out : String (string.copy a)]
    [start : i64 0]
    (while (< start (string.string-length b))
      (let
        [end : i64 (bindings.compiler-runtime-binding-line-end b start)]
        (set!
          out
          (runtime-bindings-test-set-add
            out
            (string.substring b start (- end start))))
        (set! start (+ end 1))))
    out))

(define (runtime-bindings-test-error [text : (& text str)]) : String
  (runtime-bindings-error text))

(test
  runtime-bindings-table-valid
  (test.assert-true
    (string.eq
      (runtime-bindings-error (& bindings.compiler-runtime-bindings-text))
      "")
    "the shipped binding table validates"))

(test
  runtime-bindings-reject-malformed-rows
  (let
    [row : String
      "windows-x86_64\tGetStdHandle\tfunction\tkernel32.lib\talways"]
    (test.assert-true
      (string.eq (runtime-bindings-test-error (& row)) "")
      "one valid row")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error "linux-x86_64\tfoo\tdata\t-\talways\n")
        "")
      "a Linux row names no provider")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tfunction\tkernel32.lib")
        "row 1: expected 5 tab-separated fields")
      "four fields")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tfunction\tkernel32.lib\talways\textra")
        "row 1: expected 5 tab-separated fields")
      "six fields")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "macos-arm64\tGetStdHandle\tfunction\tkernel32.lib\talways")
        "row 1: unknown target")
      "unknown target")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\t\tfunction\tkernel32.lib\talways")
        "row 1: empty name")
      "empty name")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tvariable\tkernel32.lib\talways")
        "row 1: unknown kind")
      "unknown kind")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tfunction\tkernel32.dll\talways")
        "row 1: unknown provider")
      "a Windows provider is an import library")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tfunction\t.lib\talways")
        "row 1: unknown provider")
      "an import library has a name")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error "linux-x86_64\tfoo\tdata\tlibc.so\talways")
        "row 1: unknown provider")
      "a Linux row names no provider")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          "windows-x86_64\tGetStdHandle\tfunction\tkernel32.lib\tsometimes")
        "row 1: unknown feature")
      "unknown feature")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          (&
            (str_cat.str-cat
              (string.copy (& row))
              "\nwindows-x86_64\tGetLastError\tfunction\tkernel32.lib\talways\n"
              (string.copy (& row))
              "\n")))
        "row 3: duplicate binding GetStdHandle")
      "a name bound twice on one target")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          (&
            (str_cat.str-cat
              (string.copy (& row))
              "\nlinux-x86_64\tGetStdHandle\tfunction\t-\talways\n")))
        "")
      "the same name on another target is a separate binding")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-error
          (&
            (str_cat.str-cat (string.copy (& row)) "\n\n" (string.copy (& row)))))
        "row 2: empty row")
      "an empty row")))

;; Every name the runtime text or an ABI fixture uses has a
;; row, and every row has such a producer: a new `.extern`, call or startup
;; import fails here until it is declared, and so does a row nothing uses.
(test
  runtime-bindings-producers-match-table
  (let
    [plain : String
      (runtime-bindings-test-runtime-externals
        (runtime-bindings-test-features false false))]
    [all : String
      (runtime-bindings-test-runtime-externals
        (runtime-bindings-test-features true true))]
    [fixtures : String (runtime-bindings-test-fixture-externs)]
    [produced : String (runtime-bindings-test-union (& all) (& fixtures))]
    [rows : String (runtime-bindings-test-rows "windows-x86_64" "")]
    [unbound : String
      (runtime-bindings-test-first-missing (& produced) (& rows))]
    [orphan : String
      (runtime-bindings-test-first-missing (& rows) (& produced))]
    (test.assert-true
      (string.eq unbound "")
      (str_cat.str-cat "an external name without a binding row: " unbound))
    (test.assert-true
      (string.eq orphan "")
      (str_cat.str-cat "a binding row no producer uses: " orphan))
    (test.assert-true
      (runtime-bindings-test-set-has? (& all) "GetCommandLineA")
      "the runtime text calls GetCommandLineA without declaring it")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-first-missing
          (& (runtime-bindings-test-rows "windows-x86_64" "always"))
          (& plain))
        "")
      "an `always` row is used without optional runtime features")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-first-missing
          (& (runtime-bindings-test-rows "windows-x86_64" "startup-profile"))
          (& plain))
        "QueryPerformanceCounter")
      "a `startup-profile` row is only used with that feature")
    (test.assert-true
      (string.eq
        (runtime-bindings-test-first-missing
          (& (runtime-bindings-test-rows "windows-x86_64" "abi-fixture"))
          (& all))
        "NtCreateFile")
      "an `abi-fixture` row is used by no runtime or startup text")
    (test.assert-true
      (string.eq (runtime-bindings-test-rows "linux-x86_64" "") "")
      "Linux has no rows")
    (let
      [linux-text : String
        (runtime-bindings-test-linux-runtime-text
          (runtime-bindings-test-features true true))]
      [linux-scan : RuntimeBindingsTestScan
        (runtime-bindings-test-scan (& linux-text))]
      (test.assert-true
        (> (string.string-length (& linux-scan.calls)) 0)
        "the scan sees the Linux runtime's calls")
      (test.assert-true
        (string.eq (runtime-bindings-test-text-externals (& linux-text)) "")
        "the Linux runtime text uses no external name"))))

(test
  runtime-bindings-providers-feed-link-libs
  (let
    [windows : (__tl_dyn-array String)
      (bindings.compiler-runtime-binding-providers "windows-x86_64")]
    [linux : (__tl_dyn-array String)
      (bindings.compiler-runtime-binding-providers "linux-x86_64")]
    (test.assert-true (= (array-length windows) 2) "two Windows providers")
    (test.assert-true
      (string.eq (array-ref windows 0) "kernel32.lib")
      "kernel32.lib first")
    (test.assert-true
      (string.eq (array-ref windows 1) "ntdll.lib")
      "then ntdll.lib")
    (test.assert-true (= (array-length linux) 0) "no Linux providers")))

;; Every distinct provider reaches the link, however many a table names.
(test
  runtime-bindings-providers-not-capped
  (let
    [text : String
      "windows-x86_64\tA1\tfunction\ta1.lib\talways
windows-x86_64\tA2\tfunction\ta2.lib\talways
windows-x86_64\tA3\tfunction\ta3.lib\talways
windows-x86_64\tA4\tfunction\ta4.lib\talways
windows-x86_64\tA5\tfunction\ta5.lib\talways
windows-x86_64\tA6\tfunction\ta6.lib\talways
windows-x86_64\tA7\tfunction\ta7.lib\talways
windows-x86_64\tA8\tfunction\ta8.lib\talways
windows-x86_64\tA9\tfunction\ta9.lib\talways
windows-x86_64\tB9\tfunction\ta9.lib\talways"]
    [providers : (__tl_dyn-array String)
      (bindings.compiler-runtime-binding-providers-in (& text) "windows-x86_64")]
    (test.assert-true (= (array-length providers) 9) "nine distinct providers")
    (test.assert-true
      (string.eq (array-ref providers 8) "a9.lib")
      "the ninth provider is kept")))

(test
  runtime-bindings-final-coff-externals
  ;; The assembler records referenced symbols. Import libraries and additional
  ;; linker inputs decide resolution. An unused declaration leaves no entry.
  (let
    [source
      "(extern (get-std-handle [kind : i64]) : u64 (:symbol \"GetStdHandle\"))
(extern (get-last-error) : i32 (:symbol \"GetLastError\"))
(extern (custom) : i64 (:symbol \"custom_fixture_symbol\"))
(extern (unused) : i64 (:symbol \"unused_fixture_symbol\"))
(define (main) : i64
  (+ (cast (get-std-handle -11) : i64) (cast (get-last-error) : i64) (custom)))"]
    (match (source_tests.assemble-source-for-target source (Windows))
      [(Err _) (io.panic "the Windows external fixture did not assemble")]
      [(Ok obj)
        (test.assert-true
          (final_tests.coff-text-relocation-to? (& obj) "GetStdHandle")
          "kernel32 import has a COFF REL32 relocation")
        (test.assert-true
          (final_tests.coff-text-relocation-to? (& obj) "GetLastError")
          "a runtime-only import supports ordinary relocation")
        (test.assert-true
          (final_tests.coff-text-relocation-to? (& obj) "custom_fixture_symbol")
          "explicit linker inputs can resolve application symbols")
        (test.assert-false
          (string.contains (& obj) "unused_fixture_symbol")
          "an unused declaration does not become a COFF symbol")])))

(test
  runtime-bindings-runtime-definition-is-not-a-binding
  (let
    [names
      (array
        "tl_alloc"
        "tl_tlci_call_image_entry"
        "_tl_stdlib_runtime_os_write")]
    (for [name (& names)]
      (test.assert-true
        (string.eq
          (runtime-bindings-test-error
            (str_cat.str-cat
              "windows-x86_64\t"
              (string.copy name)
              "\tfunction\tkernel32.lib\talways"))
          (str_cat.str-cat
            "row 1: compiler-owned runtime name "
            (string.copy name)))
        "compiler-owned definitions cannot be runtime bindings")))
  (test.assert-true
    (string.eq
      (runtime-bindings-test-error
        "windows-x86_64\ttl\tfunction\tkernel32.lib\talways")
      "")
    "a name shorter than the prefix is not compiler-owned"))