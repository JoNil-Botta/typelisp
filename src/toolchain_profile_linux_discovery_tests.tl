(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_parse as parse)
(import toolchain_profile_linux_discovery_types as d)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define object : String
  "/s/typelisp-probe.o")
(define output : String
  "/s/typelisp-probe.out")
(define scratch : String
  "/s")

;; GCC 16 quotes only some operands and wraps the link in collect2.
(define (gcc16-transcript) : String
  (str_cat.str-cat
    "Using built-in specs.\n"
    "COLLECT_GCC=/usr/bin/gcc\n"
    "Target: x86_64-pc-linux-gnu\n"
    "COLLECT_GCC_OPTIONS='-fno-use-linker-plugin' '-o' '/s/typelisp-probe.out'\n"
    " /usr/lib/gcc/x86_64-pc-linux-gnu/16/collect2 --build-id \"--hash-style=gnu\" -m elf_x86_64"
    " -dynamic-linker /lib64/ld-linux-x86-64.so.2 -pie -o /s/typelisp-probe.out"
    " /usr/lib/Scrt1.o -L/usr/lib /s/typelisp-probe.o -lc /usr/lib/crtn.o\n"
    "COLLECT_GCC_OPTIONS='-fno-use-linker-plugin'\n"))

;; GCC 13 quotes every operand; without -fno-use-linker-plugin it emits
;; plugin and randomized resolution rows.
(define (gcc13-plugin-transcript) : String
  (str_cat.str-cat
    " \"/usr/lib/gcc/x86_64-linux-gnu/13/collect2\" \"-plugin\""
    " \"/usr/libexec/gcc/x86_64-linux-gnu/13/liblto_plugin.so\""
    " \"-plugin-opt=-fresolution=/tmp/ccQ1x2y3.res\" \"-o\" \"/s/typelisp-probe.out\""
    " \"/s/typelisp-probe.o\"\n"))

(define (clang-transcript [linker : (& str)]) : String
  (str_cat.str-cat
    "clang version 18.1.3\n"
    "Target: x86_64-pc-linux-gnu\n"
    " \""
    linker
    "\" \"-pie\" \"-dynamic-linker\" \"/lib64/ld-linux-x86-64.so.2\" \"-o\" \"/s/typelisp-probe.out\""
    " \"/usr/lib/x86_64-linux-gnu/Scrt1.o\" \"/s/typelisp-probe.o\" \"-lc\"\n"))

;; GCC 16's reported program directories (`-print-search-dirs`).
(define (gcc16-programs) : svec.Vec
  (let
    [dirs : svec.Vec (svec.new)]
    (svec.push-ref! (&mut dirs) "/usr/lib/gcc/x86_64-pc-linux-gnu/16/")
    (svec.push-ref! (&mut dirs) "/usr/lib/gcc/x86_64-pc-linux-gnu/")
    dirs))

(define (tokens-of [text : (& str)]) : svec.Vec
  (match (parse.single-command text)
    [(TokensOk tokens) tokens]
    [(TokensErr _) (svec.new)]))

(define (command-ok? [text : (& str)]) : bool
  (match (parse.single-command text)
    [(TokensOk _) true]
    [(TokensErr _) false]))

(define (link-error [command : (& str)]) : String
  (let
    [tokens : svec.Vec
      (tokens-of (& (str_cat.str-cat " /usr/bin/ld " command "\n")))]
    (match (parse.link-args (& tokens) (& object) (& output) (& scratch))
      [(LinkArgsOk _) ""]
      [(LinkArgsErr reason) reason])))

(define (link-ok? [command : (& str)]) : bool
  (= (string.string-length (& (link-error command))) 0))

(define (token-error [row : (& str)]) : String
  (match (parse.tokenize row)
    [(TokensOk _) ""]
    [(TokensErr reason) reason]))

(define (byte-text [values : (& (Slice i64))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range 0 (length values))]
      (set! buf (byte_buf.push buf (cast (array-ref values i) : u8))))
    (byte_buf.to-string buf)))

(test
  toolchain-discovery-gcc-collect2-plan-has-typed-roles
  (let
    [tokens : svec.Vec (tokens-of (& (gcc16-transcript)))]
    (test.assert-true (= (svec.len (& tokens)) 15) "GCC 16 command tokens")
    (test.assert-true
      (string.eq (& (svec.get (& tokens) 2 "")) "--hash-style=gnu")
      "quoted operand is unquoted")
    (test.assert-true
      (=
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectGcc))
              (& (svec.get (& tokens) 0 ""))
              "/usr/bin/ld"
              (& (gcc16-programs)))))
        0)
      "collect2 is admitted for GCC")
    (test.assert-true
      (string.eq
        (&
          (parse.wrapper-error
            (& (d.DialectGcc))
            (& (svec.get (& tokens) 0 ""))
            "/usr/bin/ld"
            (& (svec.new))))
        "collect2 is outside the driver program directories")
      "collect2 must live in a driver program directory")
    (test.assert-true
      (string.eq
        (& (parse.dynamic-loader (& tokens)))
        "/lib64/ld-linux-x86-64.so.2")
      "loader")
    (match (parse.link-args (& tokens) (& object) (& output) (& scratch))
      [(LinkArgsErr _) (test.assert-true false "GCC plan translates")]
      [(LinkArgsOk rows)
        (test.assert-true (= (array-length rows) 14) "14 ordered rows")
        (test.assert-true
          (match (& (array-ref rows 8))
            [(LinkCallerOutput) true]
            [_ false])
          "output role follows -o")
        (test.assert-true
          (match (& (array-ref rows 11))
            [(LinkCallerObjects) true]
            [_ false])
          "objects role keeps its position")])))

(test
  toolchain-discovery-gcc-plugin-rows-are-unsupported
  (let
    [tokens : svec.Vec (tokens-of (& (gcc13-plugin-transcript)))]
    (test.assert-true (> (svec.len (& tokens)) 0) "GCC 13 quoting tokenizes")
    (test.assert-true
      (match (parse.link-args (& tokens) (& object) (& output) (& scratch))
        [(LinkArgsOk _) false]
        [(LinkArgsErr _) true])
      "plugin rows fail closed")))

(test
  toolchain-discovery-clang-names-the-resolved-linker
  (let
    [tokens : svec.Vec (tokens-of (& (clang-transcript "/usr/bin/ld")))]
    (test.assert-true
      (=
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectClang))
              (& (svec.get (& tokens) 0 ""))
              "/usr/bin/ld"
              (& (svec.new)))))
        0)
      "Clang names the resolved linker")
    (test.assert-true
      (>
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectClang))
              (& (svec.get (& tokens) 0 ""))
              "/usr/bin/ld.lld"
              (& (svec.new)))))
        0)
      "a different linker is unsupported")
    (test.assert-true
      (>
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectGcc))
              (& (svec.get (& tokens) 0 ""))
              "/usr/bin/ld"
              (& (gcc16-programs)))))
        0)
      "GCC must emit collect2")
    (test.assert-true
      (>
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectGcc))
              "collect2"
              "/usr/bin/ld"
              (& (gcc16-programs)))))
        0)
      "a relative program is unsupported")
    (test.assert-true
      (>
        (string.string-length
          (&
            (parse.wrapper-error
              (& (d.DialectGcc))
              "/usr/lib/gcc/x86_64-linux-gnu/13/collect2"
              ""
              (& (gcc16-programs)))))
        0)
      "an unresolved linker is unsupported")
    (test.assert-true
      (match (parse.link-args (& tokens) (& object) (& output) (& scratch))
        [(LinkArgsOk _) true]
        [(LinkArgsErr _) false])
      "Clang plan translates")))

(test
  toolchain-discovery-requires-exactly-one-command
  (test.assert-true
    (not
      (command-ok?
        (&
          (str_cat.str-cat
            " /usr/lib/gcc/x86_64-linux-gnu/13/cc1 -quiet x.c\n"
            (gcc16-transcript)))))
    "an extra compiler command is rejected")
  (test.assert-true
    (not (command-ok? "Target: x86_64-pc-linux-gnu\n"))
    "no command")
  (test.assert-true
    (command-ok? (& (gcc16-transcript)))
    "banners are not commands"))

(test
  toolchain-discovery-link-rows-fail-closed
  (test.assert-true
    (link-ok? "-o /s/typelisp-probe.out /s/typelisp-probe.o -lc")
    "baseline")
  (test.assert-true
    (not
      (link-ok? "-o /s/typelisp-probe.out /s/typelisp-probe.o /tmp/ccAbC123.o"))
    "randomized temporary object")
  (test.assert-true
    (not
      (link-ok? "-o /s/typelisp-probe.out /s/typelisp-probe.o /s/ccAbC123.res"))
    "other probe-owned path")
  (test.assert-true
    (not
      (link-ok? "-o /s/typelisp-probe.out /s/typelisp-probe.o @/etc/args.rsp"))
    "response file")
  (test.assert-true
    (not (link-ok? "-o /s/typelisp-probe.out crt1.o /s/typelisp-probe.o"))
    "unresolved startup object")
  (test.assert-true
    (not (link-ok? "-o /s/typelisp-probe.out lib/x.o /s/typelisp-probe.o"))
    "relative path")
  (test.assert-true
    (not (link-ok? "-o /s/typelisp-probe.out -lc"))
    "no probe object")
  (test.assert-true
    (not
      (link-ok?
        "-o /s/typelisp-probe.out /s/typelisp-probe.o /s/typelisp-probe.o"))
    "duplicate probe object")
  (test.assert-true
    (not (link-ok? "-o /x/a.out /s/typelisp-probe.o"))
    "foreign output")
  (test.assert-true
    (not
      (link-ok?
        "-o /s/typelisp-probe.out -o /s/typelisp-probe.out /s/typelisp-probe.o"))
    "duplicate output")
  (test.assert-true
    (not (link-ok? "-o /s/typelisp-probe.out /s/typelisp-probe.o -flto"))
    "LTO row"))

(test
  toolchain-discovery-tokenizer-never-evaluates-shell-syntax
  (test.assert-true
    (= (string.string-length (& (token-error "a \"b c\" d"))) 0)
    "quoted")
  (match (parse.tokenize "\"a\\\"b\" \"c\\\\d\"")
    [(TokensOk tokens)
      (test.assert-true
        (string.eq (& (svec.get (& tokens) 0 "")) "a\"b")
        "escaped quote")
      (test.assert-true
        (string.eq (& (svec.get (& tokens) 1 "")) "c\\d")
        "escaped backslash")]
    [(TokensErr _) (test.assert-true false "admitted escapes")])
  (test.assert-true
    (> (string.string-length (& (token-error "\"open"))) 0)
    "unterminated")
  (test.assert-true
    (> (string.string-length (& (token-error "a$(id)"))) 0)
    "bare substitution")
  (test.assert-true
    (> (string.string-length (& (token-error "\"$HOME\""))) 0)
    "quoted $")
  (test.assert-true
    (> (string.string-length (& (token-error "\"`id`\""))) 0)
    "backquote")
  (test.assert-true
    (> (string.string-length (& (token-error "'single'"))) 0)
    "single quote")
  (test.assert-true
    (> (string.string-length (& (token-error "a;b"))) 0)
    "separator")
  (test.assert-true
    (> (string.string-length (& (token-error "\"a\\nb\""))) 0)
    "other escape")
  (test.assert-true
    (> (string.string-length (& (token-error "\"a\"b"))) 0)
    "glued token"))

(test
  toolchain-discovery-transcripts-are-bounded-ascii
  (let
    [nul : (Array i64 3) (array 97 0 10)]
    [high : (Array i64 3) (array 97 200 10)]
    (test.assert-true
      (>
        (string.string-length
          (& (parse.transcript-error (& (byte-text (& nul))))))
        0)
      "NUL")
    (test.assert-true
      (>
        (string.string-length
          (& (parse.transcript-error (& (byte-text (& high))))))
        0)
      "non-ASCII")
    (test.assert-true
      (= (string.string-length (& (parse.transcript-error "ok\n"))) 0)
      "ASCII"))
  (test.assert-true
    (match (parse.single-line "x86_64-pc-linux-gnu\n")
      [(TextOk text) (string.eq (& text) "x86_64-pc-linux-gnu")]
      [(TextErr _) false])
    "one line")
  (test.assert-true
    (match (parse.single-line "a\nb\n")
      [(TextOk _) false]
      [(TextErr _) true])
    "two lines")
  (test.assert-true
    (match (parse.single-line "")
      [(TextOk _) false]
      [(TextErr _) true])
    "empty")
  (test.assert-true
    (match (parse.optional-line "")
      [(TextOk text) (= (string.string-length (& text)) 0)]
      [(TextErr _) false])
    "optional empty"))

(test
  toolchain-discovery-search-dirs
  (let
    [text : String
      "install: /usr/lib/gcc/x/16/\nprograms: =/usr/lib/gcc/x/16/:/usr/bin\nlibraries: =/usr/lib:/lib\n"]
    (match (parse.search-dirs (& text) "programs")
      [(TokensOk dirs)
        (test.assert-true (= (svec.len (& dirs)) 2) "two program dirs")
        (test.assert-true
          (string.eq (& (svec.get (& dirs) 1 "")) "/usr/bin")
          "order")]
      [(TokensErr _) (test.assert-true false "programs")])
    (match (parse.search-dirs (& text) "libraries")
      [(TokensOk dirs)
        (test.assert-true (= (svec.len (& dirs)) 2) "two library dirs")]
      [(TokensErr _) (test.assert-true false "libraries")]))
  (test.assert-true
    (match (parse.search-dirs "programs: =relative/bin\n" "programs")
      [(TokensOk _) false]
      [(TokensErr _) true])
    "relative program dir")
  (test.assert-true
    (match (parse.search-dirs "programs: =/a\nprograms: =/b\n" "programs")
      [(TokensOk _) false]
      [(TokensErr _) true])
    "repeated row"))

(define (family [runtime : d.LinuxRuntimeFamily]) : String
  (match runtime
    [(RuntimeGlibc) "glibc"]
    [(RuntimeMusl) "musl"]
    [(RuntimeUnknown _) "unknown"]))

(test
  toolchain-discovery-runtime-needs-consistent-evidence
  (test.assert-true
    (string.eq
      (&
        (family
          (parse.classify-runtime
            "x86_64-linux-gnu"
            "/lib64/ld-linux-x86-64.so.2"
            "/usr/lib/x86_64-linux-gnu/libc_nonshared.a")))
      "glibc")
    "glibc")
  (test.assert-true
    (string.eq
      (&
        (family
          (parse.classify-runtime
            "x86_64-linux-musl"
            "/lib/ld-musl-x86_64.so.1"
            "libc_nonshared.a")))
      "musl")
    "musl")
  (test.assert-true
    (string.eq
      (&
        (family
          (parse.classify-runtime
            "x86_64-linux-musl"
            "/lib64/ld-linux-x86-64.so.2"
            "libc_nonshared.a")))
      "unknown")
    "mixed loader")
  (test.assert-true
    (string.eq
      (&
        (family
          (parse.classify-runtime
            "x86_64-linux-gnu"
            "/lib64/ld-linux-x86-64.so.2"
            "libc_nonshared.a")))
      "unknown")
    "glibc triple without glibc runtime files")
  (test.assert-true
    (string.eq
      (&
        (family
          (parse.classify-runtime
            "x86_64-linux-gnu"
            ""
            "/usr/lib/libc_nonshared.a")))
      "unknown")
    "no loader"))

(test
  toolchain-discovery-tool-resolution-never-searches-path
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    [none : svec.Vec (svec.new)]
    (test.assert-true
      (match (discovery.resolve-tool
        "bin/ld"
        "/nonexistent-driver-dir"
        (& none)
        (& limits))
        [(ToolPinned _) false]
        [(ToolNotPinned _) true])
      "relative tool path")
    (test.assert-true
      (match (discovery.resolve-tool
        "typelisp-no-such-tool"
        "/nonexistent-driver-dir"
        (& none)
        (& limits))
        [(ToolPinned _) false]
        [(ToolNotPinned _) true])
      "a bare name outside the driver directories is unsupported")))

(test
  toolchain-discovery-probe-object-is-elf64-relocatable
  (let
    [bytes : String (discovery.probe-object-bytes)]
    (test.assert-true (= (string.string-length (& bytes)) 64) "64-byte header")
    (test.assert-true
      (= (cast (string.string-ref (& bytes) 16) : i64) 1)
      "ET_REL")
    (test.assert-true
      (= (cast (string.string-ref (& bytes) 18) : i64) 62)
      "EM_X86_64")))

(test
  toolchain-discovery-render-is-canonical
  (let
    [args : (__tl_dyn-array d.LinkArg) (__tl_make-array d.LinkArg 3)]
    (set! (array-ref args 0) (d.LinkLiteral "-L/q\"x"))
    (set! (array-ref args 1) (d.LinkCallerObjects))
    (set! (array-ref args 2) (d.LinkCallerOutput))
    (let
      [plans : (__tl_dyn-array d.DiscoveredLinkPlan)
        (__tl_make-array d.DiscoveredLinkPlan 2)]
      (set! (array-ref plans 0) (d.DiscoveredLinkPlan (d.ModePie) true "" args))
      (set!
        (array-ref plans 1)
        (d.DiscoveredLinkPlan
          (d.ModeShared)
          false
          "why"
          (__tl_make-array d.LinkArg 0)))
      (let
        [request : d.LinuxDiscoveredImportRequest
          (d.LinuxDiscoveredImportRequest
            d.discovered-request-schema
            (d.DialectGcc)
            (d.DiscoveredFile "/usr/bin/gcc" 7 "ab")
            "x86_64-linux-gnu"
            "13.2.0"
            ""
            (d.RuntimeGlibc)
            "/lib64/ld-linux-x86-64.so.2"
            (__tl_make-array String 0)
            (__tl_make-array String 0)
            (d.ToolUnsupported "none")
            (d.ToolResolved (d.DiscoveredFile "/usr/bin/ld" 9 "cd"))
            (d.ToolUnsupported "none")
            plans
            (d.DiscoveryMetrics 1 2 3))]
        (test.assert-true
          (string.eq
            (& (discovery.render (& request)))
            (&
              (str_cat.str-cat
                "schema 1\nprobe-matrix 1\ndialect gcc\n"
                "driver \"/usr/bin/gcc\" size 7 sha256 ab\n"
                "target \"x86_64-linux-gnu\"\nversion \"13.2.0\"\nsysroot \"\"\n"
                "runtime glibc\nloader \"/lib64/ld-linux-x86-64.so.2\"\n"
                "tool assembler unsupported \"none\"\n"
                "tool linker \"/usr/bin/ld\" size 9 sha256 cd\n"
                "tool archiver unsupported \"none\"\n"
                "plan pie\n  arg \"-L/q\\\"x\"\n  objects\n  output\n"
                "plan shared unsupported \"why\"\n")))
          "canonical text")))))