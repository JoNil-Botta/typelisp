;# `typelisp toolchain discover-linux`: the explicit setup action that runs
;# Linux GCC/Clang discovery, prints the canonical discovered request, hands
;# it to the explicit importer and prints one sealed profile fingerprint or
;# unsupported reason per output mode. `--out-dir` also writes each sealed
;# profile frame. The runtime floor is caller-declared, never discovered.
;# This is the only command that receives the probe discovery authority.
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_import as discovery_import)
(import toolchain_profile_linux_import_core as import_core)
(import toolchain_profile_linux_import_types as t)
(import native_link_manifest_types as n)
(import stdlib.fs)
(import stdlib.iterator)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.io)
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

(define (metrics-text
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
    (string.int->string (cast run.bytes-hashed : i64))
    "\n"))

;: Carry one discovered request through the explicit importer.
(define (import-discovered
  [config : (& DiscoverLinux)]
  [request : (& d.LinuxDiscoveredImportRequest)]) : i64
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
          (io.print-error (& (metrics-text request (& run))))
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

;: Run `typelisp toolchain <subcommand>` from argv index `start`.
(define (toolchain-run-from [start : i64] [count : i64])
  (:cold) : i64
  (if (or
    (>= start count)
    (not (string.eq (& (cli_option.cli-argv start)) "discover-linux")))
    (begin
      (io.print-error "toolchain: expected the discover-linux subcommand\n")
      1)
    (match (discover-linux-config (+ start 1) count)
      [(ToolchainErr message)
        (io.print-error (& (str_cat.str-cat message "\n")))
        1]
      [(ToolchainOk config)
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
            (import-discovered (& config) (& request))])])))