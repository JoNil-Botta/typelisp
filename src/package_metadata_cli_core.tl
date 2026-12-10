;; package_metadata_cli_core.tl - `typelisp metadata`: one deterministic,
;; versioned JSON snapshot of the package graph for tools.
;;
;; The document lists every package with its source, availability and planned
;; artifacts; every declared edge with its activation in both dependency
;; contexts; the effective configuration with origins; and the production
;; native-link plan. Dependencies come from `typelisp tree`'s query, and the
;; link plan is the build's own graph link inputs and merge in build order.
;; Nothing is fetched, written, built or run. Source `extern` link metadata
;; needs a compile, so the plan holds the manifest-declared inputs only.
;;
;; Schema version 1 follows the compiler, like the other JSON documents, until
;; language 1.0. Each package has one implicit target.
(import cli_option_core as cli_option)
(import cli_event_core as events)
(import build_cli_core as build)
(import build_run_core)
(import compiler_backend_state as be_state)
(import compiler_load as load)
(import config_cli_core as config)
(import package_dep_core)
(import package_profile_core as pkg_profile)
(import package_tree_cli_core as tree)
(import compiler_target_cfg_core as target_cfg)
(import stdlib.iterator)
(import stdlib.json)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector json.Json core) as jvec)
(import (vector.vector json.JsonMember core) as jmvec)
(import (vector.vector String) as svec)
(import (vector.vector tree.TreeEdge core) as tree_edges)

;; Text values are UTF-8 repaired and lose remote credentials and private
;; cache components, as in the event stream.
(define (json-text [value : (& str)]) : json.Json
  (json.JsonString (events.json-utf8 (& (events.redacted-cache-path value)))))

(define (json-opt [value : (& str)]) : json.Json
  (if (string.eq value "")
    (json.JsonNull)
    (json-text value)))

(define (put! [members : (&mut jmvec.Vec)] [key : String] [value : json.Json]) : unit
  (jmvec.push-ref! members (json.JsonMember key value)))

(define (json-object [members : jmvec.Vec]) : json.Json
  (json.JsonObject (box (json.member-vec-to-list members))))

(define (json-array [items : jvec.Vec]) : json.Json
  (json.JsonArray (box (json.vec-to-list items))))

(define (metadata-args [args : process.ProcessStringList]) : json.Json
  (let
    [out : jvec.Vec (jvec.new)]
    (for [index (iterator.range 0 (process.args-count args))]
      (jvec.push-ref! (&mut out) (json-text (& (process.args-ref args index)))))
    (json-array out)))

;; A local package is its directory, a remote its exact identity; a source
;; that does not parse keeps its alias.
(define (metadata-package-id [edge : (& tree.TreeEdge)]) : String
  (cond
    [(not (string.eq (& edge.remote) ""))
      (str_cat.str-cat "git:" (string.copy (& edge.identity)))]
    [(string.is-string-prefix-at (& edge.source) "(git " 0)
      (string.copy (& edge.identity))]
    [else
      (str_cat.str-cat
        "path:"
        (load.compiler-load-dirname (string.copy (& edge.identity))))]))

;; The single implicit target and its planned artifact paths.
(define (metadata-targets
  [id : (& str)]
  [manifest-path : (& str)]
  [manifest : (& load.CompilerPkgManifest)]
  [profile : (& pkg_profile.PackageProfile)]
  [target : be_state.CompilerBackendTarget]) : json.Json
  (let
    [paths : build.BuildPackageArtifactPaths
      (build.build-package-artifact-paths
        (& (load.compiler-load-dirname (string.copy manifest-path)))
        (& manifest.name)
        (load.clone-compiler-pkg-kind (& manifest.kind))
        (pkg_profile.clone-package-profile profile)
        target)]
    [artifacts : jmvec.Vec (jmvec.new)]
    [record : jmvec.Vec (jmvec.new)]
    [out : jvec.Vec (jvec.new)]
    (put! (&mut artifacts) "runtime" (json-text (& paths.runtime)))
    (put! (&mut artifacts) "tli" (json-opt (& paths.tli)))
    (put! (&mut artifacts) "tlci" (json-opt (& paths.tlci)))
    (put!
      (&mut record)
      "id"
      (json-text (& (str_cat.str-cat (string.copy id) "#" manifest.name))))
    (put!
      (&mut record)
      "kind"
      (json.JsonString
        (if (build.build-package-kind-lib?
          (load.clone-compiler-pkg-kind (& manifest.kind)))
          "staticlib"
          "bin")))
    (put! (&mut record) "artifacts" (json-object artifacts))
    (jvec.push-ref! (&mut out) (json-object record))
    (json-array out)))

;; A package record. Its manifest is the one the graph admitted, found by
;; path among `nodes`; a source that was never read has null fields.
(define (metadata-package
  [id : (& str)]
  [edge-remote : (& str)]
  [commit : (& str)]
  [availability : (& str)]
  [manifest-path : (& str)]
  [nodes : (& nodes build.BuildPackageGraphNodeVec)]
  [profile : (& pkg_profile.PackageProfile)]
  [target : be_state.CompilerBackendTarget]) : json.Json
  (let
    [record : jmvec.Vec (jmvec.new)]
    [found : bool false]
    (put! (&mut record) "id" (json-text id))
    (put! (&mut record) "remote" (json-opt edge-remote))
    (put! (&mut record) "commit" (json-opt commit))
    (put! (&mut record) "availability" (json-text availability))
    (put! (&mut record) "manifest" (json-opt manifest-path))
    (for [index
      (iterator.range 0 (build.build-package-graph-node-vec-len nodes))]
      (let
        [node : (& nodes build.BuildPackageGraphNode)
          (& (array-ref nodes.slots index))]
        (when
          (and
            (not found)
            (not (string.eq manifest-path ""))
            (string.eq (& node.manifest-path) manifest-path))
          (set! found true)
          (put! (&mut record) "name" (json-text (& node.manifest.name)))
          (put! (&mut record) "version" (json-text (& node.manifest.version)))
          (put!
            (&mut record)
            "targets"
            (metadata-targets id manifest-path (& node.manifest) profile target)))))
    (unless
      found
      (put! (&mut record) "name" (json.JsonNull))
      (put! (&mut record) "version" (json.JsonNull))
      (put! (&mut record) "targets" (json.JsonArray (box (json.list-empty)))))
    (json-object record)))

(define (metadata-activation
  [dep : (& load.CompilerPkgDep)]
  [context : package_dep_core.PackageDepContext]
  [target : (& str)]) : json.Json
  (let
    [reason : String
      (package_dep_core.package-dep-inactive-reason
        (& dep.activation)
        (& context)
        target)]
    [record : jmvec.Vec (jmvec.new)]
    (put! (&mut record) "active" (json.JsonBool (string.eq (& reason) "")))
    (put! (&mut record) "reason" (json-opt (& reason)))
    (json-object record)))

(define (metadata-edge
  [edge : (& tree.TreeEdge)]
  [dep : (& load.CompilerPkgDep)]
  [target : (& str)]) : json.Json
  (let
    [record : jmvec.Vec (jmvec.new)]
    (put!
      (&mut record)
      "id"
      (json-text (& (str_cat.str-cat "root/" (string.copy (& edge.alias))))))
    (put! (&mut record) "from" (json.JsonString "root"))
    (put! (&mut record) "to" (json-text (& (metadata-package-id edge))))
    (put! (&mut record) "alias" (json-text (& edge.alias)))
    (put! (&mut record) "declared" (json-text (& edge.source)))
    (put! (&mut record) "test_only" (json.JsonBool dep.activation.test-only))
    (put!
      (&mut record)
      "normal"
      (metadata-activation
        dep
        (package_dep_core.PackageDepContext.NormalContext)
        target))
    (put!
      (&mut record)
      "test"
      (metadata-activation
        dep
        (package_dep_core.PackageDepContext.TestContext)
        target))
    (put! (&mut record) "status" (json-text (& edge.status)))
    (json-object record)))

;; The build's dependency graph over the resolved edges
;; (build-package-dependency-graph): normal aliases enter first, so a package
;; that a normal and a test-only alias share is one production node.
(define (metadata-graph
  [root-path : String]
  [all : (& all tree_edges.Vec)]
  [deps : (& load.CompilerPkgDepList)]) : build.ResultBuildPackageGraphState
  (let
    [edges : (& all (__tl_dyn-array tree.TreeEdge)) (tree_edges.slots all)]
    [state : build.BuildPackageGraphState
      (build.build-package-graph-initial-state root-path)]
    (for [pass (iterator.range 0 2)]
      (for [index (iterator.range 0 (tree_edges.len all))]
        (let
          [edge : (& all tree.TreeEdge) (& (array-ref edges index))]
          [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
          [production-pass : bool (= pass 0)]
          (when
            (and
              (not (string.eq (& edge.manifest-path) ""))
              (!= production-pass dep.activation.test-only))
            (match (build.build-admit-manifest
              (string.copy (& edge.manifest-path))
              false)
              [(Err failure)
                (return (build.ResultBuildPackageGraphState.Err failure))]
              [(Ok manifest)
                (let
                  [checkout : String
                    (load.compiler-load-dirname
                      (string.copy (& edge.manifest-path)))]
                  [provenance : build.BuildPackageSourceProvenance
                    (if (string.eq (& edge.remote) "")
                      (build.BuildPackageSourceProvenance.Local)
                      (build.BuildPackageSourceProvenance.Fetched
                        (string.copy (& dep.alias))
                        (string.copy (& checkout))
                        (build.build-package-cache-remote
                          (& dep.path)
                          (& checkout))))]
                  (match (build.build-package-admitted-dep-node
                    (string.copy (& edge.manifest-path))
                    manifest
                    (& dep.alias)
                    provenance
                    production-pass)
                    [(Err failure)
                      (return (build.ResultBuildPackageGraphState.Err failure))]
                    [(Ok node)
                      (match (build.build-package-graph-add-node node state)
                        [(Err failure)
                          (return
                            (build.ResultBuildPackageGraphState.Err failure))]
                        [(Ok next) (set! state next)])]))])))))
    (build.ResultBuildPackageGraphState.Ok state)))

;; The production link plan in build order: the root manifest's `(link ...)`
;; inputs, then every production dependency's archive and native inputs,
;; merged by the build's own merge with no `extern` metadata inputs.
(define (metadata-native-link
  [root-path : (& str)]
  [manifest : (& load.CompilerPkgManifest)]
  [dep-inputs : (& build_run_core.SourceToolLinkInputs)]
  [complete : bool]
  [target : be_state.CompilerBackendTarget]) : json.Json
  (let
    [inputs : build_run_core.SourceToolLinkInputs
      (build.build-package-effective-link-inputs
        (&
          (build_run_core.build-package-manifest-link-inputs
            (& manifest.link)
            (& (load.compiler-load-dirname (string.copy root-path)))
            (&
              (build_run_core.build-package-link-owner
                (& manifest.name)
                root-path))
            (be_state.clone-compiler-backend-target (& target))))
        (& (build_run_core.source-tool-link-inputs-empty))
        dep-inputs)]
    [origins : build_run_core.SourceToolLinkOrigins
      (build_run_core.source-tool-link-inputs-origins (& inputs))]
    [entries : jvec.Vec (jvec.new)]
    [record : jmvec.Vec (jmvec.new)]
    (for [index (iterator.range 0 (process.args-count origins.kinds))]
      (let
        [entry : jmvec.Vec (jmvec.new)]
        (put!
          (&mut entry)
          "kind"
          (json-text (& (process.args-ref origins.kinds index))))
        (put!
          (&mut entry)
          "value"
          (json-text (& (process.args-ref origins.values index))))
        (put!
          (&mut entry)
          "declared_by"
          (json-text (& (process.args-ref origins.declared-by index))))
        (jvec.push-ref! (&mut entries) (json-object entry))))
    (put! (&mut record) "scope" (json.JsonString "manifest"))
    (put! (&mut record) "complete" (json.JsonBool complete))
    (put! (&mut record) "entries" (json-array entries))
    (put!
      (&mut record)
      "linker_args"
      (metadata-args
        (match target
          [(Linux)
            (build_run_core.source-tool-link-inputs-linux-args (& inputs))]
          [(Windows)
            (build_run_core.source-tool-link-inputs-windows-args (& inputs))])))
    (json-object record)))

;; Add the package an edge reaches unless an earlier edge added it.
(define (metadata-add-package!
  [packages : (&mut jvec.Vec)]
  [seen : (&mut svec.Vec)]
  [edge : (& tree.TreeEdge)]
  [availability : (& str)]
  [nodes : (& build.BuildPackageGraphNodeVec)]
  [profile : (& pkg_profile.PackageProfile)]
  [target : be_state.CompilerBackendTarget]) : unit
  (let
    [id : String (metadata-package-id edge)]
    (unless
      (svec.contains? seen (& id))
      (jvec.push-ref!
        packages
        (metadata-package
          (& id)
          (& edge.remote)
          (& edge.commit)
          availability
          (& edge.manifest-path)
          nodes
          profile
          target))
      (svec.push-ref! seen id))))

;; The document, or `failed` after a printed graph or link failure. The graph
;; is built first; every package record takes the manifest it admitted.
(define (metadata-document
  [query : (& query tree.TreeQuery)]
  [resolved : (& load.ResolvedCompilerConfig)]
  [force-source? : bool]
  [failed : (&mut bool)]) : json.Json
  (let
    [profile : pkg_profile.PackageProfile
      (pkg_profile.clone-package-profile (& resolved.values.profile))]
    [target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target
        (target_cfg.clone-compiler-target-cfg (& resolved.values.target)))]
    [all : (& query tree_edges.Vec) (& query.edges)]
    [edges : (& query (__tl_dyn-array tree.TreeEdge)) (tree_edges.slots all)]
    [deps : (& query load.CompilerPkgDepList) (& query.manifest.deps.ordered)]
    [settings : config.ConfigOutput
      (config.ConfigOutput true (jvec.new) (jvec.new))]
    [packages : jvec.Vec (jvec.new)]
    [edge-records : jvec.Vec (jvec.new)]
    [seen : svec.Vec (svec.new)]
    [complete : bool true]
    [document : jmvec.Vec (jmvec.new)]
    [graph : build.BuildPackageGraphState
      (match (metadata-graph (string.copy (& query.path)) all deps)
        [(Ok graph) graph]
        [(Err failure)
          (build.build-package-print-failure failure)
          (set! (deref failed) true)
          (return (json.JsonNull))])]
    [dep-inputs : build_run_core.SourceToolLinkInputs
      (match (build.build-package-graph-link-inputs
        force-source?
        true
        (& graph.order)
        (pkg_profile.clone-package-profile (& profile))
        (be_state.clone-compiler-backend-target (& target)))
        [(Ok inputs) inputs]
        [(Err failure)
          (build.build-package-print-failure failure)
          (set! (deref failed) true)
          (return (json.JsonNull))])]
    [nodes : build.BuildPackageGraphNodeVec
      (build.build-package-graph-node-vec-push
        graph.order
        (&
          (build.BuildPackageGraphNode
            (string.copy (& query.path))
            (load.clone-compiler-pkg-manifest (& query.manifest))
            (build.BuildPackageSourceProvenance.Local)
            true)))]
    (config.config-emit-values (&mut settings) resolved)
    (jvec.push-ref!
      (&mut packages)
      (metadata-package
        "root"
        ""
        ""
        "available"
        (& query.path)
        (& nodes)
        (& profile)
        (be_state.clone-compiler-backend-target (& target))))
    ;; The first edge that is not omitted decides a package's availability;
    ;; every such edge to one identity resolves the same way.
    (for [index (iterator.range 0 (tree_edges.len all))]
      (let
        [edge : (& query tree.TreeEdge) (& (array-ref edges index))]
        [dep : load.CompilerPkgDep (load.compiler-pkg-dep-list-at deps index)]
        (jvec.push-ref!
          (&mut edge-records)
          (metadata-edge edge (& dep) (& query.target)))
        (when
          (and
            (package_dep_core.package-dep-active?
              (& dep.activation)
              (package_dep_core.PackageDepContext.NormalContext)
              (& query.target))
            (not (string.eq (& edge.status) "active")))
          (set! complete false))
        (unless
          (string.is-string-prefix-at (& edge.status) "omitted: " 0)
          (metadata-add-package!
            (&mut packages)
            (&mut seen)
            edge
            (&
              (if (string.eq (& edge.status) "active")
                "available"
                (string.copy (& edge.status))))
            (& nodes)
            (& profile)
            (be_state.clone-compiler-backend-target (& target))))))
    ;; Identities that only omitted edges reach are never opened.
    (for [index (iterator.range 0 (tree_edges.len all))]
      (metadata-add-package!
        (&mut packages)
        (&mut seen)
        (& (array-ref edges index))
        "inactive"
        (& nodes)
        (& profile)
        (be_state.clone-compiler-backend-target (& target))))
    (put! (&mut document) "schema_version" (json.i64->number 1))
    (put! (&mut document) "command" (json.JsonString "metadata"))
    (put!
      (&mut document)
      "target"
      (json.JsonString (string.copy (& query.target))))
    (put! (&mut document) "root" (json.JsonString "root"))
    (put! (&mut document) "config" (json-array settings.settings))
    (put! (&mut document) "packages" (json-array packages))
    (put! (&mut document) "edges" (json-array edge-records))
    (put!
      (&mut document)
      "native_link"
      (metadata-native-link
        (& query.path)
        (& query.manifest)
        (& dep-inputs)
        complete
        target))
    (json-object document)))

;; The test context opens every dependency either context activates; each
;; edge also records its normal activation.
(define (metadata-package-run
  [manifest-path : String]
  [options : cli_option.CliCompileOptions]) : i64
  (match (tree.tree-query
    manifest-path
    (& options)
    (& (package_dep_core.PackageDepContext.TestContext)))
    [(Err) 1]
    [(Ok query)
      (let
        [resolved : load.ResolvedCompilerConfig
          (load.compiler-pkg-resolve-root-config
            (& query.manifest.settings)
            (& (load.compiler-load-dirname (string.copy (& query.path))))
            (& options))]
        [failed : bool query.failed]
        (unless
          (build_run_core.source-tool-validate-package-target-cfg
            (& query.path)
            (& resolved.values))
          (return 1))
        (when failed (return 1))
        (let
          [document : json.Json
            (metadata-document
              (& query)
              (& resolved)
              options.paths.force-dependency-source
              (&mut failed))]
          (cond
            [failed 1]
            [(=
                (events.write-guarded
                  1
                  (& (str_cat.str-cat (json.stringify document) "\n")))
                0)
              0]
            [else
              (events.report-error "metadata: failed to write stdout\n")
              1])))]))

(define (metadata-run-from [idx : i64] [count : i64]) : i64
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "metadata"
        (build_run_core.build-package-cli-options)
        idx
        count)]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "metadata: --manifest-path was provided more than once")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(or
          (string.eq args.name "--profile")
          (string.eq args.name "--release"))
          (cli_option.cli-package-option! (&mut options) (&mut args))
          unit]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "metadata: unknown flag ")]
        [else
          (cli_option.cli-args-fail!
            (&mut args)
            "metadata: accepts no source file; use --manifest-path")]))
    (when args.failed (events.report-error args.error) (return 1))
    (match (load.compiler-load-select-manifest-path manifest-path has-manifest)
      [(CompilerLoadNoPath)
        (build_run_core.source-tool-report-package-diagnostic
          (load.compiler-load-missing-package-manifest-diagnostic
            "could not find typelisp.pkg from '.' or any parent directory"))
        1]
      [(CompilerLoadSomePath path) (metadata-package-run path options)])))