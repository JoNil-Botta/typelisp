(import cli_event_core as events)
(import compiler_driver_core as driver)
(import native_tool_config_core as native_tools)
(import build_run_core)
(import package_dep_core)
(import build_cli_core)
(import test_cli_core)
(import compiler_backend_state as be_state)
(import package_profile_core as pkg_profile)
(import package_policy_core as pkg_policy)

;; doc_cli_core.tl - Selfhost doc command logic.
;;
;; Usage:
;;   typelisp doc input.tl output.md
;;   typelisp doc entry.tl imported.tl output.md
;;   typelisp doc --html input.tl output.html
;;   typelisp doc --html entry.tl imported.tl output.html
;;   typelisp doc --test input.tl
;;   typelisp doc --test --batch inputs.txt
;;   typelisp doc --load input.tl output.md [--stdlib-root <dir>...]
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import package_cache_transaction as cache_tx)
(import stdlib.env)
(import stdlib.process)
(import stdlib.vector)
(import (vector.vector String) as doc_svec)
(import cli_option_core as cli_option)
(import compiler_check_core)
(import compiler_target_cfg_core as target_cfg)
(import doc_render)
(import doc_extract)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import doc_html)
(import doc_local_site)
(import doc_test)
(import doc_expand)
(import compiler_load)
(import compiler_build_identity as build_identity)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_typecheck_core as tc)
(import compiler_intern as ci)
(import package_source_core)
(import package_cache_core)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as doc_path_map)
(import stdlib.string)
(import source_text_core as source_text)
(import sym_i64_env)

(defenum DocMaybeString
  (No)
  (Some String))

(defenum DocTestCliConfig
  (File doc_svec.Vec doc_svec.Vec cli_option.CompilerInvocationPaths bool)
  (Package String bool cli_option.CliCompileOptions))

(defenum ResultDocTestBatchPaths
  (:must-use)
  (Ok doc_svec.Vec)
  (Err String))

(defenum ResultDocTestCliConfig
  (:must-use)
  (Ok DocTestCliConfig)
  (Err String)
  (ReadError String))

(defenum DocDefaultCliConfig
  (Explicit
    doc_svec.Vec
    DocMaybeString
    doc_svec.Vec
    cli_option.CompilerInvocationPaths)
  (Package
    String
    bool
    DocMaybeString
    DocViewer
    bool
    cli_option.CliCompileOptions))

(defenum ResultDocDefaultCliConfig
  (:must-use)
  (Ok DocDefaultCliConfig)
  (Err String))

(define (doc-print-wrote [output-path : String])
  (:cold) : unit
  (cli_option.cli-tool-write-report (str_cat.str-cat "Wrote " output-path "\n")))

(define (doc-fail [message : (& str)] [status : i64]) : i64
  (events.report-error message)
  status)

(define (doc-write-text
  [output-path : (& str)]
  [contents : String]
  [kind : (& str)]
  [package : (& str)])
  (:cold) : i64
  (when
    (and (events.machine?) (fs.path-refers-to-stdout? output-path))
    (when
      (events.enabled?)
      (with-scratch
        (let
          [out : events.EventRecord (events.begin-record "doc-output")]
          (events.string-field (&mut out) "artifact_kind" kind)
          (events.nullable-string-field (&mut out) "package" package)
          (events.string-field (&mut out) "text" (& contents))
          (events.finish-record! out))))
    (return 0))
  (let
    [status : i64
      (io.write-file-status output-path (byte_buf.str-as-bytes (& contents)))]
    (when
      (!= status 0)
      (let
        [message : String
          (cdiag.compiler-diagnostic-tool-message
            (ToolWrite)
            (io.write-file-failure-message output-path status))]
        (unless (events.machine?) (io.panic message))
        (return (doc-fail (& message) 134))))
    (events.artifact! package "any" "" kind output-path true)
    0))

(define (doc-publish
  [output-path : (& str)]
  [contents : String]
  [kind : (& str)]
  [package : (& str)]) : i64
  (let
    [status : i64 (doc-write-text output-path contents kind package)]
    (when (= status 0) (doc-print-wrote (string.copy output-path)))
    status))

(define (doc-generate-file [input-path : String] [output-path : String])
  (:cold) : i64
  (match (doc_extract.doc-extract-file (& input-path))
    [(Err message) (doc-fail (& message) 134)]
    [(Ok docs)
      (doc-publish
        (& output-path)
        (doc_render.doc-render-markdown docs)
        "markdown"
        "")]))

(defenum ResultDocModules
  (:must-use)
  (Ok doc_module_vec.Vec)
  (Err String))

(define (doc-modules-from-inputs
  [paths : (& doc_svec.Vec)]
  [count : i64]
  [relative-root : (& str)])
  (:cold) : ResultDocModules
  (let
    [modules : doc_module_vec.Vec (doc_module_vec.with-capacity count)]
    (for [i (iterator.range 0 count)]
      (let
        [path : String (doc_svec.get paths i "")]
        [docs : doc_extract.DocExtraction
          (try (doc_extract.doc-extract-file (& path)))]
        [label : String
          (if (string.eq relative-root "")
            path
            (compiler_load.compiler-load-root-relative-path relative-root path))]
        (doc_module_vec.push-ref!
          (&mut modules)
          (doc_render.DocModule.Module label docs))))
    (Ok modules)))

(define (doc-path-set-new)
  (:cold) : doc_path_map.Map
  (doc_path_map.with-capacity 64))

(defenum ResultDocModulesAdded
  (:must-use)
  (Ok)
  (Err String))

(define (doc-extract-loaded-file [path : (& str)])
  (:cold) : doc_extract.ResultDocExtraction
  (match (compiler_load.compiler-load-canonical-source path)
    [(or (CanonicalDisk text) (CanonicalEmbedded text))
      (Ok (doc_extract.doc-extract-source text))]
    [(CanonicalUnavailable error)
      (Err
        (cdiag.compiler-diagnostic-render-tool-source
          (&
            (cdiag.compiler-diagnostic-load
              SourceRead
              (cdiag.compiler-diagnostic-at-start
                (string.copy path)
                (str_cat.str-cat
                  "doc: cannot read resolved source: "
                  (io.error-message error)))))))]))

(define (doc-modules-from-paths-into
  [paths : ast.AstDeclPathList]
  [seen : (&mut seen doc_path_map.Map)]
  [modules : (&mut modules doc_module_vec.Vec)])
  (:cold) : ResultDocModulesAdded
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) Ok]
    [(Cons path rest)
      (when
        (doc_path_map.insert-if-absent-ref! seen (string.copy (& path)) 1)
        (let
          [docs : doc_extract.DocExtraction
            (try (doc-extract-loaded-file (& path)))]
          (doc_module_vec.push-ref!
            modules
            (doc_render.DocModule.Module path docs))))
      (doc-modules-from-paths-into rest seen modules)]))

(define (doc-modules-from-paths [paths : ast.AstDeclPathList])
  (:cold) : ResultDocModules
  (let
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    [seen : doc_path_map.Map (doc-path-set-new)]
    (match (doc-modules-from-paths-into paths (&mut seen) (&mut modules))
      [(Ok) (Ok modules)]
      [(Err message) (Err message)])))

(define (doc-generated-modules-from-source-paths
  [load-state : (& compiler_load.CompilerLoadSessionState)]
  [job-state : tc.TcJobState]
  [pools : ast.AstNodePoolContext]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : (& doc_svec.Vec)])
  (:cold) : doc_expand.ResultDocSourceExpansion
  (let
    [seen : doc_path_map.Map (doc-path-set-new)]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    (while true
      (match (ast.ast-decl-path-list-step paths)
        [(Nil) (break)]
        [(Cons path rest)
          (when
            (doc_path_map.insert-if-absent-ref!
              (&mut seen)
              (string.copy (& path))
              1)
            (let
              [docs : doc_extract.DocExtraction
                (match (doc-extract-loaded-file path)
                  [(Ok docs) docs]
                  [(Err message) (return (Err (ReadError message)))])]
              [generated
                (try
                  (doc_expand.doc-expanded-generated-modules-from-source-docs-with-state-and-pools
                    load-state
                    job-state
                    path
                    docs
                    stdlib-roots
                    pools))]
              (for [module (doc_module_vec.view (& generated))]
                (doc_module_vec.push-ref!
                  (&mut modules)
                  (doc_render.doc-module-copy module)))))
          (set! paths rest)]))
    (Ok modules)))

(define (doc-render-loaded-markdown
  [input-path : String]
  [paths : ast.AstDeclPathList]
  [generated-modules : doc_module_vec.Vec])
  (:cold) : doc_extract.ResultDocText
  (let
    [modules : doc_module_vec.Vec
      (try
        (doc-modules-from-paths (ast.ast-decl-root-path-cons input-path paths)))]
    (for [module (doc_module_vec.view (& generated-modules))]
      (doc_module_vec.push-ref!
        (&mut modules)
        (doc_render.doc-module-copy module)))
    (let
      [all-modules : doc_module_vec.Vec
        (try (doc_render.doc-module-list-consolidate (& modules)))]
      (Ok
        (if (> (doc_module_vec.len (& all-modules)) 1)
          (doc_render.doc-render-module-graph-markdown all-modules)
          (doc_render.doc-render-markdown
            (doc_render.doc-module-docs
              (doc_render.doc-module-list-ref (& all-modules) 0))))))))

;; Compilation may elide unused dotted imports after reading their surfaces.
;; Documentation graphs instead describe the source's complete explicit import
;; closure, so temporarily make this loader session eager and restore its prior
;; mode before rendering or reporting a diagnostic.
(define (doc-load-file-with-all-import-paths
  [load-state : (& compiler_load.CompilerLoadSessionState)]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState]
  [input-path : (& input-path str)]
  [stdlib-roots : (& doc_svec.Vec)])
  (:cold) : compiler_load.ResultCompilerLoadWithPaths
  (compiler_load.compiler-load-session-state-use-with-intern-state!
    load-state
    intern-state)
  (let
    [intern-state : ci.InternCompatState
      (compiler_load.compiler-load-session-state-interns load-state)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (ci.intern-compat-state-install! intern-state)
    (let
      [lazy-mode : bool
        (compiler_load.compiler-load-session-state-lazy-import-mode-enabled?
          (& load-state))]
      [_eager : unit
        (compiler_load.compiler-load-session-state-lazy-import-mode-set-enabled!
          (compiler_load.compiler-load-serial-test-session-state)
          false)]
      [loaded : compiler_load.ResultCompilerLoadWithPaths
        (compiler_load.compiler-load-file-with-paths-and-roots-cfg-with-pools
          (compiler_load.compiler-load-serial-test-session-state)
          input-path
          (sym_i64_env.sym-i64-empty)
          stdlib-roots
          (compiler_check_core.compiler-check-language-cfgs)
          pools)]
      [_publish : unit
        (begin
          ;; The stateful loader extends the explicit segmented context. Do not
          ;; overwrite it with the stale compatibility-global view on return;
          ;; publish the completed owner for the remaining legacy readers.
          (unsafe
            (ast.ast-node-pool-context-install! pools))
          (ci.intern-compat-state-capture-from-globals! (&mut intern-state)))]
      [_restore : unit
        (compiler_load.compiler-load-session-state-lazy-import-mode-set-enabled!
          (compiler_load.compiler-load-serial-test-session-state)
          lazy-mode)]
      loaded)))

(define (doc-generate-loaded-file
  [input-path : String]
  [output-path : String]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : i64
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    [job-state : tc.TcJobState (tc.tc-serial-job-state)]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    (match (doc-load-file-with-all-import-paths
      load-state
      pools
      intern-state
      input-path
      stdlib-roots)
      [(Ok decls paths _ _)
        (match (doc-generated-modules-from-source-paths
          load-state
          job-state
          pools
          (ast.ast-decl-root-path-cons
            (string.copy (& input-path))
            (ast.clone-ast-decl-path-list paths))
          stdlib-roots)
          [(Ok source-generated-modules)
            (let
              ;; Expansion from public source docs is authoritative and errors
              ;; above fail the command. Loaded graph expansion is best-effort:
              ;; synthetic graph docs can combine helper declarations from many
              ;; modules in ways normal source builds never do.
              [expand-interns : ci.InternCompatState
                (compiler_load.compiler-load-session-state-interns load-state)]
              [generated-modules : doc_module_vec.Vec
                (match (doc_expand.doc-expanded-generated-modules-from-loaded-decls-with-state-and-pools-and-intern-state
                  load-state
                  job-state
                  decls
                  (ast.clone-ast-decl-path-list paths)
                  stdlib-roots
                  pools
                  expand-interns)
                  [(Ok modules) modules]
                  [(Err _) (doc_module_vec.new)])]
              (match (doc-render-loaded-markdown
                input-path
                paths
                (doc_render.doc-module-list-append
                  generated-modules
                  source-generated-modules))
                [(Ok markdown)
                  (doc-publish (& output-path) markdown "markdown" "")]
                [(Err message) (doc-fail (& message) 1)]))]
          [(Err error)
            (match error
              [(ReadError message) (events.report-error message)]
              [(ExpansionError failure)
                (if (events.machine?)
                  (let
                    [diag : cdiag.CompilerDiagnostic
                      (cdiag.compiler-diagnostic-with-fallback-path
                        (deref failure.diagnostic)
                        (string.copy (& failure.path)))]
                    (doc_test.doc-example-emit-diagnostic!
                      (& failure.path)
                      (& failure.source)
                      (& diag)))
                  (io.print-error
                    (cdiag.compiler-diagnostic-render-tool-source
                      (deref failure.diagnostic))))])
            1])]
      [(Err diag)
        (if (events.machine?)
          (driver.compiler-driver-report-source-diagnostic (deref diag))
          (io.print-error
            (cdiag.compiler-diagnostic-render-tool-source (deref diag))))
        1])))

(define (doc-ensure-directory [path : String])
  (:cold) : bool
  (match (fs.try-mkdir-if-missing (& path))
    [(OkIoUnit) true]
    [(ErrIoUnit error)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolWrite)
          (str_cat.str-cat
            "doc: cannot create output directory '"
            path
            "': "
            (io.error-message error)
            "\n")))
      false]))

(define (doc-graphical-session-origin) : String
  (cfg
    windows
    (let
      [session : String (env.var-value "SESSIONNAME")]
      (cond
        [(not (string.eq (env.var-value "WT_SESSION") "")) "WT_SESSION"]
        [(and (not (string.eq session "")) (not (string.eq session "Services")))
          "SESSIONNAME"]
        [else ""]))
    (cond
      [(not (string.eq (env.var-value "DISPLAY") "")) "DISPLAY"]
      [(not (string.eq (env.var-value "WAYLAND_DISPLAY") "")) "WAYLAND_DISPLAY"]
      [else ""])))

(defenum DocViewer
  (NoOpen)
  (NoGraphicalSession)
  (OpenWith process.ProcessCommand String String))

(define (doc-capture-viewer [open? : bool] [cwd : (& str)]) : DocViewer
  (if open?
    (let
      [session : String (doc-graphical-session-origin)]
      (if (string.eq session "")
        NoGraphicalSession
        (let
          [program : native_tools.CompilerHostSetting
            (match (env.get "TYPELISP_DOC_OPEN_PROGRAM")
              [(EnvSomeString value)
                (native_tools.CompilerHostSetting
                  value
                  "TYPELISP_DOC_OPEN_PROGRAM")]
              [(EnvNoString)
                (native_tools.CompilerHostSetting
                  (cfg windows "explorer.exe" "xdg-open")
                  "host default")])]
          [command : process.ProcessCommand
            (process.command-with-cwd
              (native_tools.source-tool-captured-command
                program.value
                cwd
                (& (env.path-list "PATH")))
              (string.copy cwd))]
          (OpenWith command program.origin session))))
    NoOpen))

(define (doc-open-result!
  [index-path : (& str)]
  [display-path : (& str)]
  [state : (& str)]
  [message : (& str)]
  [exit-code : i64]
  [detail : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "doc-open")]
        (events.string-field (&mut out) "path" index-path)
        (events.string-field (&mut out) "state" state)
        (events.field (&mut out) "exit_code")
        (events.append
          (&mut out)
          (if (< exit-code 0)
            "null"
            (string.int->string exit-code)))
        (events.nullable-string-field (&mut out) "message" detail)
        (events.finish-record! out))))
  (cli_option.cli-tool-write-report
    (str_cat.str-cat (string.copy message) (string.copy display-path) "\n")))

(define (doc-open-generated-index
  [index-path : (& str)]
  [display-path : (& str)]
  [viewer : DocViewer])
  (:cold) : unit
  (match viewer
    [(NoOpen) unit]
    [(NoGraphicalSession)
      (doc-open-result!
        index-path
        display-path
        "skipped"
        "Open skipped; generated index: "
        -1
        "no graphical session")]
    [(OpenWith program _ _)
      (match (process.run
        (process.command-with-args
          program
          (process.args-single (string.copy index-path))))
        [(OkProcessOutput output)
          (let
            [status : i64 (process.output-status (& output))]
            (if (= status 0)
              (doc-open-result!
                index-path
                display-path
                "opened"
                "Opened "
                status
                "")
              (doc-open-result!
                index-path
                display-path
                "failed"
                "Open failed; generated index: "
                status
                "")))]
        [(ErrProcessOutput error)
          (doc-open-result!
            index-path
            display-path
            "failed"
            "Open failed; generated index: "
            -1
            (& (process.error-message error)))])]))

;: Implicit discovery can return an absolute ancestor path. Spell the index
;: relative to the current directory in status messages.
(define (doc-package-index-display-path
  [index-path : (& str)]
  [relative-index-path : (& str)]
  [manifest-dir : (& str)]
  [has-manifest : bool]
  [cwd : (& str)]) : String
  (if (or has-manifest (not (fs.path-absolute? index-path)))
    (string.copy index-path)
    (let
      [root : String (fs.path-normalize manifest-dir)]
      [suffix : String
        (compiler_load.compiler-load-root-relative-path (& root) cwd)]
      [prefix : String "."]
      (unless
        (string.eq suffix root)
        (when (fs.path-absolute? (& suffix)) (return (string.copy index-path)))
        (set! prefix "../")
        (for [i (iterator.range 0 (string.string-length (& suffix)))]
          (when
            (= (string.string-ref (& suffix) i) '/')
            (set! prefix (str_cat.str-cat prefix "../")))))
      (fs.path-join (& prefix) relative-index-path))))

(defstruct DocSiteFiles
  (dir String)
  (package String)
  (identity String)
  (search String)
  (index String))

(defenum ResultDocSiteFiles
  (:must-use)
  (Ok DocSiteFiles doc_module_vec.Vec)
  (Err i64))

;; Render one package site in memory; nothing is written here.
(define (doc-site-files
  [dir : String]
  [manifest-path : (& str)]
  [manifest-dir : (& str)]
  [sources : (& doc_svec.Vec)]
  [manifest : (& compiler_load.CompilerPkgManifest)]
  [package-identity : String]
  [sites : (& sites (__tl_dyn-array doc_html.DocDepSite))])
  (:cold) : ResultDocSiteFiles
  (match (package_source_core.package-source-files-digest
    manifest-path
    manifest-dir
    sources)
    [(Err message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolRead)
          (str_cat.str-cat
            "doc: "
            (package_source_core.package-source-render-digest-failure message)
            "\n")))
      (Err 1)]
    [(Ok source-digest)
      (let
        [compiler-identity : String
          (string.copy (& build_identity.compiler-build-git-hash))]
        [source-identity : String
          (doc_local_site.doc-local-site-source-identity source-digest)]
        [modules : doc_module_vec.Vec
          (match (doc-modules-from-inputs
            sources
            (doc_svec.len sources)
            (& (compiler_load.compiler-load-normalize-path manifest-dir)))
            [(Ok modules) modules]
            [(Err message) (return (Err (doc-fail (& message) 134)))])]
        (Ok
          (DocSiteFiles
            dir
            (string.copy (& manifest.name))
            (string.copy (& package-identity))
            (doc_local_site.doc-local-site-search-index
              (& compiler-identity)
              (& source-identity)
              (& package-identity)
              (& modules)
              sites)
            (doc_local_site.doc-local-site-render-index
              (& manifest.name)
              compiler-identity
              source-identity
              package-identity
              (& modules)
              sites))
          modules))]))

(define (doc-write-site-files [files : (& files DocSiteFiles)]) : i64
  (unless (doc-ensure-directory (string.copy (& files.dir))) (return 1))
  (let
    [status : i64
      (doc-write-text
        (& (fs.path-join (& files.dir) "typelisp-docs.css"))
        (doc_local_site.doc-local-site-css)
        "css"
        (& files.package))]
    (unless (= status 0) (return status)))
  (let
    [status : i64
      (doc-write-text
        (& (fs.path-join (& files.dir) "typelisp-docs.js"))
        (doc_local_site.doc-local-site-search-client)
        "javascript"
        (& files.package))]
    (unless (= status 0) (return status)))
  (let
    [status : i64
      (doc-write-text
        (& (fs.path-join (& files.dir) "typelisp-docs-search-index.js"))
        (string.copy (& files.search))
        "search-index"
        (& files.package))]
    (unless (= status 0) (return status)))
  (doc-write-text
    (& (fs.path-join (& files.dir) "index.html"))
    (string.copy (& files.index))
    "html"
    (& files.package)))

;; A dependency directory is named by its identity, so an existing index there
;; for another identity is foreign output that doc must not mix with its own.
(define (doc-site-identity-conflict? [files : (& files DocSiteFiles)]) : bool
  (let
    [index-path : String (fs.path-join (& files.dir) "index.html")]
    (match (fs.try-file-kind-no-follow (& index-path))
      [(ErrFsFileKind _) false]
      [(OkFsFileKind _)
        (let
          [expected : String
            (str_cat.str-cat
              "<meta name=\"typelisp-package-identity\" content=\""
              (doc_html.doc-html-escape (& files.identity))
              "\">")]
          (when
            (match (io.try-read-file (& index-path))
              [(OkIoBytes contents)
                (string.contains (& (byte_buf.to-string contents)) (& expected))]
              [(ErrIoBytes _) false])
            (return false))
          (events.report-error
            (cdiag.compiler-diagnostic-tool-message
              (ToolWrite)
              (str_cat.str-cat
                "doc: '"
                index-path
                "' holds documentation for another package identity than '"
                (string.copy (& files.identity))
                "'; nothing was published\n")))
          true)])))

(define (doc-report-build-failure
  [failure : build_cli_core.BuildPackageFailure])
  (:cold) : i64
  (match failure
    [(OperationalFailure message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message))]
    [_ (build_cli_core.build-package-print-failure failure)])
  1)

(defstruct DocDepSites
  (sites (__tl_dyn-array doc_html.DocDepSite))
  (files (__tl_dyn-array DocSiteFiles)))

(defenum ResultDocDepSites
  (:must-use)
  (Ok DocDepSites)
  (Err i64))

;; Renders the site of one dependency graph node, reached by `aliases`;
;; `declared` is the first declaration that names the node.
(define (doc-push-dep-site!
  [out : (&mut DocDepSites)]
  [node : build_cli_core.BuildPackageGraphNode]
  [declared : compiler_load.CompilerPkgDep]
  [aliases : doc_svec.Vec]
  [output-dir : (& str)])
  (:cold) : i64
  (let
    [dep-dir : String
      (compiler_load.compiler-load-dirname (& node.manifest-path))]
    [identity : String
      (doc_local_site.doc-local-site-dependency-identity
        (& node.manifest.name)
        (& node.manifest.version)
        (&
          (match node.provenance
            [(Local) (string.concat3-borrowed "path:" (& declared.path) "")]
            [(Fetched _ checkout _)
              (match (package_cache_core.package-cache-observed-key
                (& checkout)
                (& (fs.basename checkout)))
                [(Ok key) (str_cat.str-cat "git:" key.url "#" key.commit)]
                [(Err reason)
                  (return
                    (doc-fail
                      (&
                        (str_cat.str-cat
                          "doc: dependency '"
                          declared.alias
                          "' Git checkout: "
                          reason
                          "\n"))
                      1))])])))]
    [site-dir : String
      (doc_local_site.doc-local-site-dependency-dir
        (& node.manifest.name)
        (& node.manifest.version)
        (& identity))]
    (match (doc-site-files
      (fs.path-join output-dir (& site-dir))
      (& node.manifest-path)
      (& dep-dir)
      (&
        (match (package_source_core.package-source-scan-manifest-for
          "doc"
          (& node.manifest-path)
          (& dep-dir)
          (& node.manifest.entry))
          [(Ok sources) sources]
          [(Err message) (return (doc-fail (& message) 1))]))
      (& node.manifest)
      identity
      (& (doc_html.doc-html-no-dep-sites)))
      [(Ok files modules)
        (for [j (iterator.range 0 (array-length out.files))]
          (when
            (string.eq (& (array-ref out.files j).dir) (& files.dir))
            (return
              (doc-fail
                (&
                  (str_cat.str-cat
                    "doc: dependency sites for '"
                    (string.copy (& (array-ref out.files j).identity))
                    "' and '"
                    files.identity
                    "' share one directory\n"))
                1))))
        (__tl_array-push!
          out.sites
          (doc_html.DocDepSite
            aliases
            (string.copy (& files.identity))
            (str_cat.str-cat site-dir "/index.html" "")
            modules))
        (__tl_array-push! out.files files)
        0]
      [(Err status) status])))

;; Dependency sites from the dependency graph and exact pins that build
;; resolves for the selected target: one per graph node, reached by every
;; alias that names that node.
(define (doc-package-dep-sites
  [cli-options : cli_option.CliCompileOptions]
  [source-set : (& source-set package_source_core.PackageSourceSet)]
  [no-deps? : bool]
  [output-dir : (& str)])
  (:cold) : ResultDocDepSites
  (let
    [manifest-path : String
      (build_cli_core.build-package-normalize-manifest-path
        (string.copy (& source-set.manifest-path)))]
    [root-dir : String (compiler_load.compiler-load-dirname (& manifest-path))]
    [config : compiler_load.ResolvedCompilerConfig
      (compiler_load.compiler-pkg-resolve-root-config
        (& source-set.manifest.settings)
        (& source-set.manifest-dir)
        (& cli-options))]
    [declared : compiler_load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& source-set.manifest.deps)
        (package_dep_core.PackageDepContext.NormalContext)
        (target_cfg.clone-compiler-target-cfg (& config.values.target)))]
    [count : i64 (compiler_load.compiler-pkg-deps-count (& declared))]
    [out : DocDepSites
      (DocDepSites
        (__tl_make-array doc_html.DocDepSite 0)
        (__tl_make-array DocSiteFiles 0))]
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& source-set.manifest-path)
        (& config.values))
      (return (Err 1)))
    (when
      no-deps?
      (for [i (iterator.range 0 count)]
        (let
          [aliases : doc_svec.Vec (doc_svec.new)]
          (doc_svec.push-ref!
            (&mut aliases)
            (compiler_load.compiler-pkg-dep-list-at (& declared.ordered) i).alias)
          (__tl_array-push!
            out.sites
            (doc_html.DocDepSite aliases "" "" (doc_module_vec.new)))))
      (return (Ok out)))
    (let
      [resolved : compiler_load.CompilerPkgManifest
        (match (build_cli_core.build-package-resolve-manifest-deps
          (&mut cli-options.paths)
          (string.copy (& manifest-path))
          (& source-set.manifest)
          (package_dep_core.PackageDepContext.NormalContext)
          (target_cfg.clone-compiler-target-cfg (& config.values.target)))
          [(Ok value) value]
          [(Err failure) (return (Err (doc-report-build-failure failure)))])]
      [graph : build_cli_core.BuildPackageGraph
        (match (build_cli_core.build-package-dependency-graph
          (& cli-options.paths)
          (string.copy (& manifest-path))
          (& declared)
          (& resolved.deps))
          [(Ok value) value]
          [(Err failure) (return (Err (doc-report-build-failure failure)))])]
      [nodes : (__tl_dyn-array i64) (__tl_make-array i64 0)]
      (for [i (iterator.range 0 count)]
        (let
          [dep-manifest-path : String
            (build_cli_core.build-package-dep-manifest-path
              (& root-dir)
              (&
                (compiler_load.compiler-pkg-dep-list-at
                  (& resolved.deps.ordered)
                  i)))]
          [node-index : i64 -1]
          (for [j
            (iterator.range
              0
              (build_cli_core.build-package-graph-node-vec-len (& graph.order)))]
            (let
              [candidate : build_cli_core.BuildPackageGraphNode
                (build_cli_core.build-package-graph-node-vec-at
                  (& graph.order)
                  j)]
              (when
                (string.eq (& candidate.manifest-path) (& dep-manifest-path))
                (set! node-index j))))
          (when
            (< node-index 0)
            (return
              (Err
                (doc-fail
                  (&
                    (str_cat.str-cat
                      "doc: dependency '"
                      (compiler_load.compiler-pkg-dep-list-at
                        (& declared.ordered)
                        i).alias
                      "' is missing from the resolved package graph\n"))
                  1))))
          (__tl_array-push! nodes node-index)))
      (for [i (iterator.range 0 count)]
        (let
          [node-index : i64 (array-ref nodes i)]
          [first : i64 count]
          [aliases : doc_svec.Vec (doc_svec.new)]
          (for [k (iterator.range 0 count)]
            (when
              (= (array-ref nodes k) node-index)
              (when (< k first) (set! first k))
              (doc_svec.push-ref!
                (&mut aliases)
                (compiler_load.compiler-pkg-dep-list-at (& declared.ordered) k).alias)))
          (when
            (= first i)
            (let
              [status : i64
                (doc-push-dep-site!
                  (&mut out)
                  (build_cli_core.build-package-graph-node-vec-at
                    (& graph.order)
                    node-index)
                  (compiler_load.compiler-pkg-dep-list-at
                    (& declared.ordered)
                    i)
                  aliases
                  output-dir)]
              (unless (= status 0) (return (Err status)))))))
      (Ok out))))

;; `--no-deps` drops the dependency sites an earlier run wrote under
;; `<output>/deps`. Only that physical directory below the output root is
;; removed: a link at `deps` is refused, and links inside it are removed as
;; leaves, never followed.
(define (doc-remove-dep-sites [output-dir : (& str)])
  (:cold) : bool
  (let
    [error : String
      (with
        ([root
            (rooted.open-root output-dir rooted.never-cancelled)
            rooted.drop-directory])
        (let
          [opened : rooted.Status (rooted.directory-status (& root))]
          [removed : rooted.Status
            (if (rooted.ok? opened.operation)
              (rooted.remove-entry-tree! (& root) "deps")
              opened)]
          [operation : rooted.Outcome
            (match removed.operation
              [(NotFound) rooted.Ok]
              [_ removed.operation])]
          (cache_tx.status-error
            "remove"
            (rooted.Status operation (rooted.close-directory! (&mut root))))))]
    (or
      (string.eq (& error) "")
      (begin
        (events.report-error
          (cdiag.compiler-diagnostic-tool-message
            (ToolWrite)
            (str_cat.str-cat
              "doc: cannot remove stale dependency docs '"
              (fs.path-join output-dir "deps")
              "': "
              error
              "\n")))
        false))))

(define (doc-generate-package-local-site
  [source-set : (& source-set package_source_core.PackageSourceSet)]
  [viewer : DocViewer]
  [has-manifest : bool]
  [cli-options : cli_option.CliCompileOptions]
  [no-deps? : bool])
  (:cold) : i64
  (let
    [target-dir : String (fs.path-join (& source-set.manifest-dir) "target")]
    [output-dir : String (fs.path-join (& target-dir) "doc")]
    [relative-index-path : String
      (fs.path-join-many "target" "doc" "index.html")]
    [index-path : String
      (fs.path-join (& source-set.manifest-dir) (& relative-index-path))]
    [display-path : String
      (doc-package-index-display-path
        (& index-path)
        (& relative-index-path)
        (& source-set.manifest-dir)
        has-manifest
        (& cli-options.paths.cwd))]
    [deps : DocDepSites
      (match (doc-package-dep-sites
        cli-options
        source-set
        no-deps?
        (& output-dir))
        [(Ok value) value]
        [(Err status) (return status)])]
    [root : DocSiteFiles
      (match (doc-site-files
        (string.copy (& output-dir))
        (& source-set.manifest-path)
        (& source-set.manifest-dir)
        (& source-set.sources)
        (& source-set.manifest)
        (doc_local_site.doc-local-site-package-identity
          (& source-set.manifest.name)
          (& source-set.manifest.version))
        (& deps.sites))
        [(Ok files _) files]
        [(Err status) (return status)])]
    (for [files (& deps.files)]
      (when (doc-site-identity-conflict? files) (return 1)))
    (unless
      (and
        (doc-ensure-directory target-dir)
        (doc-ensure-directory (string.copy (& output-dir)))
        (or
          (= (array-length deps.files) 0)
          (doc-ensure-directory (fs.path-join (& output-dir) "deps")))
        (or (not no-deps?) (doc-remove-dep-sites (& output-dir))))
      (return 1))
    (for [files (& deps.files)]
      (let
        [status : i64 (doc-write-site-files files)]
        (unless (= status 0) (return status))))
    (let
      [status : i64 (doc-write-site-files (& root))]
      (unless (= status 0) (return status)))
    (doc-print-wrote (string.copy (& display-path)))
    (doc-open-generated-index (& index-path) (& display-path) viewer)
    0))

(define (doc-report-package-source-failure
  [failure : package_source_core.PackageSourceFailure]) : i64
  (if (events.machine?)
    (match failure
      [(ManifestFailure diag)
        (driver.compiler-driver-report-source-diagnostic (deref diag))]
      [(DiscoveryFailure message)
        (events.report-error
          (& (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message)))])
    (io.print-error
      (package_source_core.package-source-render-tool-failure failure)))
  1)

(define (doc-generate-package
  [manifest-path : String]
  [has-manifest : bool]
  [output-path : DocMaybeString]
  [viewer : DocViewer]
  [cli-options : cli_option.CliCompileOptions]
  [no-deps? : bool])
  (:cold) : i64
  (match (package_source_core.package-source-discover-diagnostic-for
    "doc"
    manifest-path
    has-manifest)
    [(Err failure) (doc-report-package-source-failure failure)]
    [(Ok source-set)
      (match output-path
        [(Some out)
          (match (doc-modules-from-inputs
            (& source-set.sources)
            (doc_svec.len (& source-set.sources))
            "")
            [(Err message) (doc-fail (& message) 134)]
            [(Ok modules)
              (doc-publish
                (& out)
                (doc_render.doc-render-module-graph-markdown modules)
                "markdown"
                (& source-set.manifest.name))])]
        [(No)
          (doc-generate-package-local-site
            source-set
            viewer
            has-manifest
            cli-options
            no-deps?)])]))

(define (doc-generate-html-file [input-path : String] [output-path : String])
  (:cold) : i64
  (match (doc_extract.doc-read-text (& input-path))
    [(Err message) (doc-fail (& message) 134)]
    [(Ok source)
      (doc-publish
        (& output-path)
        (doc_html.doc-html-render-source input-path source)
        "html"
        "")]))

(define (doc-generate-html-module-graph
  [first-input : i64]
  [last-input : i64]
  [output-path : String])
  (:cold) : i64
  (let
    [paths : doc_svec.Vec (doc_svec.with-capacity (- last-input first-input))]
    (for [index (iterator.range first-input last-input)]
      (doc_svec.push-ref! (&mut paths) (cli_option.cli-argv index)))
    (match (doc-modules-from-inputs (& paths) (doc_svec.len (& paths)) "")
      [(Err message) (doc-fail (& message) 134)]
      [(Ok modules)
        (doc-publish
          (& output-path)
          (doc_html.doc-html-render-module-graph modules)
          "html"
          "")])))

(define (doc-test-file [input-path : String] [stdlib-roots : doc_svec.Vec])
  (:cold) : i64
  (match (doc_extract.doc-read-text (& input-path))
    [(Err message) (doc-fail (& message) 134)]
    [(Ok source)
      (doc-test-print-file-report
        (doc_test.doc-test-run-source-with-roots input-path source stdlib-roots))]))

(define (doc-test-print-file-report [report : doc_test.DocTestRunReport])
  (:cold) : i64
  (let
    [advisories : String (doc_test.doc-test-run-report-advisories (& report))]
    (when
      (> (string.string-length advisories) 0)
      (build_run_core.source-tool-stderr-write advisories))
    (if (doc_test.doc-test-run-report-ok? report)
      (begin
        (cli_option.cli-tool-write-report
          (str_cat.str-cat (doc_test.doc-test-run-report-render report) "\n"))
        0)
      (begin
        (build_run_core.source-tool-stderr-write
          (doc_test.doc-test-run-report-render report))
        1))))

(define (doc-generate-module-graph-from-input-paths [paths : doc_svec.Vec])
  (:cold) : i64
  (let
    [output-path : String (doc_svec.last (& paths) "")]
    (match (doc-modules-from-inputs (& paths) (- (doc_svec.len (& paths)) 1) "")
      [(Err message) (doc-fail (& message) 134)]
      [(Ok modules)
        (doc-publish
          (& output-path)
          (doc_render.doc-render-module-graph-markdown modules)
          "markdown"
          "")])))

(define (doc-test-batch-paths-from-text [text : String])
  (:cold) : doc_svec.Vec
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [paths : doc_svec.Vec (doc_svec.new)]
    (while (< i n)
      (let
        [line-end : i64 (source_text.line-end text i)]
        [line : String (string.substring text i (- line-end i))]
        (if (> (string.string-length line) 0)
          (doc_svec.push-ref! (&mut paths) line)
          unit)
        (set! i (source_text.next-line-start text line-end))))
    paths))

(define (doc-test-batch-paths [list-path : String])
  (:cold) : ResultDocTestBatchPaths
  (match (io.try-read-file (& list-path))
    [(OkIoBytes contents)
      (Ok (doc-test-batch-paths-from-text (byte_buf.to-string contents)))]
    [(ErrIoBytes error)
      (Err
        (str_cat.str-cat
          "doc: failed to read --batch list file: "
          (io.error-message error)))]))

(define (doc-test-config-finish
  [input-paths : doc_svec.Vec]
  [manifest-path : String]
  [has-manifest : bool]
  [options : cli_option.CliCompileOptions]
  [batch-list : DocMaybeString]
  [prefix-stats : bool])
  (:cold) : ResultDocTestCliConfig
  (when
    (and
      (cli_option.cli-package-mode-options? (& options))
      (or
        (not (doc_svec.is-empty? (& input-paths)))
        (match (& batch-list)
          [(Some _) true]
          [_ false])))
    (return (Err (string.copy (& cli_option.cli-package-mode-error)))))
  (match batch-list
    [(Some list-path)
      (if has-manifest
        (Err "doc: cannot combine --batch with --manifest-path")
        (if (not (doc_svec.is-empty? (& input-paths)))
          (Err "doc: cannot combine input paths with --batch")
          (match (doc-test-batch-paths list-path)
            [(Err message) (ReadError message)]
            [(Ok paths)
              (if (doc_svec.is-empty? (& paths))
                (Err "doc: --batch list is empty")
                (let
                  [config : compiler_load.ResolvedCompilerConfig
                    (compiler_load.compiler-resolve-source-config (& options))]
                  (set! options.paths.debug-info config.values.debug)
                  (Ok
                    (File
                      paths
                      config.stdlib-bindings
                      options.paths
                      prefix-stats))))])))]
    [(No)
      (cond
        [prefix-stats (Err "doc: --prefix-cache-stats requires --batch")]
        [(doc_svec.is-empty? (& input-paths))
          (Ok (DocTestCliConfig.Package manifest-path has-manifest options))]
        [has-manifest
          (Err "doc: cannot combine input paths with --manifest-path")]
        [else
          (let
            [config : compiler_load.ResolvedCompilerConfig
              (compiler_load.compiler-resolve-source-config (& options))]
            (set! options.paths.debug-info config.values.debug)
            (Ok
              (File
                input-paths
                config.stdlib-bindings
                options.paths
                prefix-stats)))])]))

(define (doc-test-cli-options) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --max-errors <n> --manifest-path <file> --batch <file> --prefix-cache-stats"
    (cli_option.cli-package-options)))

(define (doc-default-cli-options) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --max-errors <n> -o <out.md> --manifest-path <file> --open --no-deps"
    (cli_option.cli-package-options)))

(define (doc-test-config-from [base : i64] [count : i64])
  (:cold) : ResultDocTestCliConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args "doc" (doc-test-cli-options) (+ base 1) count)]
    [input-paths : doc_svec.Vec (doc_svec.new)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [batch-list : DocMaybeString (No)]
    [prefix-stats : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "doc: duplicate --manifest-path")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(string.eq args.name "--batch")
          (match batch-list
            [(Some _)
              (cli_option.cli-args-fail! (&mut args) "doc: duplicate --batch")]
            [(No) (set! batch-list (Some (cli_option.cli-args-value (& args))))])]
        [(string.eq args.name "--prefix-cache-stats") (set! prefix-stats true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "doc: unknown flag ")]
        [else
          (doc_svec.push-ref! (&mut input-paths) (string.copy (& args.arg)))]))
    (driver.compiler-driver-use-error-limit! options.paths.max-errors)
    (if args.failed
      (Err args.error)
      (doc-test-config-finish
        input-paths
        manifest-path
        has-manifest
        options
        batch-list
        prefix-stats))))

(define (doc-test-files-from
  [input-paths : (& input-paths doc_svec.Vec)]
  [stdlib-roots : doc_svec.Vec]
  [print-headers : bool]
  [status : i64])
  (:cold) : i64
  (for [index (iterator.range 0 (doc_svec.len (& input-paths)))]
    (let
      [input-path : String (doc_svec.get (& input-paths) index "")]
      [file-status : i64
        (begin
          (if print-headers
            (cli_option.cli-tool-write-report
              (string.concat3-borrowed "--- " input-path "\n"))
            unit)
          (doc-test-file input-path (doc_svec.clone-vec stdlib-roots)))]
      (set!
        status
        (if (= status 0)
          file-status
          status))))
  status)

(define (doc-test-files
  [input-paths : (& input-paths doc_svec.Vec)]
  [stdlib-roots : doc_svec.Vec]
  [print-headers : bool]
  [status : i64])
  (:cold) : i64
  (doc-test-files-from input-paths stdlib-roots print-headers status))

(define (doc-test-package-files-from
  [input-paths : doc_svec.Vec]
  [stdlib-roots : doc_svec.Vec]
  [execution : (& doc_test.DocTestExecution)]
  [status : i64])
  (:cold) : i64
  (for [index (iterator.range 0 (doc_svec.len (& input-paths)))]
    (let
      [input-path : String (doc_svec.get (& input-paths) index "")]
      [file-status : i64
        (begin
          (cli_option.cli-tool-write-report
            (str_cat.str-cat "--- " (string.copy (& input-path)) "\n"))
          (doc-test-print-file-report
            (doc_test.doc-test-run-package-file-with-roots
              input-path
              (doc_svec.clone-vec (& stdlib-roots))
              execution)))]
      (set!
        status
        (if (= status 0)
          file-status
          status))))
  status)

(defenum ResultDocTestPackageInputs
  (:must-use)
  (Ok
    build_run_core.SourceToolLinkInputs
    compiler_load.CompilerPkgDeps
    (__tl_dyn-array compiler_load.CompilerPackageManifestInput))
  (Err build_cli_core.BuildPackageFailure))

(define (doc-test-package-link-inputs
  [paths : (&mut cli_option.CompilerInvocationPaths)]
  [manifest-path : (& str)]
  [manifest : compiler_load.CompilerPkgManifest]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : ResultDocTestPackageInputs
  (let
    [path : String
      (build_cli_core.build-package-normalize-manifest-path
        (string.copy manifest-path))]
    [manifest-inputs : build_run_core.SourceToolLinkInputs
      (build_cli_core.build-package-manifest-link-inputs
        (& manifest.link)
        (& (compiler_load.compiler-load-dirname (string.copy (& path))))
        (& (build_cli_core.build-package-link-owner (& manifest.name) (& path)))
        target)]
    ;; Doctests compile in the test-validation context.
    [declared-deps : compiler_load.CompilerPkgDeps
      (build_run_core.source-tool-package-deps-view
        (& manifest.deps)
        (package_dep_core.PackageDepContext.TestContext)
        (build_run_core.source-tool-backend-target-cfg
          (be_state.clone-compiler-backend-target (& target))))]
    ;; The dependency worker already resolved and maintained the lock under
    ;; the requested policy; this pass reads that lock.
    [_policy : unit
      (set!
        paths.package-policy
        (pkg_policy.package-policy-after-worker (& paths.package-policy)))]
    [resolved
      (try
        (build_cli_core.build-package-resolve-manifest-deps
          paths
          (string.copy (& path))
          manifest
          (package_dep_core.PackageDepContext.TestContext)
          (build_run_core.source-tool-backend-target-cfg
            (be_state.clone-compiler-backend-target (& target)))))]
    [graph
      (try
        (build_cli_core.build-package-dependency-graph
          paths
          (string.copy (& path))
          (& declared-deps)
          (& resolved.deps)))]
    [inputs
      (build_cli_core.build-package-graph-manifest-inputs
        (& path)
        (& resolved)
        (& graph.order))]
    [dep-inputs
      (try
        (build_cli_core.build-package-graph-link-inputs
          paths.force-dependency-source
          false
          graph.order
          profile
          target))]
    (Ok
      (build_run_core.source-tool-link-inputs-merge-with
        manifest-inputs
        dep-inputs
        false)
      resolved.deps
      inputs)))

;; `typelisp test` package harnesses link the same inputs (#9744).
(define (doc-test-package-link-inputs-for-test
  [paths : cli_option.CompilerInvocationPaths]
  [manifest-path : String]
  [manifest : compiler_load.CompilerPkgManifest]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : test_cli_core.ResultTlTestPackageLinkInputs
  (match (doc-test-package-link-inputs
    (&mut paths)
    (& manifest-path)
    manifest
    profile
    target)
    [(Err failure)
      (doc-report-build-failure failure)
      (test_cli_core.ResultTlTestPackageLinkInputs.Failed)]
    [(Ok link-inputs _ _)
      (test_cli_core.ResultTlTestPackageLinkInputs.Ok link-inputs)]))

(define (doc-test-package
  [manifest-path : String]
  [has-manifest : bool]
  [cli-options : cli_option.CliCompileOptions])
  (:cold) : i64
  (match (package_source_core.package-source-discover-diagnostic-for
    "doc"
    manifest-path
    has-manifest)
    [(Err failure) (doc-report-package-source-failure failure)]
    [(Ok source-set)
      (let
        [resolved : compiler_load.ResolvedCompilerConfig
          (compiler_load.compiler-pkg-resolve-root-config
            (& source-set.manifest.settings)
            (& source-set.manifest-dir)
            (& cli-options))]
        (unless
          (build_run_core.source-tool-validate-package-target-cfg
            (& source-set.manifest-path)
            (& resolved.values))
          (return 1))
        (set! cli-options.paths.debug-info resolved.values.debug)
        (compiler_load.compiler-command-session-finish
          (compiler_load.compiler-command-session-enter-with-manifests
            (& cli-options.paths)
            (compiler_load.compiler-package-acquire-local-manifests
              (& source-set.manifest-path)
              (& source-set.manifest)))
          (doc-test-package-sources source-set cli-options resolved)))]))

(define (doc-test-package-sources
  [source-set : package_source_core.PackageSourceSet]
  [cli-options : cli_option.CliCompileOptions]
  [resolved : compiler_load.ResolvedCompilerConfig]) : i64
  (let
    [options : compiler_load.ResolvedCompilerValues resolved.values]
    (match (build_run_core.source-tool-build-package-deps-only!
      (& source-set.manifest-path)
      (target_cfg.clone-compiler-target-cfg (& options.target))
      (package_dep_core.PackageDepContext.TestContext)
      (& cli-options)
      (& source-set.manifest))
      [(Err failure)
        (build_run_core.source-tool-report-dependency-worker-failure failure)]
      [(Ok)
        (let
          [name : String (string.copy (& source-set.manifest.name))]
          [backend-target : be_state.CompilerBackendTarget
            (build_run_core.source-tool-backend-target
              (target_cfg.clone-compiler-target-cfg (& options.target)))]
          (match (doc-test-package-link-inputs
            (&mut cli-options.paths)
            (& source-set.manifest-path)
            source-set.manifest
            (pkg_profile.clone-package-profile (& options.profile))
            (be_state.clone-compiler-backend-target (& backend-target)))
            [(Err failure) (doc-report-build-failure failure)]
            [(Ok link-inputs deps manifests)
              (compiler_load.compiler-command-session-finish
                (compiler_load.compiler-command-session-enter-with-manifests
                  (& cli-options.paths)
                  manifests)
                (begin
                  (compiler_load.compiler-load-session-cache-enable!)
                  (compiler_load.compiler-load-session-program-cache-disable!)
                  (compiler_load.compiler-load-session-set-package-profile!
                    (compiler_load.compiler-load-serial-test-session-state)
                    (pkg_profile.clone-package-profile (& options.profile)))
                  (doc-test-package-files-from
                    source-set.sources
                    resolved.stdlib-bindings
                    (&
                      (doc_test.DocTestExecution.Package
                        (doc_test.DocTestPackageRun
                          name
                          source-set.manifest-dir
                          deps
                          options.profile
                          backend-target
                          options.opt-level
                          (build_run_core.source-tool-backend-mode
                            options.backend-mode)
                          (compiler_check_core.compiler-check-package-config
                            (compiler_load.compiler-pkg-graph-cfgs
                              (target_cfg.clone-compiler-target-cfg
                                (& options.target))
                              (& options.cfgs)
                              options.debug)
                            (compiler_load.compiler-pkg-graph-cfgs
                              options.target
                              (& cli-options.cfgs)
                              cli-options.debug)
                            cli-options.stdlib-roots)
                          link-inputs)))
                    0)))]))])))

(define (doc-default-config-finish
  [input-paths : doc_svec.Vec]
  [output-path : DocMaybeString]
  [manifest-path : String]
  [has-manifest : bool]
  [open? : bool]
  [no-deps? : bool]
  [stdlib-roots : doc_svec.Vec]
  [options : cli_option.CliCompileOptions])
  (:cold) : ResultDocDefaultCliConfig
  (cond
    [(not (doc_svec.is-empty? (& input-paths)))
      (cond
        [has-manifest
          (Err "doc: cannot combine input paths with --manifest-path")]
        [open?
          (Err "doc: --open is only valid for package local HTML site output")]
        [no-deps?
          (Err "doc: --no-deps is only valid for package documentation")]
        [else
          (Ok (Explicit input-paths output-path stdlib-roots options.paths))])]
    [else
      (match output-path
        [(Some out)
          (if open?
            (Err "doc: --open requires local HTML site output; omit -o")
            (Ok
              (Package
                manifest-path
                has-manifest
                (Some out)
                NoOpen
                no-deps?
                options)))]
        [(No)
          (Ok
            (Package
              manifest-path
              has-manifest
              (No)
              (doc-capture-viewer open? (& options.paths.cwd))
              no-deps?
              options))])]))

(define (doc-default-config-from [base : i64] [count : i64])
  (:cold) : ResultDocDefaultCliConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args "doc" (doc-default-cli-options) base count)]
    [input-paths : doc_svec.Vec (doc_svec.new)]
    [output-path : DocMaybeString (No)]
    [manifest-path : String ""]
    [open? : bool false]
    [no-deps? : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "-o")
          (match output-path
            [(Some _)
              (cli_option.cli-args-fail! (&mut args) "doc: duplicate -o")]
            [(No)
              (set! output-path (Some (cli_option.cli-args-value (& args))))])]
        ;; An empty --manifest-path value reads as absent, so a later one is
        ;; not a duplicate.
        [(string.eq args.name "--manifest-path")
          (if (not (string.eq manifest-path ""))
            (cli_option.cli-args-fail!
              (&mut args)
              "doc: duplicate --manifest-path")
            (set! manifest-path (cli_option.cli-args-value (& args))))]
        [(string.eq args.name "--open")
          (if open?
            (cli_option.cli-args-fail! (&mut args) "doc: duplicate --open")
            (set! open? true))]
        [(string.eq args.name "--no-deps")
          (if no-deps?
            (cli_option.cli-args-fail! (&mut args) "doc: duplicate --no-deps")
            (set! no-deps? true))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "doc: unknown flag ")]
        [else
          (doc_svec.push-ref! (&mut input-paths) (string.copy (& args.arg)))]))
    (driver.compiler-driver-use-error-limit! options.paths.max-errors)
    (if args.failed
      (Err args.error)
      (let
        [config : compiler_load.ResolvedCompilerConfig
          (compiler_load.compiler-resolve-source-config (& options))]
        (doc-default-config-finish
          input-paths
          output-path
          (string.copy (& manifest-path))
          (not (string.eq manifest-path ""))
          open?
          no-deps?
          config.stdlib-bindings
          options)))))

(define (doc-invalid-args)
  (:cold) : i64
  (events.report-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected input and output paths\n"))
  1)

(define (doc-invalid-load-args)
  (:cold) : i64
  (events.report-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected --load input and output paths\n"))
  1)

(define (doc-invalid-html-args)
  (:cold) : i64
  (events.report-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected --html input and output paths\n"))
  1)

(define (doc-run-explicit-default
  [input-paths : doc_svec.Vec]
  [output-path : DocMaybeString]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : i64
  (match output-path
    [(Some out)
      (if (doc_svec.is-empty? (& input-paths))
        (doc-invalid-args)
        (doc-generate-loaded-file
          (doc_svec.get (& input-paths) 0 "")
          out
          stdlib-roots))]
    [(No)
      (let
        [path-count : i64 (doc_svec.len (& input-paths))]
        (if (= path-count 2)
          (doc-generate-file
            (doc_svec.get (& input-paths) 0 "")
            (doc_svec.get (& input-paths) 1 ""))
          (if (> path-count 2)
            (doc-generate-module-graph-from-input-paths input-paths)
            (doc-invalid-args))))]))

(define (doc-command-kind-load [value : String])
  (:cold) : i64
  (if (or (string.eq value "--load") (string.eq value "load"))
    3
    0))

(define (doc-command-kind-html [value : String])
  (:cold) : i64
  (if (or (string.eq value "--html") (string.eq value "html"))
    2
    (doc-command-kind-load value)))

(define (doc-command-kind [value : String])
  (:cold) : i64
  (if (or (string.eq value "--test") (string.eq value "test"))
    1
    (doc-command-kind-html value)))

(define (doc-message-command-kind) : i64
  (if (< (io.arg-count) 3)
    0
    (let
      [first : String (io.arg 2)]
      (if (string.eq (& first) "--message-format")
        (if (> (io.arg-count) 4)
          (doc-command-kind (io.arg 4))
          0)
        (doc-command-kind first)))))

(define (doc-message-cli-options) : String
  (match (doc-message-command-kind)
    [1 (doc-test-cli-options)]
    [2 ""]
    [3 "--stdlib-root <dir>"]
    [_ (doc-default-cli-options)]))

(define (doc-message-arguments! [count : i64]) : bool
  ;; --load takes the input and output verbatim before it parses any options.
  (cli_option.cli-message-arguments-with-positionals!
    doc-message-cli-options
    2
    count
    (if (= (doc-message-command-kind) 3)
      3
      0)
    false))

;; The doc subcommands below take a `base` offset: `base` is the index of the
;; command-kind argument, so kind-relative arguments are at `base+1`, `base+2`,
(define (doc-test-run-inputs
  [input-paths : doc_svec.Vec]
  [stdlib-roots : doc_svec.Vec]
  [prefix-stats : bool]) : i64
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-disable!)
  (let
    [status : i64
      (begin
        (if prefix-stats
          (tc.tc-prefix-snapshot-cache-clear!)
          unit)
        (doc-test-files
          input-paths
          stdlib-roots
          (> (doc_svec.len (& input-paths)) 1)
          0))]
    (when
      prefix-stats
      (build_run_core.source-tool-stderr-write
        (str_cat.str-cat
          (tc.tc-prefix-snapshot-cache-stats-line "doc-test-batch")
          "\n")))
    status))

;; ... The unified dispatcher passes base=2.
(define (doc-main-test [base : i64] [count : i64])
  (:cold) : i64
  (match (doc-test-config-from base count)
    [(Ok config)
      (match config
        [(File input-paths stdlib-roots paths prefix-stats)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (doc-test-run-inputs input-paths stdlib-roots prefix-stats))]
        [(Package manifest-path has-manifest options)
          (doc-test-package manifest-path has-manifest options)])]
    [(Err message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolUsage)
          (str_cat.str-cat message "\n")))
      1]
    [(ReadError message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolRead)
          (str_cat.str-cat message "\n")))
      1]))

(define (doc-main-html [base : i64] [count : i64])
  (:cold) : i64
  (if (= count (+ base 3))
    (doc-generate-html-file
      (cli_option.cli-argv (+ base 1))
      (cli_option.cli-argv (+ base 2)))
    (if (> count (+ base 3))
      (doc-generate-html-module-graph
        (+ base 1)
        (- count 1)
        (cli_option.cli-argv (- count 1)))
      (doc-invalid-html-args))))

(define (doc-main-load [base : i64] [count : i64])
  (:cold) : i64
  (if (< count (+ base 3))
    (doc-invalid-load-args)
    (let
      [input : String (cli_option.cli-argv (+ base 1))]
      [output : String (cli_option.cli-argv (+ base 2))]
      [args : cli_option.CliArgs
        (cli_option.cli-args "doc" "--stdlib-root <dir>" (+ base 3) count)]
      [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
      (while (cli_option.cli-args-next! (&mut args))
        (unless
          (cli_option.cli-compile-option! (&mut options) (&mut args))
          (cli_option.cli-args-fail-arg! (&mut args) "doc: unknown argument ")))
      (if args.failed
        (begin
          (events.report-error
            (cdiag.compiler-diagnostic-tool-message
              (ToolUsage)
              (str_cat.str-cat args.error "\n")))
          1)
        (let
          [resolved : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& options.paths))
            (doc-generate-loaded-file input output resolved.stdlib-bindings)))))))

(define (doc-main-default [base : i64] [count : i64])
  (:cold) : i64
  (match (doc-default-config-from base count)
    [(Ok config)
      (match config
        [(Explicit input-paths output-path stdlib-roots paths)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& paths))
            (doc-run-explicit-default input-paths output-path stdlib-roots))]
        [(Package
            manifest-path
            has-manifest
            output-path
            viewer
            no-deps?
            options)
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter (& options.paths))
            (doc-generate-package
              manifest-path
              has-manifest
              output-path
              viewer
              options
              no-deps?))])]
    [(Err message)
      (events.report-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolUsage)
          (str_cat.str-cat message "\n")))
      1]))

(define (doc-main-dispatch [kind : i64] [base : i64] [count : i64])
  (:cold) : i64
  (match kind
    [1 (doc-main-test base count)]
    [2 (doc-main-html base count)]
    [3 (doc-main-load base count)]
    [_ (doc-main-default base count)]))

;; Run the `doc` command; `start` is the index of the command-kind argument.
(define (doc-run-from [start : i64] [count : i64])
  (:cold) : i64
  (if (< count (+ start 1))
    (doc-main-default start count)
    (doc-main-dispatch
      (doc-command-kind (cli_option.cli-argv start))
      start
      count)))