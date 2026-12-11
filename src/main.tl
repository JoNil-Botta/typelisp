(import cli_discovery as discovery)
(import cli_schema as schema)
(import cli_event_core as events)
(import cli_option_core as cli_option)

;; main.tl - Unified pure-TypeLisp toolchain dispatcher (the package entry).
;;
;; A single self-hosted entry point that dispatches every toolchain subcommand
;; in-process. Each command's logic lives in a main-free `*_cli_core.tl` (or
;; `*_driver_core.tl`) module, so this file only routes. Built as the package
;; binary (`typelisp build`), it is then invoked as:
;;
;;   typelisp <command> <args...>
;;
;; Recognized commands: assemble, build, run, check, fmt, lint, test, doc, compile, clean,
;; expand, header, explain, inspect, repl, lsp, new, and init. The command name is `(io.arg 1)`;
;; each `*-run-from` entry parses its own arguments starting at index 2.
;;
;; This is the shipped Rust-free stage0 dispatcher: the toolchain
;; needs neither a host-language compiler driver nor per-command driver
;; recompilation. Every command shares the single full typechecker frontend
;; (`compiler_check_core` ->
;; `compiler_typecheck_api`), so `check` does the same macro-expansion and
;; specialization as build/run/test.
(cfg
  compiler-arena-sanitizer
  (extern (cli-arena-sanitize-enable) : unit (:symbol "tl_arena_sanitize_enable")))

(import stdlib.str_cat_runtime as str_cat)
(cfg
  compile-startup-profile
  (import compiler_startup_profile as startup_profile))
(import stdlib.io)
(import compiler_build_identity as build_identity)
(import build_cli_core)
(import build_run_core)
(import config_cli_core)
(import package_fetch_cli_core)
(import package_tree_cli_core)
(import package_metadata_cli_core)
(import user_config_core as user_config)
(import run_cli_core)
(import check_cli_core)
(import format_cli_core)
(import lint_driver_core)
(import test_cli_core)
(import doc_cli_core)
(import compile_cli_core)
(import clean_cli_core)
(import cache_cli_core as cache_cli)
(import expand_cli_core)
(import header_cli_core)
(import explain_cli_core)
(import inspect_cli_core)
(import repl_cli_core)
(import scaffold_cli_core)
(import toolchain_profile_cli as toolchain_cli)
(import lsp_frame_core)
(import stdlib.string)

(cfg
  stage0-build-version
  (include-str cli-build-date "../target/build-stage0/build-date.txt"))

(cfg
  (not stage0-build-version)
  (define cli-build-date : String
    "unknown"))

(define (cli-argc)
  (:cold) : i64
  (io.arg-count))

(define (cli-arg [index : i64])
  (:cold) : String
  (io.arg index))

(define (cli-err [text : (& text str)])
  (:cold) : unit
  (io.print-error text))

(define (cli-eq? [left : (& left str)] [right : (& right str)])
  (:cold) : bool
  (string.eq left right))

(define (cli-cat [left : (& left str)] [right : (& right str)])
  (:cold) : String
  (str_cat.str-cat-scoped left right))

(define (cli-assemble [count : i64])
  (:cold) : i64
  (if (and
    (or
      (= count 5)
      (and
        (= count 7)
        (cli-eq? (cli-arg 5) "--target")
        (or
          (cli-eq? (cli-arg 6) "linux-x86_64")
          (cli-eq? (cli-arg 6) "windows-x86_64"))))
    (cli-eq? (cli-arg 3) "-o"))
    (match (build_run_core.source-tool-assemble
      (if (and (= count 7) (cli-eq? (cli-arg 6) "windows-x86_64"))
        (Windows)
        (Linux))
      (cli-arg 2)
      (cli-arg 4))
      [(Ok) 0]
      [(Err message)
        (cli-err (& message))
        1])
    (let
      [usage : String (schema.command-help "assemble")]
      (cli-err (& usage))
      1)))

(define (cli-help-flag? [value : (& str)])
  (:cold) : bool
  (or (cli-eq? value "--help") (cli-eq? value "-h")))

(define (cli-subcommand-help-request? [count : i64])
  (:cold) : bool
  (and (= count 3) (cli-help-flag? (& (cli_option.cli-argv 2)))))

(define (cli-print-help-text [text : String] [code : i64])
  (:cold) : i64
  (if (events.machine?)
    (events.write-progress (& text))
    (cli-err text))
  code)

(define (cli-print-help [code : i64])
  (:cold) : i64
  (cli-print-help-text (schema.root-help) code))

(define (cli-print-version)
  (:cold) : i64
  (io.print-format
    "{}"
    (cli-cat
      "typelisp "
      (cli-cat
        (build_identity.compiler-build-git-hash-shared-view)
        (cli-cat " built " (cli-cat cli-build-date "\n")))))
  0)

(define (cli-print-producer-identity)
  (:cold) : i64
  (io.print-format
    "{}"
    (cli-cat (build_identity.compiler-build-producer-identity) "\n"))
  0)

(define (cli-cache-help-request? [count : i64]) : bool
  (or
    (cli-subcommand-help-request? count)
    (and
      (= count 4)
      (cache_cli.cache-command? (& (cli_option.cli-argv 2)))
      (cli-help-flag? (& (cli_option.cli-argv 3))))))

(define (cli-dispatch [command : String] [count : i64])
  (:cold) : i64
  (cond
    [(or (cli-eq? command "--help") (cli-eq? command "-h")) (cli-print-help 0)]
    [(cli-eq? command "--version") (cli-print-version)]
    [(cli-eq? command "--producer-identity") (cli-print-producer-identity)]
    [(and
        (cli-subcommand-help-request? count)
        (not (string.eq (schema.command-help (& command)) "")))
      (cli-print-help-text (schema.command-help (& command)) 0)]
    [(and
        (= count 4)
        (cli-help-flag? (& (cli-arg 3)))
        (or
          (and (cli-eq? command "cache") (cli-cache-help-request? count))
          (and (cli-eq? command "config") (cli-eq? (cli-arg 2) "show"))))
      (cli-print-help-text (schema.command-help (& command)) 0)]
    [(cli-eq? command "__complete") (discovery.complete count)]
    [(cli-eq? command "help")
      (cond
        [(= count 2) (cli-print-help 0)]
        [(not (= count 3)) (cli-print-help-text (schema.command-help "help") 1)]
        [else
          (let
            [topic : String (cli-arg 2)]
            [page : String (schema.command-help (& topic))]
            (cond
              [(not (string.eq (& page) "")) (cli-print-help-text page 0)]
              [(cli-eq? topic "borrowing")
                (cli-print-help-text
                  "SPEC.md §3.10, Reference types and borrow expressions. See typelisp explain E0207.\n"
                  0)]
              [(cli-eq? topic "modules")
                (cli-print-help-text
                  "SPEC.md §4.4, Modules and imports. See typelisp check --help.\n"
                  0)]
              [(cli-eq? topic "diagnostics")
                (cli-print-help-text
                  "Use typelisp explain --list or typelisp explain --search <term>.\n"
                  0)]
              [else
                (match (explain_cli_core.diagnostic-explain-lookup
                  (string.copy (& topic)))
                  [(DiagnosticExplainDetailed message)
                    (cli-print-help-text message 0)]
                  [DiagnosticExplainUnknown
                    (cli-print-help-text
                      (str_cat.str-cat "help: unknown topic " topic "\n")
                      1)])]))])]
    [(cli-eq? command "completions")
      (if (= count 3)
        (discovery.shell-script (& (cli-arg 2)))
        (cli-print-help-text (schema.command-help "completions") 1))]
    [(cli-eq? command "reference")
      (if (<= count 3)
        (discovery.reference
          (&
            (if (= count 2)
              "markdown"
              (cli-arg 2))))
        (cli-print-help-text (schema.command-help "reference") 1))]
    [(cli-eq? command "assemble") (cli-assemble count)]
    [(cli-eq? command "build")
      (build_cli_core.build-run-from
        2
        count
        (build_identity.compiler-build-producer-identity))]
    [(cli-eq? command "cache") (cache_cli.cache-run-from 2 count)]
    [(cli-eq? command "config") (config_cli_core.config-run-from 2 count)]
    [(cli-eq? command "clean") (clean_cli_core.clean-run-from 2 count)]
    [(cli-eq? command "run")
      (run_cli_core.run-run-from
        2
        count
        (build_identity.compiler-build-producer-identity))]
    [(cli-eq? command "check") (check_cli_core.selfhost-check-run-from 2 count)]
    [(cli-eq? command "fetch") (package_fetch_cli_core.fetch-run-from 2 count)]
    [(cli-eq? command "tree") (package_tree_cli_core.tree-run-from 2 count)]
    [(cli-eq? command "metadata")
      (package_metadata_cli_core.metadata-run-from 2 count)]
    [(cli-eq? command "fmt") (format_cli_core.fmt-run-from 2 count)]
    [(cli-eq? command "lint") (lint_driver_core.selfhost-lint-run-from 2 count)]
    [(cli-eq? command "test")
      (test_cli_core.tltest-run-from
        2
        count
        doc_cli_core.doc-test-package-link-inputs-for-test)]
    [(cli-eq? command "toolchain") (toolchain_cli.toolchain-run-from 2 count)]
    [(cli-eq? command "doc") (doc_cli_core.doc-run-from 2 count)]
    [(cli-eq? command "compile") (compile_cli_core.compile-cli-run count)]
    [(cli-eq? command "expand")
      (expand_cli_core.selfhost-expand-run-from 2 count)]
    [(cli-eq? command "header") (header_cli_core.header-run-from 2 count)]
    [(cli-eq? command "explain")
      (explain_cli_core.diagnostic-explain-run-from 2 count)]
    [(cli-eq? command "inspect")
      (inspect_cli_core.tlci-inspect-run-from 2 count)]
    [(cli-eq? command "lsp") (lsp_frame_core.lsp-frame-run-from 2 count)]
    [(cli-eq? command "repl") (repl_cli_core.repl-run-from 2 count)]
    [(cli-eq? command "new") (scaffold_cli_core.scaffold-new-run-from 2 count)]
    [(cli-eq? command "init")
      (scaffold_cli_core.scaffold-init-run-from 2 count)]
    [else
      (cli-err (cli-cat "typelisp: unknown subcommand " command))
      (cli-err "\n\n")
      (cli-print-help 1)]))

(define (cli-message-arguments [command : (& str)] [count : i64]) : bool
  (cond
    [(cli-eq? command "cache")
      (cli_option.cli-message-arguments!
        cache_cli.cache-cli-options
        2
        count
        false)]
    [(cli-eq? command "compile")
      (cli_option.cli-message-arguments!
        compile_cli_core.compile-message-cli-options
        2
        count
        true)]
    [(cli-eq? command "build")
      (cli_option.cli-message-arguments!
        build_cli_core.build-message-cli-options
        2
        count
        true)]
    [(cli-eq? command "clean")
      (cli_option.cli-message-arguments!
        clean_cli_core.clean-cli-options
        2
        count
        false)]
    [(or (cli-eq? command "new") (cli-eq? command "init"))
      (cli_option.cli-message-arguments!
        scaffold_cli_core.scaffold-cli-options
        2
        count
        false)]
    [(cli-eq? command "check")
      (cli_option.cli-message-arguments!
        check_cli_core.check-cli-options
        2
        count
        true)]
    [(cli-eq? command "lint")
      (cli_option.cli-message-arguments!
        lint_driver_core.lint-cli-options
        2
        count
        false)]
    [(cli-eq? command "test")
      (cli_option.cli-message-arguments!
        test_cli_core.tltest-cli-options
        2
        count
        false)]
    [(cli-eq? command "doc") (doc_cli_core.doc-message-arguments! count)]
    [(cli-eq? command "explain")
      (cli_option.cli-message-arguments!
        explain_cli_core.diagnostic-explain-cli-options
        2
        count
        false)]
    [(cli-eq? command "expand")
      (cli_option.cli-message-arguments!
        expand_cli_core.selfhost-expand-cli-options
        2
        count
        false)]
    [(cli-eq? command "inspect")
      (cli_option.cli-message-arguments!
        inspect_cli_core.tlci-inspect-cli-options
        2
        count
        false)]
    [(cli-eq? command "run") (run_cli_core.run-cli-message-arguments! 2 count)]
    [else true]))

(define (cli-run-command [command : String] [count : i64]) : i64
  (if (or
    (cli-subcommand-help-request? count)
    (and (cli-eq? command "cache") (cli-cache-help-request? count))
    (cli-help-flag? (& command))
    (cli-eq? command "help")
    (cli-eq? command "__complete")
    (cli-eq? command "reference")
    (cli-eq? command "completions")
    (cli-eq? command "--version")
    (cli-eq? command "--producer-identity")
    (and
      (cli-eq? command "config")
      (= count 4)
      (cli-eq? (cli-arg 2) "show")
      (cli-help-flag? (& (cli-arg 3))))
    (and
      (= count 4)
      (cli-eq? command "build")
      (let
        [mode : String (cli_option.cli-argv 2)]
        (or
          (cli-eq? mode "--package-worker")
          (cli-eq? mode "--package-doctest-worker")
          (cli-eq? mode "--package-deps-worker"))))
    (= (user_config.user-config-initialize!) 0))
    (let
      [status : i64 (cli-dispatch command count)]
      (when
        (and (not (= status 0)) (not (events.machine?)))
        (discovery.suggest count))
      status)
    1))

(define (main) : i64
  (cfg compiler-arena-sanitizer (cli-arena-sanitize-enable) unit)
  (cfg
    compile-startup-profile
    (startup_profile.compiler-startup-profile-mark-main-entry!)
    unit)
  (if (< (cli-argc) 2)
    (cli-print-help 1)
    (let
      [command : String (cli-arg 1)]
      [status : i64
        (if (cli-message-arguments (& command) (cli-argc))
          (cli-run-command
            (string.copy (& command))
            (cli_option.cli-argv-count))
          1)]
      (if (events.machine?)
        (events.finish-command (& command) status)
        status))))