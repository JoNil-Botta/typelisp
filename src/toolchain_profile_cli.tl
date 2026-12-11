;# `typelisp toolchain <subcommand>`: the explicit setup actions.
;# `discover-linux` runs Linux GCC/Clang discovery, prints the canonical
;# discovered request, hands it to the explicit importer and prints one sealed
;# profile fingerprint or unsupported reason per output mode (`--out-dir` also
;# writes each sealed frame; the runtime floor is caller-declared, never
;# discovered). `import-windows` imports explicit VC/SDK/UCRT library
;# roots without running anything; `discover-windows` derives those roots from
;# one Visual Studio installation (named directly or selected through a
;# caller-named vswhere) and one Windows SDK root. This is the only command
;# that receives the probe discovery authority. `--store` persists each
;# imported profile, with its root bindings, in `toolchain_profile_store`'s
;# configuration root, keyed by profile id and mode; `show` lists the stored
;# profiles by logical identity with local roots redacted unless `--local`.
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
(import toolchain_profile_windows_import_core as wi)
(import toolchain_profile_revalidate as rv)
(import toolchain_profile_store as store)
(import stdlib.json)
(import stdlib.crypto_sha256 as sha)
(import stdlib.sort)
(import compiler_allocation_profile as allocation)
(import stdlib.arena)
(import stdlib.clone)
(import cli_option_core as cli_option)
(import cli_event_core as events)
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
  (out-dir String)
  (store? bool))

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
        "--driver <path> --dialect <gcc|clang> --scratch <dir> --runtime-floor <ver> --profile-id <id> --out-dir <dir> --store"
        start
        count)]
    [driver : String ""]
    [dialect : String ""]
    [scratch : String ""]
    [floor : String ""]
    [profile-id : String ""]
    [out-dir : String ""]
    [store? : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--store") (set! store? true)]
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
                out-dir
                store?))])])))

(define (fail [message : (& str)]) : i64
  (report message)
  1)

(define (report [message : (& str)]) : unit
  (io.print-error
    (& (str_cat.str-cat "toolchain: " (string.copy message) "\n"))))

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
    (string.int->string (events.peak-rss-kib 0))
    " child-peak-rss-kib "
    (string.int->string (events.peak-rss-kib -1))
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
              (cond
                [(and
                    (> (string.string-length (& config.out-dir)) 0)
                    (not
                      (write-frames
                        (& config.out-dir)
                        (& config.profile-id)
                        result)))
                  (fail "cannot write a profile frame")]
                [(and
                    config.store?
                    (not (store-linux result (& planned.roots))))
                  1]
                [else 0])])])]))

(define (say [line : String]) : bool
  (io.stdout-write (byte_buf.str-as-bytes (& line)))
  true)

;: Store `frame` of `profile`, imported as `mode`, with `bindings` in the
;: configuration root; print `stored` or `unchanged` with its id and mode.
(define (store-one
  [dir : (& str)]
  [profile : (& n.NativeToolchainProfile)]
  [mode : (& str)]
  [frame : (& (__tl_dyn-array u8))]
  [bindings : (& rv.ToolchainRootBindings)]) : bool
  (let
    [name : String
      (str_cat.str-cat (string.copy (& profile.id)) " " (string.copy mode))]
    (match (store.save!
      (& (store.entry-path dir (& profile.id) mode))
      (& (store.import-key (& profile.id) mode))
      frame
      bindings)
      [(Saved) (say (str_cat.str-cat "stored " name "\n"))]
      [(Unchanged) (say (str_cat.str-cat "unchanged " name "\n"))]
      [(SaveFailed why)
        (report (& (str_cat.str-cat "cannot store " name ": " why)))
        false])))

(define (store-dir) : String
  (let
    [dir : String (store.config-dir true)]
    [wanted : String (store.config-dir false)]
    (when
      (string.eq (& dir) "")
      (if (string.eq (& wanted) "")
        (report
          "no configuration root to store profiles in (set XDG_CONFIG_HOME or HOME)")
        (report (& (str_cat.str-cat "cannot create profile store " wanted)))))
    dir))

(define (store-linux
  [result : (& t.LinuxImportResult)]
  [roots : (& (__tl_dyn-array n.NativeRootBinding))]) : bool
  (let
    [dir : String (store-dir)]
    [bindings : rv.ToolchainRootBindings
      (rv.ToolchainRootBindings rv.bindings-version (rv.copy-roots roots))]
    (when (string.eq (& dir) "") (return false))
    (for [i (iterator.range 0 (array-length (& result.modes)))]
      (match (& (array-ref result.modes i).status)
        [(ModeProfile profile frame _)
          (when
            (not
              (store-one
                (& dir)
                profile
                (& (import_core.mode-key i))
                frame
                (& bindings)))
            (return false))]
        [_ unit]))
    true))

;: Options shared by `import-windows` and `discover-windows`; `""` is unset.
(defstruct WindowsOptions
  (values (Array String 17))
  (prerelease bool)
  (probe-crt bool)
  (store? bool))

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
        (str_cat.str-cat specs " --arch <x64> --prerelease --probe-crt --store")
        start
        count)]
    [values : (Array String 17) (make-array String 17)]
    [prerelease : bool false]
    [probe-crt : bool false]
    [store? : bool false]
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
          [(string.eq args.name "--store") (set! store? true)]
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
    (WindowsOk (WindowsOptions values prerelease probe-crt store?))))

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
                    (if (and options.store? (not (store-windows (& value))))
                      1
                      0))))])))]))

(define (store-windows [value : (& windows.WindowsImport)]) : bool
  (let
    [dir : String (store-dir)]
    [bindings : rv.ToolchainRootBindings
      (rv.ToolchainRootBindings
        rv.bindings-version
        (rv.copy-roots (& value.binding.roots)))]
    (when (string.eq (& dir) "") (return false))
    (match (& value.outcome)
      [(wt.OkWindowsImport result)
        (for [i (iterator.range 0 (array-length (& result.profiles)))]
          (let
            [row (& (array-ref result.profiles i))]
            (match (& row.status)
              [(wt.WindowsProfile profile frame _)
                (when
                  (not
                    (store-one
                      (& dir)
                      profile
                      (&
                        (str_cat.str-cat
                          (wi.mode-key (wi.mode-index (& row.mode)))
                          "."
                          (wi.output-key (- i (* 5 (/ i 5))))))
                      frame
                      (& bindings)))
                  (return false))]
              [_ unit])))]
      [_ unit])
    true))

;: One stored import for `show`: its output mode and record.
(defstruct Shown
  (mode String)
  (stored store.StoredProfile))

(define (runtime-name [family : (& n.RuntimeFamily)]) : String
  (match family
    [(n.CompilerFreestanding) "freestanding"]
    [(n.GlibcRuntime) "glibc"]
    [(n.MuslRuntime) "musl"]
    [(n.MsvcRuntime) "msvc"]
    [(n.UcrtRuntime) "ucrt"]))

(define (frame-hex [frame : (& (__tl_dyn-array u8))]) : String
  (let
    [bytes : byte_buf.ByteBuf (byte_buf.from-array (clone-frame frame))]
    (match (sha.digest (byte_buf.as-bytes (& bytes)))
      [(Sha256FinalizeOk digest) (sha.to-hex (& digest))]
      [_ ""])))

(define (quoted [text : (& str)]) : String
  (str_cat.str-cat "\"" (json.escape-string text) "\""))

;: One logical file row: id (or "" for a search root), root id and path.
(define (row-text
  [machine? : bool]
  [kind : (& str)]
  [id : (& str)]
  [root : (& str)]
  [path : (& str)]) : String
  (if machine?
    (str_cat.str-cat
      "{"
      (if (string.eq id "")
        ""
        (str_cat.str-cat "\"id\":" (quoted id) ","))
      "\"root\":"
      (quoted root)
      ",\"path\":"
      (quoted path)
      "}")
    (str_cat.str-cat
      "  "
      (string.copy kind)
      " "
      (if (string.eq id "")
        ""
        (str_cat.str-cat (string.copy id) " "))
      (string.copy root)
      " "
      (quoted path)
      "\n")))

(define (joined [machine? : bool] [rows : (& svec.Vec)]) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 (svec.len rows))]
      (set!
        out
        (str_cat.str-cat
          out
          (if (and machine? (> i 0))
            ","
            "")
          (svec.get rows i ""))))
    (if machine?
      (str_cat.str-cat "[" out "]")
      out)))

(define (shown-text [shown : (& s Shown)] [machine? : bool] [local? : bool]) : String
  (let
    [stored : (& s store.StoredProfile) (& shown.stored)]
    [profile : (& s n.NativeToolchainProfile) (& stored.profile)]
    [files : svec.Vec (svec.new)]
    [tools : svec.Vec (svec.new)]
    [search : svec.Vec (svec.new)]
    [roots : svec.Vec (svec.new)]
    (for [i (iterator.range 0 (array-length (& profile.files)))]
      (let
        [file : (& s n.ProfileFile) (& (array-ref profile.files i))]
        (svec.push-ref!
          (&mut files)
          (row-text
            machine?
            "file"
            (& file.id)
            (& file.path.root-id)
            (& file.path.relative)))))
    (for [i (iterator.range 0 (array-length (& profile.tools)))]
      (let
        [tool : (& s n.ProfileTool) (& (array-ref profile.tools i))]
        (svec.push-ref!
          (&mut tools)
          (row-text
            machine?
            "tool"
            (& tool.id)
            (& tool.root-id)
            (& tool.relative)))))
    (for [i (iterator.range 0 (array-length (& profile.search-roots)))]
      (let
        [row : (& s n.ProfileSearchRoot) (& (array-ref profile.search-roots i))]
        (svec.push-ref!
          (&mut search)
          (row-text machine? "search" "" (& row.root-id) (& row.relative)))))
    (for [i (iterator.range 0 (array-length (& stored.bindings.roots)))]
      (let
        [root : (& s n.NativeRootBinding)
          (& (array-ref stored.bindings.roots i))]
        [path : String
          (if local?
            (string.copy (& root.host-path))
            "<redacted>")]
        (svec.push-ref!
          (&mut roots)
          (if machine?
            (str_cat.str-cat
              "{\"id\":"
              (quoted (& root.root-id))
              ",\"path\":"
              (quoted (& path))
              "}")
            (str_cat.str-cat
              "  root "
              (string.copy (& root.root-id))
              " "
              (if local?
                (quoted (& path))
                path)
              "\n")))))
    (if machine?
      (str_cat.str-cat
        "{\"id\":"
        (quoted (& profile.id))
        ",\"mode\":"
        (quoted (& shown.mode))
        ",\"schema\":"
        (string.int->string (cast profile.schema-version : i64))
        ",\"target\":"
        (quoted (& profile.target-triple))
        ",\"runtime\":"
        (quoted (& (runtime-name (& profile.runtime))))
        ",\"sha256\":"
        (quoted (& (frame-hex (& stored.frame))))
        ",\"files\":"
        (joined true (& files))
        ",\"tools\":"
        (joined true (& tools))
        ",\"search\":"
        (joined true (& search))
        ",\"roots\":"
        (joined true (& roots))
        "}")
      (str_cat.str-cat
        "profile "
        (string.copy (& profile.id))
        " mode "
        (string.copy (& shown.mode))
        " schema "
        (string.int->string (cast profile.schema-version : i64))
        " target "
        (string.copy (& profile.target-triple))
        " runtime "
        (runtime-name (& profile.runtime))
        " sha256 "
        (frame-hex (& stored.frame))
        "\n"
        (joined false (& files))
        (joined false (& tools))
        (joined false (& search))
        (joined false (& roots))))))

(define (shown-order [shown : (& Shown)]) : String
  (str_cat.str-cat
    (string.copy (& shown.stored.profile.id))
    " "
    (string.copy (& shown.mode))))

;: `toolchain show [--machine] [--local]`: every stored import, ordered by
;: profile id and mode. A record that does not load is reported and makes
;: the status 1; it is never repaired or removed.
(define (run-show [start : i64] [count : i64])
  (:cold) : i64
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args "toolchain show" "--machine --local" start count)]
    [machine? : bool false]
    [local? : bool false]
    [status : i64 0]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--machine") (set! machine? true)]
        [(string.eq args.name "--local") (set! local? true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "toolchain: unknown flag ")]
        [else
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "toolchain: unexpected argument ")]))
    (when
      args.failed
      (io.print-error (& (str_cat.str-cat args.error "\n")))
      (return 1))
    (let
      [dir : String (store.config-dir false)]
      [names : svec.Vec
        (if (string.eq (& dir) "")
          (svec.new)
          (match (fs.try-read-dir (& dir))
            [(OkIoStringVector entries) entries.items]
            [(ErrIoStringVector (IoNotFound _)) (svec.new)]
            [(ErrIoStringVector why)
              (return
                (fail
                  (&
                    (str_cat.str-cat
                      "cannot list the stored profiles: "
                      (io.error-message why)))))]))]
      [shown : (__tl_dyn-array Shown)
        (__tl_make-array Shown (svec.len (& names)))]
      [found : i64 0]
      (for [i (iterator.range 0 (svec.len (& names)))]
        (let
          [name : String (svec.get (& names) i "")]
          (when
            (and
              (> (string.string-length (& name)) 8)
              (string.is-string-prefix-at
                (& name)
                ".profile"
                (- (string.string-length (& name)) 8)))
            (match (store.load-any (& (fs.path-join (& dir) (& name))))
              [(Stale why)
                (report
                  (& (str_cat.str-cat "unreadable record " name ": " why)))
                (set! status 1)]
              [(Loaded stored)
                (let
                  [prefix : String (store.import-key (& stored.profile.id) "")]
                  (if (string.is-string-prefix-at (& stored.key) (& prefix) 0)
                    (begin
                      (set!
                        (array-ref shown found)
                        (Shown
                          (string.substring
                            (& stored.key)
                            (string.string-length (& prefix))
                            (-
                              (string.string-length (& stored.key))
                              (string.string-length (& prefix))))
                          stored))
                      (+= found 1))
                    (begin
                      (report
                        (&
                          (str_cat.str-cat
                            "record "
                            name
                            " is not an imported profile")))
                      (set! status 1))))]))))
      ;; Insertion sort of the record order by id, then mode.
      (let
        [order : (__tl_dyn-array i64) (__tl_make-array i64 found)]
        [out : String
          (if machine?
            "{\"version\":1,\"profiles\":["
            "")]
        (for [i (iterator.range 0 found)]
          (set! (array-ref order i) i)
          (let
            [j : i64 i]
            (while (and
              (> j 0)
              (sort.string-less?
                (shown-order (& (array-ref shown (array-ref order j))))
                (shown-order (& (array-ref shown (array-ref order (- j 1)))))))
              (let
                [held : i64 (array-ref order j)]
                (set! (array-ref order j) (array-ref order (- j 1)))
                (set! (array-ref order (- j 1)) held))
              (-= j 1))))
        (for [i (iterator.range 0 found)]
          (set!
            out
            (str_cat.str-cat
              out
              (if (and machine? (> i 0))
                ","
                "")
              (shown-text
                (& (array-ref shown (array-ref order i)))
                machine?
                local?))))
        (when machine? (set! out (str_cat.str-cat out "]}\n")))
        (io.stdout-write (byte_buf.str-as-bytes (& out))))
      status)))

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
      [(string.eq (& command) "show") (run-show (+ start 1) count)]
      [(not (string.eq (& command) "discover-linux"))
        (io.print-error
          "toolchain: expected the discover-linux, import-windows, discover-windows or show subcommand\n")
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