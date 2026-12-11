;# `typelisp toolchain <subcommand>`: the explicit setup actions.
;# `discover-linux` runs Linux GCC/Clang discovery, prints the canonical
;# discovered request, hands it to the explicit importer and prints one sealed
;# profile fingerprint or unsupported reason per output mode (`--out-dir` also
;# writes each sealed frame; the runtime floor is caller-declared, never
;# discovered). `import-windows` imports explicit VC/SDK/UCRT library
;# roots without running anything; `discover-windows` derives those roots from
;# one Visual Studio installation (named directly or selected through a
;# caller-named vswhere) and one Windows SDK root. This is the only command
;# that receives the probe discovery authority.
(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_import as discovery_import)
(import toolchain_profile_linux_import_core as import_core)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_windows_import_types as wt)
(import toolchain_profile_windows_discovery as windows)
(import compiler_allocation_profile as allocation)
(import stdlib.arena)
(import stdlib.clone)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Parsed `discover-linux` options.
(defstruct DiscoverLinux
  (driver String)
  (dialect d.LinuxDriverDialect)
  (scratch String)
  (floor n.RuntimeVersion)
  (profile-id String)
  (out-dir String))

;: Parsed `discover-linux` options, or the usage error.
(defenum ToolchainConfig
  (ToolchainOk DiscoverLinux)
  (ToolchainErr String))

(define (discover-linux-config [start : i64] [count : i64])
  (:cold) : ToolchainConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "toolchain discover-linux"
        "--driver <path> --dialect <gcc|clang> --scratch <dir> --runtime-floor <ver> --profile-id <id> --out-dir <dir>"
        start
        count)]
    [driver : String ""]
    [dialect : String ""]
    [scratch : String ""]
    [floor : String ""]
    [profile-id : String ""]
    [out-dir : String ""]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--driver")
          (set! driver (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--dialect")
          (set! dialect (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--scratch")
          (set! scratch (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--runtime-floor")
          (set! floor (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--profile-id")
          (set! profile-id (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--out-dir")
          (set! out-dir (cli_option.cli-args-value (& args)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "toolchain: unknown flag ")]
        [else
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "toolchain: unexpected argument ")]))
    (cond
      [args.failed (ToolchainErr args.error)]
      [(= (string.string-length (& driver)) 0)
        (ToolchainErr "toolchain: --driver <path> is required")]
      [(= (string.string-length (& scratch)) 0)
        (ToolchainErr "toolchain: --scratch <dir> is required")]
      [(= (string.string-length (& floor)) 0)
        (ToolchainErr
          "toolchain: --runtime-floor <ver> is required; the libc floor is declared, never discovered")]
      [(not (or (string.eq (& dialect) "gcc") (string.eq (& dialect) "clang")))
        (ToolchainErr "toolchain: --dialect must be gcc or clang")]
      [else
        (match (discovery_import.parse-runtime-floor (& floor))
          [(ErrRuntimeFloor message)
            (ToolchainErr (str_cat.str-cat "toolchain: " message))]
          [(OkRuntimeFloor version)
            (ToolchainOk
              (DiscoverLinux
                driver
                (if (string.eq (& dialect) "gcc")
                  (d.DialectGcc)
                  (d.DialectClang))
                scratch
                version
                (if (= (string.string-length (& profile-id)) 0)
                  (str_cat.str-cat "linux-" dialect)
                  profile-id)
                out-dir))])])))

(define (fail [message : (& str)]) : i64
  (io.print-error
    (& (str_cat.str-cat "toolchain: " (string.copy message) "\n")))
  1)

;: Write each sealed profile frame as `<out-dir>/<profile-id>.<mode>.profile`.
(define (write-frames
  [out-dir : (& str)]
  [profile-id : (& str)]
  [result : (& t.LinuxImportResult)]) : bool
  (for [i (iterator.range 0 (array-length (& result.modes)))]
    (match (& (array-ref result.modes i).status)
      [(ModeProfile _ frame _)
        (let
          [path : String
            (fs.path-join
              out-dir
              (&
                (str_cat.str-cat
                  (string.copy profile-id)
                  "."
                  (import_core.mode-key i)
                  ".profile")))]
          [bytes : byte_buf.ByteBuf (byte_buf.from-array (clone-frame frame))]
          (when
            (!= (io.write-file-status (& path) (byte_buf.as-bytes (& bytes))) 0)
            (return false)))]
      [_ unit]))
  true)

(define (clone-frame [frame : (& (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 (array-length frame))]
    (for [i (iterator.range 0 (array-length frame))]
      (set! (array-ref out i) (array-ref frame i)))
    out))

;: The command arena's bump bytes, a running total of what it handed out.
(define (arena-bytes) : i64
  (allocation.compiler-allocation-profile-arena-bump-bytes
    (arena.tl_arena_current)))

;: Peak resident set size in KiB (`getrusage` `ru_maxrss`) of this process
;: (`who` 0) or of its largest reaped descendant, the probes included (-1);
;: -1 when unavailable.
(cfg
  (not windows)
  (define (peak-rss-kib [who : i64]) : i64
    (let
      [usage : (__tl_dyn-array i64) (__tl_make-array i64 18)]
      (if (=
        (unsafe
          (syscall
            98
            who
            (io.linux-ptr-arg (ptr-cast (__tl_array-data usage) : (Ptr u8)))))
        0)
        (array-ref usage 4)
        -1))))

(cfg
  windows
  (define (peak-rss-kib [_who : i64]) : i64
    -1))

;: The metrics line. Allocation is the net bytes the command arena gained
;: since `start-bytes`; per-object counts exist only in allocation-profile
;: builds.
(define (metrics-text
  [request : (& d.LinuxDiscoveredImportRequest)]
  [run : (& discovery_import.ImportRun)]
  [start-bytes : i64]) : String
  (str_cat.str-cat
    (metrics-head request run)
    " peak-rss-kib "
    (string.int->string (peak-rss-kib 0))
    " child-peak-rss-kib "
    (string.int->string (peak-rss-kib -1))
    " alloc-bytes "
    (string.int->string (- (arena-bytes) start-bytes))
    "\n"))

(define (metrics-head
  [request : (& d.LinuxDiscoveredImportRequest)]
  [run : (& discovery_import.ImportRun)]) : String
  (str_cat.str-cat
    "toolchain: metrics probes "
    (string.int->string request.metrics.probes)
    " output-bytes "
    (string.int->string request.metrics.output-bytes)
    " elapsed-ms "
    (string.int->string request.metrics.elapsed-ms)
    " files-hashed "
    (string.int->string run.files-hashed)
    " bytes-hashed "
    (string.int->string (cast run.bytes-hashed : i64))))

;: Carry one discovered request through the explicit importer.
(define (import-discovered
  [config : (& DiscoverLinux)]
  [request : (& d.LinuxDiscoveredImportRequest)]
  [start-bytes : i64]) : i64
  (let
    [text : String (discovery.render request)]
    (io.stdout-write (byte_buf.str-as-bytes (& text))))
  (match (discovery_import.plan-import
    request
    (n.RuntimeVersion config.floor.major config.floor.minor config.floor.patch)
    (& config.profile-id))
    [(ErrImportPlan message) (fail (& message))]
    [(OkImportPlan planned)
      (when
        (not (discovery_import.importable? (& planned)))
        (let
          [text : String (discovery_import.render-reasons (& planned))]
          (io.stdout-write (byte_buf.str-as-bytes (& text))))
        (io.print-error
          "toolchain: no final-link mode of this driver translates under the v1 table; nothing was imported\n")
        (return 3))
      (match (discovery_import.import-plan (& planned))
        [(ErrImportRun message) (fail (& message))]
        [(OkImportRun run)
          (io.print-error (& (metrics-text request (& run) start-bytes)))
          (match (& run.outcome)
            [(ErrLinuxImport error)
              (let
                [text : String (discovery_import.render-reasons (& planned))]
                (io.stdout-write (byte_buf.str-as-bytes (& text))))
              (fail
                (&
                  (str_cat.str-cat
                    "import rejected "
                    (string.copy (& error.field))
                    ": "
                    (string.copy (& error.detail)))))]
            [(OkLinuxImport result)
              (let
                [text : String
                  (discovery_import.render-import (& planned) result)]
                (io.stdout-write (byte_buf.str-as-bytes (& text))))
              (if (and
                (> (string.string-length (& config.out-dir)) 0)
                (not
                  (write-frames (& config.out-dir) (& config.profile-id) result)))
                (fail "cannot write a profile frame")
                0)])])]))

;: Options shared by `import-windows` and `discover-windows`; `""` is unset.
(defstruct WindowsOptions
  (values (Array String 17))
  (prerelease bool)
  (probe-crt bool))

(define windows-flags : (Array String 17)
  (array
    "--vc-lib"
    "--ucrt-lib"
    "--um-lib"
    "--compiler"
    "--linker"
    "--archiver"
    "--assembler"
    "--family"
    "--toolset-version"
    "--sdk-version"
    "--crt-modes"
    "--profile-id"
    "--vs-root"
    "--sdk-root"
    "--vswhere"
    "--instance"
    "--scratch"))
(define import-windows-specs : String
  "--vc-lib <dir> --ucrt-lib <dir> --um-lib <dir> --linker <path> --archiver <path> --compiler <path> --assembler <path> --family <msvc|llvm> --toolset-version <v> --sdk-version <v> --crt-modes <md,mdd,mt,mtd> --profile-id <id>")
(define discover-windows-specs : String
  "--sdk-root <dir> --vs-root <dir> --vswhere <path> --scratch <dir> --instance <id|path> --family <msvc|llvm> --toolset-version <v> --sdk-version <v> --crt-modes <md,mdd,mt,mtd> --profile-id <id>")

(defenum WindowsConfig
  (WindowsOk WindowsOptions)
  (WindowsErr String))

(define (windows-config
  [command : String]
  [specs : String]
  [start : i64]
  [count : i64]
  [discover : bool])
  (:cold) : WindowsConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        command
        (str_cat.str-cat specs " --arch <x64> --prerelease --probe-crt")
        start
        count)]
    [values : (Array String 17) (make-array String 17)]
    [prerelease : bool false]
    [probe-crt : bool false]
    [arch : String "x64"]
    (while (cli_option.cli-args-next! (&mut args))
      (let
        [slot : i64 -1]
        (for [k (iterator.range 0 17)]
          (when
            (string.eq args.name (& (array-ref windows-flags k)))
            (set! slot k)))
        (cond
          [(and
              (>= slot 0)
              (or discover (< slot 12))
              (or (not discover) (>= slot 7)))
            (set! (array-ref values slot) (cli_option.cli-args-value (& args)))]
          [(and discover (string.eq args.name "--arch"))
            (set! arch (cli_option.cli-args-value (& args)))]
          [(and discover (string.eq args.name "--prerelease"))
            (set! prerelease true)]
          [(and discover (string.eq args.name "--probe-crt"))
            (set! probe-crt true)]
          [(cli_option.cli-flag? args.arg)
            (cli_option.cli-args-fail-arg!
              (&mut args)
              "toolchain: unknown flag ")]
          [else
            (cli_option.cli-args-fail-arg!
              (&mut args)
              "toolchain: unexpected argument ")])))
    (when args.failed (return (WindowsErr args.error)))
    (when
      (not (string.eq (& arch) "x64"))
      (return
        (WindowsErr
          (str_cat.str-cat
            "toolchain: unsupported architecture "
            arch
            ": only x64 host and target are admitted"))))
    (let
      [required : (Array i64 5)
        (if discover
          (array 13 13 13 13 13)
          (array 0 1 2 4 5))]
      (for [k (iterator.range 0 5)]
        (when
          (=
            (string.string-length (& (array-ref values (array-ref required k))))
            0)
          (return
            (WindowsErr
              (str_cat.str-cat
                "toolchain: "
                (string.copy
                  (& (array-ref windows-flags (array-ref required k))))
                " is required"))))))
    (when
      (and
        (not discover)
        (or
          (= (string.string-length (& (array-ref values 8))) 0)
          (= (string.string-length (& (array-ref values 9))) 0)))
      (return
        (WindowsErr
          "toolchain: --toolset-version and --sdk-version are required")))
    (when
      (and
        discover
        (= (string.string-length (& (array-ref values 12))) 0)
        (= (string.string-length (& (array-ref values 14))) 0))
      (return
        (WindowsErr "toolchain: one of --vs-root or --vswhere is required")))
    (when
      (and
        discover
        (> (string.string-length (& (array-ref values 12))) 0)
        (> (string.string-length (& (array-ref values 14))) 0))
      (return (WindowsErr "toolchain: --vs-root and --vswhere are exclusive")))
    (when
      (and
        (> (string.string-length (& (array-ref values 12))) 0)
        (or prerelease (> (string.string-length (& (array-ref values 15))) 0)))
      (return
        (WindowsErr "toolchain: --instance and --prerelease need --vswhere")))
    (when
      (and
        discover
        (or (> (string.string-length (& (array-ref values 14))) 0) probe-crt)
        (= (string.string-length (& (array-ref values 16))) 0))
      (return
        (WindowsErr "toolchain: --vswhere and --probe-crt need --scratch <dir>")))
    (WindowsOk (WindowsOptions values prerelease probe-crt))))

(define (family-of [text : (& str)] [family : (&mut f wt.WindowsToolFamily)]) : bool
  (cond
    [(or (= (string.string-length text) 0) (string.eq text "msvc"))
      (set! (deref family) (wt.FamilyMsvc))
      true]
    [(string.eq text "llvm")
      (set! (deref family) (wt.FamilyLlvm))
      true]
    [else false]))

;; Parse a comma list of CRT modes; all four when empty.
(define (modes-of [text : (& str)] [modes : (&mut m (Array bool 4))]) : bool
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [keys : (Array String 4) (array "md" "mdd" "mt" "mtd")]
    (when
      (= length 0)
      (for [k (iterator.range 0 4)]
        (set! (array-ref (deref modes) k) true))
      (return true))
    (for [i (iterator.range 0 (+ length 1))]
      (when
        (or (= i length) (= (cast (string.string-ref text i) : i64) 44))
        (let
          [item : String (string.substring text start (- i start))]
          [found : bool false]
          (for [k (iterator.range 0 4)]
            (when
              (string.eq (& item) (& (array-ref keys k)))
              (when (array-ref (deref modes) k) (return false))
              (set! (array-ref (deref modes) k) true)
              (set! found true)))
          (when (not found) (return false))
          (set! start (+ i 1)))))
    true))

(define (fail-windows [message : String]) : i64
  (io.print-error (& (str_cat.str-cat "toolchain: " message "\n")))
  1)

(define (run-windows [start : i64] [count : i64] [discover : bool])
  (:cold) : i64
  (match (if discover
    (windows-config
      "toolchain discover-windows"
      (string.copy (& discover-windows-specs))
      start
      count
      true)
    (windows-config
      "toolchain import-windows"
      (string.copy (& import-windows-specs))
      start
      count
      false))
    [(WindowsErr message)
      (io.print-error (& (str_cat.str-cat message "\n")))
      1]
    [(WindowsOk options)
      (let
        [values (& options.values)]
        [family : wt.WindowsToolFamily (wt.FamilyMsvc)]
        [modes : (Array bool 4) (make-array bool 4)]
        [profile-id : String
          (if (> (string.string-length (& (array-ref values 11))) 0)
            (string.copy (& (array-ref values 11)))
            "windows-msvc")]
        [evidence : (__tl_dyn-array wt.WindowsDirectiveEvidence)
          (__tl_make-array wt.WindowsDirectiveEvidence 0)]
        [probed : probe.ImageFacts (probe.image-failure "")]
        (when
          (not (family-of (& (array-ref values 7)) (&mut family)))
          (return (fail-windows "--family must be msvc or llvm")))
        (when
          (not (modes-of (& (array-ref values 10)) (&mut modes)))
          (return
            (fail-windows
              "--crt-modes is a comma list of distinct md, mdd, mt, mtd")))
        (let
          [layout : windows.WindowsLayout
            (if discover
              (let
                [vs-root : String (string.copy (& (array-ref values 12)))]
                (when
                  (> (string.string-length (& (array-ref values 14))) 0)
                  (match (windows.run-vswhere
                    (probe.setup-discovery-authority)
                    (& (array-ref values 14))
                    (& (array-ref values 16))
                    (& family)
                    options.prerelease
                    (& (array-ref values 15)))
                    [(ErrVsInstance message) (return (fail-windows message))]
                    [(OkVsInstance chosen) (set! vs-root chosen.path)]))
                (match (windows.vs-layout
                  (& vs-root)
                  (& (array-ref values 13))
                  (& (array-ref values 8))
                  (& (array-ref values 9))
                  (clone.deep family)
                  "x64")
                  [(ErrLayout message) (return (fail-windows message))]
                  [(OkLayout layout) layout]))
              (windows.WindowsLayout
                (clone.deep family)
                (string.copy (& (array-ref values 8)))
                (string.copy (& (array-ref values 9)))
                (string.copy (& (array-ref values 0)))
                (string.copy (& (array-ref values 1)))
                (string.copy (& (array-ref values 2)))
                (array
                  (string.copy (& (array-ref values 3)))
                  (string.copy (& (array-ref values 4)))
                  (string.copy (& (array-ref values 5)))
                  (string.copy (& (array-ref values 6))))))]
          (when
            options.probe-crt
            (when
              (= (string.string-length (& (array-ref layout.tools 0))) 0)
              (return
                (fail-windows "--probe-crt needs the installation's compiler")))
            (match (windows.probe-crt
              (probe.setup-discovery-authority)
              (& (array-ref layout.tools 0))
              (& (array-ref values 16))
              (& modes))
              [(ErrEvidenceRows message) (return (fail-windows message))]
              [(OkEvidenceRows rows compiler)
                (set! evidence rows)
                (set! probed compiler)]))
          (match (windows.import-layout
            (& layout)
            (& modes)
            evidence
            (& probed)
            (& profile-id)
            (clone.deep
              (profiles.freestanding-profile (n.WindowsX86_64)).hardening))
            [(ErrImport message) (fail-windows message)]
            [(OkImport value)
              (let
                [problem : String (windows.import-error (& value))]
                (if (> (string.string-length (& problem)) 0)
                  (fail-windows problem)
                  (let
                    [text : String (windows.render (& value))]
                    (io.stdout-write (byte_buf.str-as-bytes (& text)))
                    0)))])))]))

;: Run `typelisp toolchain <subcommand>` from argv index `start`.
(define (toolchain-run-from [start : i64] [count : i64])
  (:cold) : i64
  (let
    [command : String
      (if (< start count)
        (cli_option.cli-argv start)
        "")]
    (cond
      [(string.eq (& command) "import-windows")
        (run-windows (+ start 1) count false)]
      [(string.eq (& command) "discover-windows")
        (run-windows (+ start 1) count true)]
      [(not (string.eq (& command) "discover-linux"))
        (io.print-error
          "toolchain: expected the discover-linux, import-windows or discover-windows subcommand\n")
        1]
      [else
        (match (discover-linux-config (+ start 1) count)
          [(ToolchainErr message)
            (io.print-error (& (str_cat.str-cat message "\n")))
            1]
          [(ToolchainOk config)
            (let
              [start-bytes : i64 (arena-bytes)]
              (match (discovery.discover
                (probe.setup-discovery-authority)
                (& config.driver)
                (match config.dialect
                  [(DialectGcc) (d.DialectGcc)]
                  [(DialectClang) (d.DialectClang)])
                (& config.scratch)
                (svec.new)
                (svec.new))
                [(ErrLinuxDiscovery message) (fail (& message))]
                [(OkLinuxDiscovery request)
                  (import-discovered (& config) (& request) start-bytes)]))])])))