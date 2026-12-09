;# `typelisp toolchain discover-linux`: the explicit setup action that runs
;# Linux GCC/Clang discovery and prints the canonical discovered request.
;# This is the only command that receives the probe discovery authority.
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import cli_option_core as cli_option)
(import stdlib.byte_buf)
(import stdlib.io)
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
      [(ToolchainOk driver dialect scratch)
        (match (discovery.discover
          (probe.setup-discovery-authority)
          (& driver)
          dialect
          (& scratch)
          (svec.new)
          (svec.new))
          [(ErrLinuxDiscovery message)
            (io.print-error (& (str_cat.str-cat "toolchain: " message "\n")))
            1]
          [(OkLinuxDiscovery request)
            (let
              [text : String (discovery.render (& request))]
              (io.stdout-write (byte_buf.str-as-bytes (& text)))
              0)])])))