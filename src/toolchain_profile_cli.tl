;# `typelisp toolchain <subcommand>`: the explicit setup actions.
;# `discover-linux` runs Linux GCC/Clang discovery and prints the canonical
;# discovered request. `import-windows` imports explicit VC/SDK/UCRT library
;# roots without running anything; `discover-windows` derives those roots from
;# one Visual Studio installation (named directly or selected through a
;# caller-named vswhere) and one Windows SDK root. This is the only command
;# that receives the probe discovery authority.
(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_windows_import_types as wt)
(import toolchain_profile_windows_discovery as windows)
(import stdlib.clone)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Parsed `discover-linux` options, or the usage error.
(defenum ToolchainConfig
  (ToolchainOk String d.LinuxDriverDialect String)
  (ToolchainErr String))

(define (discover-linux-config [start : i64] [count : i64])
  (:cold) : ToolchainConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "toolchain discover-linux"
        "--driver <path> --dialect <gcc|clang> --scratch <dir>"
        start
        count)]
    [driver : String ""]
    [dialect : String ""]
    [scratch : String ""]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--driver")
          (set! driver (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--dialect")
          (set! dialect (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--scratch")
          (set! scratch (cli_option.cli-args-value (& args)))]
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
      [(string.eq (& dialect) "gcc")
        (ToolchainOk driver (d.DialectGcc) scratch)]
      [(string.eq (& dialect) "clang")
        (ToolchainOk driver (d.DialectClang) scratch)]
      [else (ToolchainErr "toolchain: --dialect must be gcc or clang")])))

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
          [(ToolchainOk driver dialect scratch)
            (match (discovery.discover
              (probe.setup-discovery-authority)
              (& driver)
              dialect
              (& scratch)
              (svec.new)
              (svec.new))
              [(ErrLinuxDiscovery message)
                (io.print-error
                  (& (str_cat.str-cat "toolchain: " message "\n")))
                1]
              [(OkLinuxDiscovery request)
                (let
                  [text : String (discovery.render (& request))]
                  (io.stdout-write (byte_buf.str-as-bytes (& text)))
                  0)])])])))