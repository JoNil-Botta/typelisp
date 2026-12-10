;; Discovery-to-import translation over recorded GCC 16 (collect2) and
;; Clang 23 `-###`/`-print-search-dirs` transcripts. The transcripts in
;; tests/toolchain/linux-discovery/ were captured on an x86-64 Arch host with
;; every absolute path rewritten to start at `@ROOT@` and the private probe
;; directory to `@PROBE@`. Each test replays them through the real
;; discovery parsers against a fake host tree (ELF/archive stubs, GNU ld
;; scripts and Arch's merged-usr symlinks) built under the working directory,
;; so no compiler, linker or libc installation is consulted.
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_parse as parse)
(import toolchain_profile_linux_discovery_import as discovery_import)
(import toolchain_profile_linux_import_types as t)
(import native_link_manifest_types as n)
(import external_link_plan as external_plan)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(include-str gcc16-relocatable "../../tests/toolchain/linux-discovery/gcc16-relocatable.transcript")
(include-str gcc16-non-pie "../../tests/toolchain/linux-discovery/gcc16-non-pie.transcript")
(include-str gcc16-pie "../../tests/toolchain/linux-discovery/gcc16-pie.transcript")
(include-str gcc16-static "../../tests/toolchain/linux-discovery/gcc16-static.transcript")
(include-str gcc16-static-pie "../../tests/toolchain/linux-discovery/gcc16-static-pie.transcript")
(include-str gcc16-shared "../../tests/toolchain/linux-discovery/gcc16-shared.transcript")
(include-str gcc16-search-dirs "../../tests/toolchain/linux-discovery/gcc16-search-dirs.transcript")
(include-str clang23-relocatable "../../tests/toolchain/linux-discovery/clang23-relocatable.transcript")
(include-str clang23-non-pie "../../tests/toolchain/linux-discovery/clang23-non-pie.transcript")
(include-str clang23-pie "../../tests/toolchain/linux-discovery/clang23-pie.transcript")
(include-str clang23-static "../../tests/toolchain/linux-discovery/clang23-static.transcript")
(include-str clang23-static-pie "../../tests/toolchain/linux-discovery/clang23-static-pie.transcript")
(include-str clang23-shared "../../tests/toolchain/linux-discovery/clang23-shared.transcript")
(include-str clang23-search-dirs "../../tests/toolchain/linux-discovery/clang23-search-dirs.transcript")
(include-str ubuntu24-gcc13-relocatable "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-relocatable.transcript")
(include-str ubuntu24-gcc13-non-pie "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-non-pie.transcript")
(include-str ubuntu24-gcc13-pie "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-pie.transcript")
(include-str ubuntu24-gcc13-static "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-static.transcript")
(include-str ubuntu24-gcc13-static-pie "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-static-pie.transcript")
(include-str ubuntu24-gcc13-shared "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-shared.transcript")
(include-str ubuntu24-gcc13-search-dirs "../../tests/toolchain/linux-discovery/ubuntu24-gcc13-search-dirs.transcript")

;; ---- fake host tree ---------------------------------------------------------
;; Every occurrence of `old`; `new` never contains it here.
(define (replace-all [text : String] [old : String] [new : String]) : String
  (let
    [out : String text]
    (while (string.contains (& out) (& old))
      (set!
        out
        (string.replace out (string.copy (& old)) (string.copy (& new)))))
    out))

(define gcc-dir : String
  "/usr/lib/gcc/x86_64-pc-linux-gnu/16")

(define (run-tool! [tool : (& str)] [a : (& str)] [b : (& str)] [c : (& str)]) : unit
  (match (process.output
    (process.command
      (string.copy tool)
      (process.args-cons
        (string.copy a)
        (process.args-cons
          (string.copy b)
          (process.args-cons (string.copy c) (process.args-empty))))))
    [(OkProcessOutput output)
      (test.assert-true (= output.status 0) (string.copy tool))]
    [(ErrProcessOutput _) (io.panic tool)]))

(define (write-bytes [path : (& str)] [magic : (& str)] [tag : (& str)]) : unit
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    (if (string.eq magic "elf")
      ;; ELF64 little-endian identification, then e_type: ET_REL for `.o`,
      ;; ET_DYN for a shared object, ET_EXEC otherwise.
      (let
        [leaf : String (fs.basename tag)]
        [ident : (Array i64 6) (array 127 69 76 70 2 1)]
        [e-type : i64
          (cond
            [(and
                (>= (string.string-length (& leaf)) 2)
                (string.eq
                  (&
                    (string.substring
                      (& leaf)
                      (- (string.string-length (& leaf)) 2)
                      2))
                  ".o"))
              1]
            [(string.contains (& leaf) ".so") 3]
            [else 2])]
        (for [i (iterator.range 0 18)]
          (set!
            buf
            (byte_buf.push
              buf
              (cast
                (cond [(< i 6) (array-ref ident i)] [(= i 16) e-type] [else 0])
                : u8)))))
      (set! buf (byte_buf.append-string buf (string.copy magic))))
    (set! buf (byte_buf.append-string buf (string.copy tag)))
    (io.write-file path (byte_buf.as-bytes (& buf)))))

(define (put [root : (& str)] [relative : (& str)] [magic : (& str)]) : unit
  (write-bytes
    (& (str_cat.str-cat (string.copy root) (string.copy relative)))
    magic
    relative))

(define (script [root : (& str)] [relative : (& str)] [text : (& str)]) : unit
  (let
    [body : String (replace-all (string.copy text) "@ROOT@" (string.copy root))]
    (io.write-file
      (& (str_cat.str-cat (string.copy root) (string.copy relative)))
      (byte_buf.str-as-bytes (& body)))))

(define (mkdirs [root : (& str)] [relative : (& str)]) : unit
  (run-tool!
    "/bin/mkdir"
    "-p"
    "--"
    (& (str_cat.str-cat (string.copy root) (string.copy relative)))))

(define (link [root : (& str)] [target : (& str)] [relative : (& str)]) : unit
  (run-tool!
    "/bin/ln"
    "-s"
    target
    (& (str_cat.str-cat (string.copy root) (string.copy relative)))))

;; Arch's merged-usr layout: /lib, /lib64 and /usr/lib64 are symlinks.
(define (make-tree) : String
  (let
    [root : String
      (match (fs.try-create-temp-dir-in
        (& (fs.current-dir))
        "tl-discovery-import")
        [(OkIoString path) path]
        [_ (io.panic "create the fake host tree")])]
    [r (& root)]
    (mkdirs r "/usr/bin")
    (mkdirs r gcc-dir)
    (mkdirs r "/usr/lib/clang/23/lib/x86_64-pc-linux-gnu")
    (link r "usr/lib" "/lib")
    (link r "usr/lib" "/lib64")
    (link r "lib" "/usr/lib64")
    (for [i (iterator.range 0 5)]
      (let
        [tools : (Array String 5)
          (array
            "/usr/bin/gcc"
            "/usr/bin/clang-23"
            "/usr/bin/as"
            "/usr/bin/ld"
            "/usr/bin/ar")]
        (put r (& (array-ref tools i)) "elf")))
    (link r "clang-23" "/usr/bin/clang")
    (for [i (iterator.range 0 9)]
      (let
        [names : (Array String 9)
          (array
            "crt1.o"
            "Scrt1.o"
            "rcrt1.o"
            "crti.o"
            "crtn.o"
            "libc.so.6"
            "ld-linux-x86-64.so.2"
            "libgcc_s.so.1"
            "libatomic.so.1.2.0")]
        (put
          r
          (&
            (str_cat.str-cat "/usr/lib/" (string.copy (& (array-ref names i)))))
          "elf")))
    (put r "/usr/lib/libc.a" "!<arch>\n")
    (put r "/usr/lib/libc_nonshared.a" "!<arch>\n")
    (script
      r
      "/usr/lib/libc.so"
      "/* GNU ld script\n   Use the shared library.  */\nOUTPUT_FORMAT(elf64-x86-64)\nGROUP ( @ROOT@/usr/lib/libc.so.6 @ROOT@/usr/lib/libc_nonshared.a  AS_NEEDED ( @ROOT@/usr/lib/ld-linux-x86-64.so.2 ) )\n")
    (for [i (iterator.range 0 6)]
      (let
        [names : (Array String 6)
          (array
            "collect2"
            "crtbegin.o"
            "crtbeginS.o"
            "crtbeginT.o"
            "crtend.o"
            "crtendS.o")]
        (put
          r
          (&
            (str_cat.str-cat
              (string.copy gcc-dir)
              "/"
              (string.copy (& (array-ref names i)))))
          "elf")))
    (put r (& (str_cat.str-cat (string.copy gcc-dir) "/libgcc.a")) "!<arch>\n")
    (put
      r
      (& (str_cat.str-cat (string.copy gcc-dir) "/libgcc_eh.a"))
      "!<arch>\n")
    (put
      r
      (& (str_cat.str-cat (string.copy gcc-dir) "/libatomic.a"))
      "!<arch>\n")
    ;; GCC 16 reaches libatomic through symlinks of another leaf.
    (link
      r
      "../../../libatomic.so.1.2.0"
      (& (str_cat.str-cat (string.copy gcc-dir) "/libatomic.so")))
    (link
      r
      "libatomic.a"
      (& (str_cat.str-cat (string.copy gcc-dir) "/libatomic_asneeded.a")))
    (script
      r
      (& (str_cat.str-cat (string.copy gcc-dir) "/libgcc_s.so"))
      "/* GNU ld script */\nGROUP ( libgcc_s.so.1 -lgcc )\n")
    (script
      r
      (& (str_cat.str-cat (string.copy gcc-dir) "/libgcc_s_asneeded.so"))
      "INPUT ( AS_NEEDED ( -lgcc_s ) )\n")
    (script
      r
      (& (str_cat.str-cat (string.copy gcc-dir) "/libatomic_asneeded.so"))
      "INPUT ( AS_NEEDED ( -latomic ) )\n")
    root))

;; Ubuntu 24.04's multiarch merged-usr layout: /lib and /lib64 are symlinks,
;; and /usr/lib64 holds only a loader symlink into the multiarch directory.
(define (make-ubuntu-tree) : String
  (let
    [root : String
      (match (fs.try-create-temp-dir-in
        (& (fs.current-dir))
        "tl-discovery-import")
        [(OkIoString path) path]
        [_ (io.panic "create the fake host tree")])]
    [r (& root)]
    [gcc : String "/usr/lib/gcc/x86_64-linux-gnu/13"]
    [multi : String "/usr/lib/x86_64-linux-gnu"]
    (mkdirs r "/usr/bin")
    (mkdirs r "/usr/lib64")
    (mkdirs r (& gcc))
    (mkdirs r (& multi))
    (link r "usr/lib" "/lib")
    (link r "usr/lib64" "/lib64")
    (link
      r
      "../lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
      "/usr/lib64/ld-linux-x86-64.so.2")
    (for [i (iterator.range 0 4)]
      (let
        [tools : (Array String 4)
          (array "/usr/bin/gcc" "/usr/bin/as" "/usr/bin/ld" "/usr/bin/ar")]
        (put r (& (array-ref tools i)) "elf")))
    (for [i (iterator.range 0 8)]
      (let
        [names : (Array String 8)
          (array
            "crt1.o"
            "Scrt1.o"
            "rcrt1.o"
            "crti.o"
            "crtn.o"
            "libc.so.6"
            "ld-linux-x86-64.so.2"
            "libgcc_s.so.1")]
        (put
          r
          (&
            (str_cat.str-cat
              (string.copy (& multi))
              "/"
              (string.copy (& (array-ref names i)))))
          "elf")))
    (put r (& (str_cat.str-cat (string.copy (& multi)) "/libc.a")) "!<arch>\n")
    (put
      r
      (& (str_cat.str-cat (string.copy (& multi)) "/libc_nonshared.a"))
      "!<arch>\n")
    (script
      r
      (& (str_cat.str-cat (string.copy (& multi)) "/libc.so"))
      "OUTPUT_FORMAT(elf64-x86-64)\nGROUP ( @ROOT@/lib/x86_64-linux-gnu/libc.so.6 @ROOT@/usr/lib/x86_64-linux-gnu/libc_nonshared.a  AS_NEEDED ( @ROOT@/lib64/ld-linux-x86-64.so.2 ) )\n")
    (for [i (iterator.range 0 5)]
      (let
        [names : (Array String 5)
          (array
            "crtbegin.o"
            "crtbeginS.o"
            "crtbeginT.o"
            "crtend.o"
            "crtendS.o")]
        (put
          r
          (&
            (str_cat.str-cat
              (string.copy (& gcc))
              "/"
              (string.copy (& (array-ref names i)))))
          "elf")))
    (put r (& (str_cat.str-cat (string.copy (& gcc)) "/libgcc.a")) "!<arch>\n")
    (put
      r
      (& (str_cat.str-cat (string.copy (& gcc)) "/libgcc_eh.a"))
      "!<arch>\n")
    (script
      r
      (& (str_cat.str-cat (string.copy (& gcc)) "/libgcc_s.so"))
      "GROUP ( libgcc_s.so.1 -lgcc )\n")
    root))

;; The helper contract of the profile's hardening row at `feature` (v1
;; order: 3 non-executable stack, 4 RELRO), or `off` when not required.
(define (hardening-of
  [result : (& t.LinuxImportResult)]
  [mode : i64]
  [feature : i64]) : String
  (match (& (array-ref result.modes mode).status)
    [(ModeProfile profile _ _)
      (match (array-ref profile.hardening feature).requirement
        [(n.Required)
          (string.copy (& (array-ref profile.hardening feature).helper-id))]
        [_ "off"])]
    [_ "no profile"]))

(define (remove-tree [root : (& str)]) : unit
  (run-tool! "/bin/rm" "-rf" "--" root))

;; ---- replayed discovery -------------------------------------------------------
(define (probe-dir [root : (& str)]) : String
  (str_cat.str-cat (string.copy root) "/probe"))

(define (expand [text : (& str)] [root : (& str)]) : String
  (replace-all
    (replace-all (string.copy text) "@PROBE@" (probe-dir root))
    "@ROOT@"
    (string.copy root)))

;; A pinned file as the probe runner reports it: the given path with the
;; identity of the regular file `measured` names beneath the root.
(define (file-of [path : String] [measured : (& str)]) : d.DiscoveredFile
  (let
    [seen : discovery_import.Measured
      (discovery_import.measure
        (& (fs.dirname measured))
        (& (fs.basename measured))
        19)]
    (d.DiscoveredFile
      path
      (cast seen.size : i64)
      (discovery_import.hex (& seen.content.sha256)))))

(define (plan-of [mode : d.LinuxOutputMode] [text : (& str)] [root : (& str)]) : d.DiscoveredLinkPlan
  (let
    [probe : String (probe-dir root)]
    (match (parse.single-command (& (expand text root)))
      [(TokensErr reason)
        (d.DiscoveredLinkPlan mode false reason (__tl_make-array d.LinkArg 0))]
      [(TokensOk tokens)
        (match (parse.link-args
          (& tokens)
          (& (str_cat.str-cat (string.copy (& probe)) "/typelisp-probe.o"))
          (& (str_cat.str-cat (string.copy (& probe)) "/typelisp-probe.out"))
          (& probe))
          [(LinkArgsErr reason)
            (d.DiscoveredLinkPlan
              mode
              false
              reason
              (__tl_make-array d.LinkArg 0))]
          [(LinkArgsOk rows) (d.DiscoveredLinkPlan mode true "" rows)])])))

(define (dirs-of [text : (& str)] [label : (& str)] [root : (& str)]) : (__tl_dyn-array
    String)
  (match (parse.search-dirs (& (expand text root)) label)
    [(TokensErr _) (__tl_make-array String 0)]
    [(TokensOk dirs)
      (let
        [out : (__tl_dyn-array String)
          (__tl_make-array String (svec.len (& dirs)))]
        (for [i (iterator.range 0 (svec.len (& dirs)))]
          (set! (array-ref out i) (svec.get (& dirs) i "")))
        out)]))

(define (tool [root : (& str)] [relative : (& str)]) : d.DiscoveredTool
  (let
    [path : String (str_cat.str-cat (string.copy root) (string.copy relative))]
    (d.ToolResolved (file-of (string.copy (& path)) (& path)))))

;; A discovered request as discovery returns it for the recorded driver.
;; A discovered request as discovery returns it for recorded driver
;; `driver`: 0 Arch GCC 16, 1 Arch Clang 23, 2 Ubuntu 24.04 GCC 13.
(define (request [driver : i64] [root : (& str)] [texts : (Array String 6)]) : d.LinuxDiscoveredImportRequest
  (let
    [modes : (Array d.LinuxOutputMode 6) (d.output-modes)]
    [plans : (__tl_dyn-array d.DiscoveredLinkPlan)
      (__tl_make-array d.DiscoveredLinkPlan 6)]
    [search : String
      (cond
        [(= driver 0) (string.copy (& gcc16-search-dirs))]
        [(= driver 1) (string.copy (& clang23-search-dirs))]
        [else (string.copy (& ubuntu24-gcc13-search-dirs))])]
    [names : (Array String 3)
      (array "/usr/bin/gcc" "/usr/bin/clang" "/usr/bin/gcc")]
    [pinned : (Array String 3)
      (array "/usr/bin/gcc" "/usr/bin/clang-23" "/usr/bin/gcc")]
    [triples : (Array String 3)
      (array "x86_64-pc-linux-gnu" "x86_64-pc-linux-gnu" "x86_64-linux-gnu")]
    [versions : (Array String 3) (array "16.2.1" "23.1.5" "13.3.0")]
    (for [i (iterator.range 0 6)]
      (set!
        (array-ref plans i)
        (plan-of
          (replace! (array-ref modes i) (d.ModeRelocatable))
          (& (array-ref texts i))
          root)))
    (d.LinuxDiscoveredImportRequest
      d.discovered-request-schema
      (if (= driver 1)
        (d.DialectClang)
        (d.DialectGcc))
      (file-of
        (str_cat.str-cat
          (string.copy root)
          (string.copy (& (array-ref names driver))))
        (&
          (str_cat.str-cat
            (string.copy root)
            (string.copy (& (array-ref pinned driver))))))
      (string.copy (& (array-ref triples driver)))
      (string.copy (& (array-ref versions driver)))
      ""
      (d.RuntimeGlibc)
      (str_cat.str-cat (string.copy root) "/lib64/ld-linux-x86-64.so.2")
      (dirs-of (& search) "programs" root)
      (dirs-of (& search) "libraries" root)
      (tool root "/usr/bin/as")
      (tool root "/usr/bin/ld")
      (tool root "/usr/bin/ar")
      plans
      (d.DiscoveryMetrics 0 0 0))))

(define (gcc16) : (Array String 6)
  (array
    (string.copy (& gcc16-relocatable))
    (string.copy (& gcc16-non-pie))
    (string.copy (& gcc16-pie))
    (string.copy (& gcc16-static))
    (string.copy (& gcc16-static-pie))
    (string.copy (& gcc16-shared))))

(define (ubuntu24) : (Array String 6)
  (array
    (string.copy (& ubuntu24-gcc13-relocatable))
    (string.copy (& ubuntu24-gcc13-non-pie))
    (string.copy (& ubuntu24-gcc13-pie))
    (string.copy (& ubuntu24-gcc13-static))
    (string.copy (& ubuntu24-gcc13-static-pie))
    (string.copy (& ubuntu24-gcc13-shared))))

(define (clang23) : (Array String 6)
  (array
    (string.copy (& clang23-relocatable))
    (string.copy (& clang23-non-pie))
    (string.copy (& clang23-pie))
    (string.copy (& clang23-static))
    (string.copy (& clang23-static-pie))
    (string.copy (& clang23-shared))))

(define (floor) : n.RuntimeVersion
  (n.RuntimeVersion (cast 2 : u32) (cast 17 : u32) (cast 0 : u32)))

(define (planned [result : discovery_import.ResultImportPlan]) : discovery_import.ImportPlan
  (match result
    [(OkImportPlan plan) plan]
    [(ErrImportPlan message)
      (io.panic (& (str_cat.str-cat "plan-import: " message)))]))

(define (reason [plan : (& discovery_import.ImportPlan)] [mode : i64]) : String
  (string.copy (& (array-ref plan.reasons mode))))

(define (imported [plan : (& discovery_import.ImportPlan)]) : t.LinuxImportResult
  (match (discovery_import.import-plan plan)
    [(ErrImportRun message)
      (io.panic (& (str_cat.str-cat "import-plan: " message)))]
    [(OkImportRun run)
      (match run.outcome
        [(OkLinuxImport result) result]
        [(ErrLinuxImport error)
          (io.panic
            (&
              (str_cat.str-cat
                "importer: "
                (string.copy (& error.field))
                ": "
                (string.copy (& error.detail)))))])]))

;; The plan's default search rows as ` root:relative` pairs.
(define (search-text [plan : (& discovery_import.ImportPlan)]) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 (array-length (& plan.request.search-roots)))]
      (set!
        out
        (str_cat.str-cat
          out
          " "
          (string.copy (& (array-ref plan.request.search-roots i).root-id))
          ":"
          (string.copy (& (array-ref plan.request.search-roots i).relative)))))
    out))

(define (profile? [result : (& t.LinuxImportResult)] [mode : i64]) : bool
  (match (& (array-ref result.modes mode).status)
    [(ModeProfile _ _ _) true]
    [_ false]))

;; The `-dynamic-linker` operand the external plan renders for the sealed
;; profile of `mode`'s profile interpreter, or empty.
(define (rendered-interpreter [result : (& t.LinuxImportResult)] [mode : i64]) : String
  (match (& (array-ref result.modes mode).status)
    [(ModeProfile profile _ _)
      (let
        [step : external_plan.ExternalStep
          (external_plan.new-step
            (external_plan.LinkerTool)
            (&
              (external_plan.ExternalToolBinding
                (external_plan.GnuLd)
                "/usr/bin/ld"
                (n.UnspecifiedContent)))
            (& (__tl_make-array external_plan.ExternalToolBinding 0))
            (& (__tl_make-array external_plan.ExternalEnvRow 0))
            (& (__tl_make-array n.NativeRootBinding 0))
            0
            "")]
        (match (external_plan.control!
          (&mut step)
          (& (n.InterpreterControl (n.ProfileInterpreter)))
          (& (external_plan.CRuntimeLink))
          (& (n.PieExecutable))
          profile
          0)
          [(ExternalFine)
            (if (and
              (= (svec.len (& step.argv)) 2)
              (string.eq (& (svec.get (& step.argv) 0 "")) "-dynamic-linker"))
              (svec.get (& step.argv) 1 "")
              "")]
          [(ExternalReject _) ""]))]
    [_ ""]))

;; The relative spelling of the sealed loader file of `mode`'s profile.
(define (loader-relative [result : (& t.LinuxImportResult)] [mode : i64]) : String
  (match (& (array-ref result.modes mode).status)
    [(ModeProfile profile _ _)
      (for [i (iterator.range 0 (array-length (& profile.files)))]
        (when
          (string.eq (& (array-ref profile.files i).id) "loader")
          (return (string.copy (& (array-ref profile.files i).path.relative)))))
      ""]
    [_ ""]))

;; `as-needed`, `needed` or `absent`: the as-needed state of the first input
;; of `mode`'s profile whose file id starts with `prefix`.
(define (needed-state
  [result : (& t.LinuxImportResult)]
  [mode : i64]
  [prefix : (& str)]) : String
  (match (& (array-ref result.modes mode).status)
    [(ModeProfile profile _ _)
      (for [i (iterator.range 0 (array-length (& profile.inputs)))]
        (when
          (string.is-string-prefix-at
            (& (array-ref profile.inputs i).file-id)
            prefix
            0)
          (return
            (if (array-ref profile.inputs i).as-needed
              "as-needed"
              "needed"))))
      "absent"]
    [_ "absent"]))

;; The Clang transcript of `mode` with `old` replaced by `new`.
(define (clang-with [mode : i64] [old : (& str)] [new : (& str)]) : (Array
    String
    6)
  (let
    [texts : (Array String 6) (clang23)]
    (set!
      (array-ref texts mode)
      (string.replace
        (string.copy (& (array-ref texts mode)))
        (string.copy old)
        (string.copy new)))
    texts))

;; ---- tests ------------------------------------------------------------------
(cfg
  linux
  (test
    toolchain-discovery-import-clang23-seals-every-final-mode
    (let
      [root : String (make-tree)]
      [plan : discovery_import.ImportPlan
        (planned
          (discovery_import.plan-import
            (& (request 1 (& root) (clang23)))
            (floor)
            "linux-clang"))]
      [result : t.LinuxImportResult (imported (& plan))]
      (for [mode (iterator.range 0 6)]
        (test.assert-true
          (= (string.string-length (& (reason (& plan) mode))) 0)
          (str_cat.str-cat "clang mode translates: " (reason (& plan) mode))))
      (test.assert-true (profile? (& result) 0) "relocatable profile")
      (for [mode (iterator.range 1 6)]
        (test.assert-true (profile? (& result) mode) "final-link profile"))
      (test.assert-true
        (string.contains
          (& (discovery_import.render-import (& plan) (& result)))
          "file crtbegins compiler-runtime \"crtbeginS.o\"")
        "lib64 symlink spellings are respelled beneath the compiler-runtime root")
      (test.assert-true
        (string.contains
          (& (discovery_import.render-import (& plan) (& result)))
          "file driver tools \"clang-23\" size")
        "a symlinked driver is pinned by its same-directory target")
      (test.assert-true
        (string.eq
          (& (discovery_import.render-import (& plan) (& result)))
          (&
            (discovery_import.render-import
              (& plan)
              (&
                (imported
                  (&
                    (planned
                      (discovery_import.plan-import
                        (& (request 1 (& root) (clang23)))
                        (floor)
                        "linux-clang"))))))))
        "the import report is deterministic")
      (remove-tree (& root)))))

(cfg
  linux
  (test
    toolchain-discovery-import-gcc16-collect2-plans-seal-driver-runtime-libraries
    (let
      [root : String (make-tree)]
      [plan : discovery_import.ImportPlan
        (planned
          (discovery_import.plan-import
            (& (request 0 (& root) (gcc16)))
            (floor)
            "linux-gcc"))]
      [result : t.LinuxImportResult (imported (& plan))]
      [text : String (discovery_import.render-import (& plan) (& result))]
      (for [mode (iterator.range 0 6)]
        (test.assert-true
          (= (string.string-length (& (reason (& plan) mode))) 0)
          (str_cat.str-cat "GCC 16 mode translates: " (reason (& plan) mode))))
      (for [mode (iterator.range 1 6)]
        (test.assert-true
          (profile? (& result) mode)
          "GCC 16 final-link profile"))
      (test.assert-true
        (string.contains
          (& text)
          "file runtime-libatomic.so.1.2.0 sysroot \"libatomic.so.1.2.0\"")
        "libatomic.so resolves through its symlink to the sysroot library")
      (test.assert-true
        (string.contains
          (& text)
          "file runtime-libatomic.a compiler-runtime \"libatomic.a\"")
        "libatomic_asneeded.a resolves to the archive beside libgcc.a")
      (remove-tree (& root)))))

(cfg
  linux
  (test
    toolchain-discovery-import-ubuntu24-gcc13-seals-full-relro
    (let
      [root : String (make-ubuntu-tree)]
      [plan : discovery_import.ImportPlan
        (planned
          (discovery_import.plan-import
            (& (request 2 (& root) (ubuntu24)))
            (floor)
            "linux-gcc"))]
      [result : t.LinuxImportResult (imported (& plan))]
      (for [mode (iterator.range 0 6)]
        (test.assert-true
          (= (string.string-length (& (reason (& plan) mode))) 0)
          (str_cat.str-cat
            "Ubuntu GCC 13 mode translates: "
            (reason (& plan) mode))))
      (for [mode (iterator.range 1 6)]
        (test.assert-true
          (profile? (& result) mode)
          "Ubuntu final-link profile"))
      (test.assert-true
        (string.eq
          (& (hardening-of (& result) 2 4))
          (& n.elf-full-relro-contract))
        "-z now -z relro is a required full-RELRO row")
      (test.assert-true
        (string.eq
          (& (hardening-of (& result) 3 4))
          (& n.elf-hardening-contract))
        "static -z relro is a required RELRO row")
      (test.assert-true
        (string.eq (& (hardening-of (& result) 2 3)) "off")
        "no -z noexecstack row leaves the stack row off")
      ;; /usr/lib lies outside the multiarch sysroot: a pinned search root.
      (test.assert-true
        (string.eq
          (& (search-text (& plan)))
          " compiler-runtime: sysroot: search-1:")
        (str_cat.str-cat "Ubuntu -L directories: " (search-text (& plan))))
      (remove-tree (& root)))))

(cfg
  linux
  (test
    toolchain-discovery-import-interpreter-is-the-driver-spelling
    ;; Arch and Ubuntu both spell /lib64/ld-linux-x86-64.so.2 through a
    ;; symlink; PT_INTERP keeps that spelling, the loader file is sealed by
    ;; its resolved path (/usr/lib, /usr/lib/x86_64-linux-gnu).
    (for [driver (iterator.range 0 3)]
      (let
        [root : String
          (if (= driver 2)
            (make-ubuntu-tree)
            (make-tree))]
        [texts : (Array String 6)
          (cond
            [(= driver 0) (gcc16)]
            [(= driver 1) (clang23)]
            [else (ubuntu24)])]
        [plan : discovery_import.ImportPlan
          (planned
            (discovery_import.plan-import
              (& (request driver (& root) texts))
              (floor)
              "linux-interp"))]
        [result : t.LinuxImportResult (imported (& plan))]
        ;; Non-PIE and PIE dynamic executables.
        (for [mode (iterator.range 1 3)]
          (test.assert-string-eq
            (& (rendered-interpreter (& result) mode))
            (&
              (str_cat.str-cat
                (string.copy (& root))
                "/lib64/ld-linux-x86-64.so.2"))
            "the profile renders the driver's -dynamic-linker spelling")
          (test.assert-true
            (and
              (string.eq
                (& (fs.basename (& (loader-relative (& result) mode))))
                "ld-linux-x86-64.so.2")
              (not
                (string.contains (& (loader-relative (& result) mode)) "lib64")))
            (str_cat.str-cat
              "the loader file stays sealed by its resolved path: "
              (loader-relative (& result) mode))))
        (remove-tree (& root))))))

(cfg
  linux
  (test
    toolchain-discovery-import-as-needed-state-rides-on-the-rows
    ;; Arch: libc.so's AS_NEEDED(loader), GCC 16's -lgcc_s_asneeded and
    ;; -latomic_asneeded scripts, Clang's --as-needed -lgcc_s --no-as-needed.
    ;; Ubuntu: a leading --as-needed and --push-state/--pop-state.
    (for [driver (iterator.range 0 3)]
      (let
        [root : String
          (if (= driver 2)
            (make-ubuntu-tree)
            (make-tree))]
        [texts : (Array String 6)
          (cond
            [(= driver 0) (gcc16)]
            [(= driver 1) (clang23)]
            [else (ubuntu24)])]
        [plan : discovery_import.ImportPlan
          (planned
            (discovery_import.plan-import
              (& (request driver (& root) texts))
              (floor)
              "linux-needed"))]
        [result : t.LinuxImportResult (imported (& plan))]
        (for [mode (array (cast 1 : i64) (cast 2 : i64) (cast 5 : i64))]
          (test.assert-string-eq
            (& (needed-state (& result) mode "loader"))
            "as-needed"
            "the libc script's AS_NEEDED loader row is as-needed")
          (test.assert-string-eq
            (& (needed-state (& result) mode "libgcc-s"))
            "as-needed"
            "the shared libgcc row is as-needed")
          (test.assert-string-eq
            (& (needed-state (& result) mode "libc-so"))
            (if (= driver 2)
              "as-needed"
              "needed")
            "libc.so.6 is as-needed only under Ubuntu's leading --as-needed")
          (test.assert-string-eq
            (& (needed-state (& result) mode "libc-nonshared"))
            "needed"
            "an archive never carries the as-needed state")
          (test.assert-string-eq
            (& (needed-state (& result) mode "runtime-libatomic"))
            (if (= driver 0)
              "as-needed"
              "absent")
            "GCC 16's libatomic is an as-needed runtime row"))
        (test.assert-string-eq
          (& (needed-state (& result) 3 "libgcc"))
          "needed"
          "static rows are never as-needed")
        (remove-tree (& root))))))

(cfg
  linux
  (test
    toolchain-discovery-import-unadmitted-rows-are-per-mode-reasons
    (let
      [root : String (make-tree)]
      [r (& root)]
      [cases : (Array String 5)
        (array
          "\"--build-id\""
          "\"-pie\""
          "\"-lc\""
          "\"-dynamic-linker\" \"@ROOT@/lib64/ld-linux-x86-64.so.2\""
          "\"-lc\"")]
      [news : (Array String 5)
        (array
          "\"--build-id\" \"--wrap=malloc\""
          "\"-pie\" \"-z\" \"execstack\""
          "\"-lc\" \"-lnosuch\""
          "\"-dynamic-linker\" \"@ROOT@/usr/lib/libc.so.6\""
          "\"-lc\" \"@ROOT@/usr/lib/crt1.o\"")]
      [wanted : (Array String 5)
        (array
          "unadmitted linker token: --wrap=malloc"
          "-z execstack needs a hardening contract that v1 profiles do not admit"
          "library is not in the plan's -L directories: -lnosuch"
          "the interpreter is not the loader the libc link script selects"
          "a startup file follows the caller objects")]
      (for [k (iterator.range 0 5)]
        (let
          [plan : discovery_import.ImportPlan
            (planned
              (discovery_import.plan-import
                (&
                  (request
                    1
                    r
                    (clang-with
                      2
                      (& (array-ref cases k))
                      (& (array-ref news k)))))
                (floor)
                "linux-clang"))]
          (test.assert-true
            (string.eq (& (reason (& plan) 2)) (& (array-ref wanted k)))
            (str_cat.str-cat "pie reason: " (reason (& plan) 2)))
          (test.assert-true
            (= (string.string-length (& (reason (& plan) 5))) 0)
            "other modes are unaffected")))
      (remove-tree r))))

(cfg
  linux
  (test
    toolchain-discovery-import-scripts-fail-closed
    (let
      [root : String (make-tree)]
      [r (& root)]
      (script
        r
        "/usr/lib/libc.so"
        "SEARCH_DIR(/opt)\nGROUP ( @ROOT@/usr/lib/libc.so.6 )\n")
      (let
        [plan : discovery_import.ImportPlan
          (planned
            (discovery_import.plan-import
              (& (request 1 r (clang23)))
              (floor)
              "linux-clang"))]
        (test.assert-true
          (string.eq
            (& (reason (& plan) 2))
            "unadmitted linker script statement: SEARCH_DIR")
          "an unknown script statement is unsupported")
        (test.assert-true
          (= (string.string-length (& (reason (& plan) 3))) 0)
          "static links never read libc.so"))
      (script r "/usr/lib/libc.so" "GROUP ( @ROOT@/usr/lib/libc.so.6 /* open\n")
      (let
        [why : String
          (reason
            (&
              (planned
                (discovery_import.plan-import
                  (& (request 1 r (clang23)))
                  (floor)
                  "linux-clang")))
            2)]
        (test.assert-true
          (and
            (string.is-string-prefix-at (& why) "linker script: libc.so:1:" 0)
            (string.contains (& why) ": unterminated comment"))
          (str_cat.str-cat "an unterminated comment is unsupported: " why)))
      (script r "/usr/lib/libc.so" "GROUP ( relative/libc.so.6 )\n")
      (test.assert-true
        (string.eq
          (&
            (reason
              (&
                (planned
                  (discovery_import.plan-import
                    (& (request 1 r (clang23)))
                    (floor)
                    "linux-clang")))
              2))
          "unadmitted linker script operand: relative/libc.so.6")
        "a relative script operand is unsupported")
      (remove-tree r))))

(cfg
  linux
  (test
    toolchain-discovery-import-detects-mutation-after-discovery
    (let
      [root : String (make-tree)]
      [r (& root)]
      [discovered : d.LinuxDiscoveredImportRequest (request 1 r (clang23))]
      [plan : discovery_import.ImportPlan
        (planned
          (discovery_import.plan-import (& discovered) (floor) "linux-clang"))]
      (write-bytes
        (& (str_cat.str-cat (string.copy r) "/usr/lib/crti.o"))
        "elf"
        "changed")
      (test.assert-true
        (match (discovery_import.import-plan (& plan))
          [(ErrImportRun message)
            (string.eq
              (& message)
              "file changed between discovery and import: crti")]
          [(OkImportRun _) false])
        "a runtime file changed after planning fails the import")
      (write-bytes
        (& (str_cat.str-cat (string.copy r) "/usr/bin/ld"))
        "elf"
        "replaced")
      (test.assert-true
        (match (discovery_import.plan-import
          (& discovered)
          (floor)
          "linux-clang")
          [(ErrImportPlan message)
            (string.eq (& message) "tool changed since discovery: ld")]
          [(OkImportPlan _) false])
        "a tool changed after discovery fails the plan")
      (remove-tree r))))

(cfg
  linux
  (test
    toolchain-discovery-import-requires-known-runtime-and-tools
    (let
      [root : String (make-tree)]
      [r (& root)]
      [discovered : d.LinuxDiscoveredImportRequest (request 1 r (clang23))]
      (set! discovered.runtime (d.RuntimeUnknown "loader disagrees"))
      (test.assert-true
        (match (discovery_import.plan-import
          (& discovered)
          (floor)
          "linux-clang")
          [(ErrImportPlan message)
            (string.eq
              (& message)
              "runtime family is unknown: loader disagrees")]
          [(OkImportPlan _) false])
        "an unclassified runtime is not imported")
      (set! discovered.runtime (d.RuntimeGlibc))
      (set!
        discovered.archiver
        (d.ToolUnsupported "two program-directory matches"))
      (test.assert-true
        (match (discovery_import.plan-import
          (& discovered)
          (floor)
          "linux-clang")
          [(ErrImportPlan message)
            (string.eq
              (& message)
              "archiver is unsupported: two program-directory matches")]
          [(OkImportPlan _) false])
        "an ambiguous archiver is not imported")
      (remove-tree r))))

(test
  toolchain-discovery-import-runtime-floor-is-declared
  (test.assert-true
    (match (discovery_import.parse-runtime-floor "2.17")
      [(OkRuntimeFloor version)
        (and
          (= version.major (cast 2 : u32))
          (= version.minor (cast 17 : u32))
          (= version.patch (cast 0 : u32)))]
      [(ErrRuntimeFloor _) false])
    "MAJOR.MINOR")
  (test.assert-true
    (match (discovery_import.parse-runtime-floor "1.2.4")
      [(OkRuntimeFloor version) (= version.patch (cast 4 : u32))]
      [(ErrRuntimeFloor _) false])
    "MAJOR.MINOR.PATCH")
  (for [i (iterator.range 0 5)]
    (let
      [bad : (Array String 5) (array "" "2" "2..1" "2.17.0.1" "v2.17")]
      (test.assert-true
        (match (discovery_import.parse-runtime-floor (& (array-ref bad i)))
          [(OkRuntimeFloor _) false]
          [(ErrRuntimeFloor _) true])
        "malformed floors are rejected"))))