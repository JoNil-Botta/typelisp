;; package_tree_cli_core.tl - `typelisp tree`: a read-only view of the root
;; package's direct dependencies for one target and dependency context.
;;
;; Every declaration appears in manifest order with its alias, package, source,
;; exact locked commit, and whether it is active, omitted (and why), or
;; unresolved. The root owns every normal edge, so the graph is one level
;; deep. Activation, lock-row matching, and cache entry paths come from the
;; shared package layers; nothing is fetched, written, built, or run, and an
;; inactive declaration's checkout is never opened.
;;
;; `--duplicates` keeps the aliases that share one source, the package names
;; that several sources provide, and the remotes declared at several pins.
;; `--invert` selects one source by alias (first) or package name and lists the
;; root's edges to it. Both keep manifest order.
(import cli_option_core as cli_option)
(import cli_event_core as events)
(import build_cli_core as build)
(import build_run_core)
(import compiler_load as load)
(import package_cache_core as cache)
(import package_dep_core)
(import package_lock_core as lock)
(import compiler_target_cfg_core as target_cfg)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)

;: One declared dependency edge from the root. `identity` is the physical
;: source (a normalized manifest path, or a remote at its locked commit or
;: declared pin); `name` is empty until the dependency's manifest is read.
(defstruct TreeEdge
  (alias String)
  (name String)
  (package String)
  (source String)
  (remote String)
  (identity String)
  (commit String)
  (status String)
  ;; The dependency's admitted typelisp.pkg, or "" when it was not read.
  (manifest-path String))

(import (vector.vector TreeEdge core) as tree_edges)

(define (tree-cli-options) : String
  "--manifest-path <file> --target <target> --dependency-context <normal|test> --invert <selector> --duplicates")

(defstruct TreeConfig
  (manifest-path String)
  (has-manifest bool)
  (context package_dep_core.PackageDepContext)
  (invert String)
  (has-invert bool)
  (duplicates bool)
  (options cli_option.CliCompileOptions))

(defenum ResultTreeConfig
  (Ok TreeConfig)
  (Err String))

(define (tree-config-from [idx : i64] [count : i64]) : ResultTreeConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args "tree" (tree-cli-options) idx count)]
    [config : TreeConfig
      (TreeConfig
        ""
        false
        (package_dep_core.PackageDepContext.TestContext)
        ""
        false
        false
        (cli_option.cli-compile-options))]
    [has-context : bool false]
    [has-target : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--target")
          (if has-target
            (cli_option.cli-args-fail!
              (&mut args)
              "tree: --target was provided more than once")
            (begin
              (set! has-target true)
              (cli_option.cli-compile-option! (&mut config.options) (&mut args))
              unit))]
        [(string.eq args.name "--manifest-path")
          (if config.has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "tree: --manifest-path was provided more than once")
            (begin
              (set! config.manifest-path (cli_option.cli-args-value (& args)))
              (set! config.has-manifest true)))]
        [(string.eq args.name "--dependency-context")
          (if has-context
            (cli_option.cli-args-fail!
              (&mut args)
              "tree: --dependency-context was provided more than once")
            (match (package_dep_core.package-dep-context-parse
              (& (cli_option.cli-args-value (& args))))
              [(Ok context)
                (set! config.context context)
                (set! has-context true)]
              [(Err message) (cli_option.cli-args-fail! (&mut args) message)]))]
        [(string.eq args.name "--invert")
          (if config.has-invert
            (cli_option.cli-args-fail!
              (&mut args)
              "tree: --invert was provided more than once")
            (begin
              (set! config.invert (cli_option.cli-args-value (& args)))
              (set! config.has-invert true)))]
        [(string.eq args.name "--duplicates") (set! config.duplicates true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "tree: unknown flag ")]
        [else
          (cli_option.cli-args-fail!
            (&mut args)
            "tree: accepts no source file; use --manifest-path")]))
    (cond
      [args.failed (Err args.error)]
      [(and config.has-invert (string.eq (& config.invert) ""))
        (Err "tree: --invert needs a dependency alias or package name")]
      [(and config.has-invert config.duplicates)
        (Err "tree: --invert and --duplicates cannot be combined")]
      [else (Ok config)])))

(define (tree-edge
  [alias : (& str)]
  [source : String]
  [remote : String]
  [identity : String]
  [commit : String]
  [status : String]) : TreeEdge
  (TreeEdge (string.copy alias) "" "" source remote identity commit status ""))

;; Read an active dependency's manifest for its package name. A missing file
;; stays an unresolved record; an invalid one reports its diagnostic.
(define (tree-read-package!
  [edge : (&mut TreeEdge)]
  [manifest-path : (& str)]
  [failed : (&mut bool)]) : unit
  ;; A probe failure, such as a name the host rejects, is no manifest either.
  (if (!= (io.file-exists-status (string.copy manifest-path)) 0)
    (set! edge.status "unresolved: no typelisp.pkg in the dependency directory")
    (match (build.build-admit-manifest (string.copy manifest-path) false)
      [(Ok manifest)
        (set! edge.name (string.copy (& manifest.name)))
        (set! edge.package (str_cat.str-cat manifest.name " " manifest.version))
        (set! edge.manifest-path (string.copy manifest-path))
        (set! edge.status "active")]
      [(Err failure)
        (build.build-package-print-failure failure)
        (set! (deref failed) true)
        (set! edge.status "unresolved: invalid typelisp.pkg")])))

(define (tree-local-edge
  [manifest-dir : (& str)]
  [dep : (& load.CompilerPkgDep)]
  [omission : String]
  [failed : (&mut bool)]) : TreeEdge
  (let
    [manifest-path : String
      (build.build-package-dep-manifest-path manifest-dir dep)]
    [edge : TreeEdge
      (tree-edge
        (& dep.alias)
        (str_cat.str-cat "(path " (events.quoted-text (& dep.path)) ")")
        ""
        (string.copy (& manifest-path))
        ""
        omission)]
    (when
      (string.eq (& edge.status) "")
      (tree-read-package! (&mut edge) (& manifest-path) failed))
    edge))

;; The lock problem that keeps an active remote unresolved.
(define (tree-lock-problem
  [state : (& build.BuildPackageLockState)]
  [alias : (& str)]) : String
  (if (not state.has-lock)
    "unresolved: no typelisp.lock"
    (match (lock.package-lock-entry-list-lookup (& state.entries) alias)
      [(No) "unresolved: no typelisp.lock row"]
      [(Some _) "unresolved: typelisp.lock row is stale"])))

;; Read the locked commit's cache entry without admitting or repairing it.
(define (tree-read-cached!
  [edge : (&mut TreeEdge)]
  [manifest-dir : (& str)]
  [failed : (&mut bool)]) : unit
  (let
    [root : String
      (build.build-effective-package-cache-root
        manifest-dir
        (& (build.build-configured-package-cache-root manifest-dir)))]
    [key : cache.PackageCacheKey
      (cache.PackageCacheKey
        (string.copy (& edge.remote))
        (string.copy (& edge.commit)))]
    [entry : String (cache.package-cache-entry-path (& root) (& key))]
    (match (cache.package-cache-entry-state (& entry) (& key))
      [(CompleteHit _)
        ;; Normalized like the build's dependency manifest path
        ;; (build-package-dep-manifest-path), so paths agree on every host.
        (tree-read-package!
          edge
          (&
            (load.compiler-load-normalize-path
              (load.compiler-load-join-root-path
                (load.compiler-load-normalize-path (& entry))
                "typelisp.pkg")))
          failed)]
      [(Miss _) (set! edge.status "unresolved: not in the package cache")]
      [(PartialOrCorrupt _ _)
        (set! edge.status "unresolved: package cache entry is incomplete")]
      [(Unavailable _)
        (set! edge.status "unresolved: package cache is unavailable")])))

(define (tree-remote-edge
  [manifest-dir : (& str)]
  [state : (& build.BuildPackageLockState)]
  [dep : (& load.CompilerPkgDep)]
  [omission : String]
  [failed : (&mut bool)]) : TreeEdge
  (match (build.build-parse-git-dependency
    manifest-dir
    (string.copy (& dep.alias))
    (string.copy (& dep.path)))
    [(Err failure)
      (build.build-package-print-failure failure)
      (set! (deref failed) true)
      (tree-edge
        (& dep.alias)
        (str_cat.str-cat "(git " (events.quoted-text (& dep.path)) ")")
        ""
        ;; No physical identity; the alias keeps it selectable and unique.
        (str_cat.str-cat "invalid:" (string.copy (& dep.alias)))
        ""
        "unresolved: invalid dependency source")]
    [(Ok git)
      (let
        [active : bool (string.eq (& omission) "")]
        [commit : String
          (if active
            (match (build.build-package-require-lock-entry
              manifest-dir
              (& state.entries)
              (& dep.alias)
              (& git))
              [(Ok row) row.commit]
              [(Err _) ""])
            (match (build.build-package-lock-matching-entry
              (& state.entries)
              (& dep.alias)
              (& git))
              [(Some row) row.commit]
              [(No) ""]))]
        ;; A `rev` pin is its own commit, locked or not.
        [identity : String
          (cond
            [(not (string.eq (& commit) ""))
              (str_cat.str-cat
                (string.copy (& git.remote))
                "@"
                (string.copy (& commit)))]
            [(build.build-git-dep-rev? (& git))
              (str_cat.str-cat
                (string.copy (& git.remote))
                "@"
                (string.copy (& git.pin-value)))]
            [else
              (str_cat.str-cat
                (string.copy (& git.remote))
                "#"
                (string.copy (& git.pin-kind))
                "="
                (string.copy (& git.pin-value)))])]
        [edge : TreeEdge
          (tree-edge
            (& dep.alias)
            (str_cat.str-cat
              "(git "
              (events.quoted-text (& git.remote))
              " "
              (string.copy (& git.pin-kind))
              " "
              (events.quoted-text (& git.pin-value))
              ")")
            (string.copy (& git.remote))
            identity
            commit
            omission)]
        (cond
          [(not active) unit]
          [(string.eq (& edge.commit) "")
            (set! edge.status (tree-lock-problem state (& dep.alias)))]
          [else (tree-read-cached! (&mut edge) manifest-dir failed)])
        edge)]))

(define (tree-edges
  [manifest-dir : (& str)]
  [state : (& build.BuildPackageLockState)]
  [deps : (& load.CompilerPkgDepList)]
  [context : (& package_dep_core.PackageDepContext)]
  [target : (& str)]
  [failed : (&mut bool)]) : tree_edges.Vec
  (let
    [out : tree_edges.Vec (tree_edges.new)]
    [index : i64 0]
    (while (< index (load.compiler-pkg-dep-list-count deps))
      (let
        [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
        [reason : String
          (package_dep_core.package-dep-inactive-reason
            (& dep.activation)
            context
            target)]
        [omission : String
          (if (string.eq (& reason) "")
            ""
            (str_cat.str-cat "omitted: " reason))]
        (tree_edges.push-ref!
          (&mut out)
          (if (load.compiler-load-github-dependency-path? (& dep.path))
            (tree-remote-edge manifest-dir state (& dep) omission failed)
            (tree-local-edge manifest-dir (& dep) omission failed))))
      (+= index 1))
    out))

(define (tree-edge-target [edge : (& TreeEdge)]) : String
  (str_cat.str-cat
    (if (string.eq (& edge.package) "")
      "?"
      (string.copy (& edge.package)))
    " "
    (string.copy (& edge.source))
    (if (string.eq (& edge.commit) "")
      ""
      (str_cat.str-cat " locked " (string.copy (& edge.commit))))))

(define (tree-edge-line [edge : (& TreeEdge)] [note : (& str)]) : String
  (str_cat.str-cat
    "  "
    (string.copy (& edge.alias))
    " -> "
    (tree-edge-target edge)
    "  "
    (string.copy (& edge.status))
    (if (string.eq note "")
      ""
      (str_cat.str-cat "; " (string.copy note)))
    "\n"))

;; Why an edge is a duplicate, naming the first other edge in manifest order
;; that shares its source, package name, or remote; empty when unique.
(define (tree-duplicate-note
  [edge : (& TreeEdge)]
  [all : (& all tree_edges.Vec)]) : String
  (let
    [note : String ""]
    (for [other (tree_edges.view all)]
      (when
        (and
          (string.eq (& note) "")
          (not (string.eq (& other.alias) (& edge.alias))))
        (let
          [quoted : String
            (str_cat.str-cat "`" (string.copy (& other.alias)) "`")]
          (cond
            [(string.eq (& other.identity) (& edge.identity))
              (set! note (str_cat.str-cat "duplicate: same source as " quoted))]
            [(and
                (not (string.eq (& edge.name) ""))
                (string.eq (& other.name) (& edge.name)))
              (set!
                note
                (str_cat.str-cat
                  "duplicate: package name also provided by "
                  quoted))]
            [(and
                (not (string.eq (& edge.remote) ""))
                (string.eq (& other.remote) (& edge.remote)))
              (set!
                note
                (str_cat.str-cat
                  "duplicate: same remote at another pin as "
                  quoted))]
            [else unit]))))
    note))

(define (tree-render-normal [header : String] [all : (& all tree_edges.Vec)]) : unit
  (let
    [out : String header]
    (for [edge (tree_edges.view all)]
      (set! out (str_cat.str-cat out (tree-edge-line edge ""))))
    (when
      (= (tree_edges.len all) 0)
      (set! out (str_cat.str-cat out "  (no dependencies)\n")))
    (io.print "{}" out)))

(define (tree-render-duplicates
  [header : String]
  [all : (& all tree_edges.Vec)]) : unit
  (let
    [out : String header]
    [found : bool false]
    (for [edge (tree_edges.view all)]
      (let
        [note : String (tree-duplicate-note edge all)]
        (unless
          (string.eq (& note) "")
          (set! found true)
          (set! out (str_cat.str-cat out (tree-edge-line edge (& note)))))))
    (unless
      found
      (set! out (str_cat.str-cat out "  (no duplicate dependencies)\n")))
    (io.print "{}" out)))

(define (tree-candidates [all : (& all tree_edges.Vec)]) : String
  (let
    [out : String ""]
    (for [edge (tree_edges.view all)]
      (set!
        out
        (str_cat.str-cat
          (if (string.eq (& out) "")
            ""
            (str_cat.str-cat out ", "))
          (string.copy (& edge.alias))
          (if (string.eq (& edge.name) "")
            ""
            (str_cat.str-cat " (package " (string.copy (& edge.name)) ")")))))
    (if (string.eq (& out) "")
      "the package declares no dependencies"
      (str_cat.str-cat "candidates: " out))))

;; The source a selector names: an alias first, else a package name that one
;; source provides. A package name from several sources lists their aliases.
(defenum TreeSelection
  (Selected String)
  (Ambiguous String)
  (Unknown))

(define (tree-select [all : (& all tree_edges.Vec)] [selector : (& str)]) : TreeSelection
  (let
    [by-alias : String ""]
    (for [edge (tree_edges.view all)]
      (when
        (string.eq (& edge.alias) selector)
        (set! by-alias (string.copy (& edge.identity)))))
    (unless (string.eq (& by-alias) "") (return (Selected by-alias))))
  (let
    [found : String ""]
    [aliases : String ""]
    [many : bool false]
    (for [edge (tree_edges.view all)]
      (when
        (string.eq (& edge.name) selector)
        (if (string.eq (& found) "")
          (set! found (string.copy (& edge.identity)))
          (unless (string.eq (& found) (& edge.identity)) (set! many true)))
        (set!
          aliases
          (str_cat.str-cat
            (if (string.eq (& aliases) "")
              ""
              (str_cat.str-cat aliases ", "))
            (string.copy (& edge.alias))))))
    (cond
      [many (Ambiguous aliases)]
      [(string.eq (& found) "") (Unknown)]
      [else (Selected found)])))

(define (tree-render-invert
  [root : (& str)]
  [selector : (& str)]
  [all : (& all tree_edges.Vec)]) : i64
  (match (tree-select all selector)
    [(Ambiguous aliases)
      (events.report-error
        (&
          (str_cat.str-cat
            "tree: package "
            (events.quoted-text selector)
            " is ambiguous: it comes from several sources; select one by alias: "
            aliases)))
      1]
    [(Unknown)
      (events.report-error
        (&
          (str_cat.str-cat
            "tree: no dependency alias or package name matches "
            (events.quoted-text selector)
            "; "
            (tree-candidates all))))
      1]
    [(Selected identity)
      (let
        [out : String ""]
        (for [edge (tree_edges.view all)]
          (when
            (string.eq (& edge.identity) (& identity))
            (when
              (string.eq (& out) "")
              (set! out (str_cat.str-cat (tree-edge-target edge) "\n")))
            (set!
              out
              (str_cat.str-cat
                out
                "  <- "
                (string.copy root)
                " via "
                (string.copy (& edge.alias))
                "  "
                (string.copy (& edge.status))
                "\n"))))
        (io.print "{}" out)
        0)]))

;: The dependency query `tree` and `metadata` share: the root manifest, its
;: absolute normalized path (the same from any directory), the selected
;: target, and every declared edge for `context`. `failed` is set when a
;: dependency manifest is invalid; a root manifest or lock failure is printed
;: and returns `Err`.
(defstruct TreeQuery
  (manifest load.CompilerPkgManifest)
  (path String)
  (target String)
  (edges tree_edges.Vec)
  (failed bool))

(defenum ResultTreeQuery
  (Ok TreeQuery)
  (Err))

(define (tree-query
  [manifest-path : String]
  [options : (& cli_option.CliCompileOptions)]
  [context : (& package_dep_core.PackageDepContext)]) : ResultTreeQuery
  (let
    [path : String
      (load.compiler-load-canonical-path-at
        (& (fs.current-dir))
        (& manifest-path))]
    (match (build.build-load-manifest (string.copy (& path)))
      [(Err failure)
        (build.build-package-print-failure failure)
        ResultTreeQuery.Err]
      [(Ok manifest)
        (let
          [manifest-dir : String
            (load.compiler-load-dirname (string.copy (& path)))]
          [target : String
            (target_cfg.compiler-target-name
              (load.compiler-pkg-graph-target (& manifest.settings) options))]
          (match (build.build-load-package-lock
            (& options.paths.lock-controls)
            (& path)
            (& manifest.source-text)
            (& manifest.lock-input)
            false)
            [(Err failure)
              (build.build-package-print-failure failure)
              ResultTreeQuery.Err]
            [(Ok state)
              (let
                [failed : bool false]
                [edges : tree_edges.Vec
                  (tree-edges
                    (& manifest-dir)
                    (& state)
                    (& manifest.deps.ordered)
                    context
                    (& target)
                    (&mut failed))]
                (ResultTreeQuery.Ok
                  (TreeQuery manifest path target edges failed)))]))])))

(define (tree-package [manifest-path : String] [config : TreeConfig]) : i64
  (match (tree-query manifest-path (& config.options) (& config.context))
    [(Err) 1]
    [(Ok query)
      (let
        [header : String
          (str_cat.str-cat
            (string.copy (& query.manifest.name))
            " "
            (string.copy (& query.manifest.version))
            " (target "
            (string.copy (& query.target))
            ", dependency context "
            (package_dep_core.package-dep-context-name
              (package_dep_core.clone-package-dep-context (& config.context)))
            ")\n")]
        [status : i64
          (cond
            [config.has-invert
              (tree-render-invert
                (& query.manifest.name)
                (& config.invert)
                (& query.edges))]
            [config.duplicates
              (tree-render-duplicates header (& query.edges))
              0]
            [else
              (tree-render-normal header (& query.edges))
              0])]
        (if query.failed
          1
          status))]))

;: Run `typelisp tree` over arguments starting at `idx`.
(define (tree-run-from [idx : i64] [count : i64]) : i64
  (match (tree-config-from idx count)
    [(Err message)
      (events.report-error message)
      1]
    [(Ok config)
      (match (load.compiler-load-select-manifest-path
        (string.copy (& config.manifest-path))
        config.has-manifest)
        [(CompilerLoadNoPath)
          (build_run_core.source-tool-report-package-diagnostic
            (load.compiler-load-missing-package-manifest-diagnostic
              "could not find typelisp.pkg from '.' or any parent directory"))
          1]
        [(CompilerLoadSomePath path) (tree-package path config)])]))