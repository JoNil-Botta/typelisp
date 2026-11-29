(import build_run_core)
(import build_cli_core)
(import compiler_ir_types as ir)
(import compiler_backend_state as be_state)
(import package_profile_core as pkg_profile)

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
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.fs)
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
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as doc_path_map)
(import stdlib.string)
(import source_text_core as source_text)
(import sym_i64_env)

(defenum DocMaybeString
  (No)
  (Some String))

(defenum DocTestCliConfig
  (File doc_svec.Vec doc_svec.Vec)
  (Package String bool cli_option.CliCompileOptions))

(defenum ResultDocTestBatchPaths
  (Ok doc_svec.Vec)
  (Err String))

(defenum ResultDocTestCliConfig
  (Ok DocTestCliConfig)
  (Err String)
  (ReadError String))

(define doc-test-prefix-cache-stats : bool
  false)

(defenum DocDefaultCliConfig
  (Explicit doc_svec.Vec DocMaybeString doc_svec.Vec)
  (Package String bool DocMaybeString bool bool))

(defenum ResultDocDefaultCliConfig
  (Ok DocDefaultCliConfig)
  (Err String))

(define (doc-print-wrote [output-path : String])
  (:cold) : unit
  (cli_option.cli-tool-write-report (str_cat.str-cat "Wrote " output-path "\n")))

(define (doc-write-text [output-path : (& output-path str)] [contents : String])
  (:cold) : unit
  (let
    [status : i64
      (io.write-file-status output-path (byte_buf.str-as-bytes (& contents)))]
    (when
      (!= status 0)
      (io.panic
        (cdiag.compiler-diagnostic-tool-message
          (ToolWrite)
          (io.write-file-failure-message output-path status))))))

(define (doc-generate-file [input-path : String] [output-path : String])
  (:cold) : i64
  (let
    [source : String (cli_option.cli-tool-read-source (& input-path))]
    [markdown : String
      (doc_render.doc-render-markdown (doc_extract.doc-extract-source source))]
    (doc-write-text output-path markdown)
    (doc-print-wrote output-path)
    0))

(define (doc-read-modules [idx : i64] [end : i64])
  (:cold) : doc_module_vec.Vec
  (let
    [modules : doc_module_vec.Vec (doc_module_vec.with-capacity (- end idx))]
    (for [i (iterator.range idx end)]
      (doc_module_vec.push-ref!
        (&mut modules)
        (doc_render.DocModule.Module
          (io.arg i)
          (doc_extract.doc-extract-file (io.arg i)))))
    modules))

(define (doc-modules-from-package-sources-from
  [paths : doc_svec.Vec]
  [modules : (&mut modules doc_module_vec.Vec)])
  (:cold) : unit
  (for [index (iterator.range 0 (doc_svec.len (& paths)))]
    (let
      [path : String (doc_svec.get (& paths) index "")]
      (doc_module_vec.push-ref!
        modules
        (doc_render.DocModule.Module
          (owned_view.compiler-owned-shared-view path)
          (doc_extract.doc-extract-file path)))
      unit)))

(define (doc-modules-from-package-sources [paths : doc_svec.Vec])
  (:cold) : doc_module_vec.Vec
  (let
    [modules : doc_module_vec.Vec
      (doc_module_vec.with-capacity (doc_svec.len (& paths)))]
    (doc-modules-from-package-sources-from paths (&mut modules))
    modules))

(define (doc-modules-from-package-sources-relative-from
  [paths : (& paths doc_svec.Vec)]
  [root : (& root str)]
  [modules : (&mut modules doc_module_vec.Vec)])
  (:cold) : unit
  (for [index (iterator.range 0 (doc_svec.len (& paths)))]
    (let
      [path : String (doc_svec.get (& paths) index "")]
      [relative : String
        (compiler_load.compiler-load-root-relative-path root path)]
      (doc_module_vec.push-ref!
        modules
        (doc_render.DocModule.Module
          relative
          (doc_extract.doc-extract-file path)))
      unit)))

(define (doc-modules-from-package-source-set
  [source-set : (& source-set package_source_core.PackageSourceSet)])
  (:cold) : doc_module_vec.Vec
  (let
    [root : String
      (compiler_load.compiler-load-normalize-path source-set.manifest-dir)]
    [modules : doc_module_vec.Vec
      (doc_module_vec.with-capacity (doc_svec.len (& source-set.sources)))]
    (doc-modules-from-package-sources-relative-from
      source-set.sources
      root
      (&mut modules))
    modules))

(define (doc-path-set-new)
  (:cold) : doc_path_map.Map
  (doc_path_map.with-capacity 64))

(define (doc-modules-from-paths-into
  [paths : ast.AstDeclPathList]
  [seen : (&mut seen doc_path_map.Map)]
  [modules : (&mut modules doc_module_vec.Vec)])
  (:cold) : unit
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) unit]
    [(Cons path rest)
      (let
        [rest : ast.AstDeclPathList rest]
        (if (doc_path_map.insert-if-absent-ref!
          seen
          (owned_view.compiler-owned-shared-view path)
          1)
          (begin
            (doc_module_vec.push-ref!
              modules
              (doc_render.DocModule.Module
                (owned_view.compiler-owned-shared-view path)
                (doc_extract.doc-extract-file path)))
            (doc-modules-from-paths-into rest seen modules))
          (doc-modules-from-paths-into rest seen modules)))]))

(define (doc-modules-from-paths [paths : ast.AstDeclPathList])
  (:cold) : doc_module_vec.Vec
  (let
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    [seen : doc_path_map.Map (doc-path-set-new)]
    (doc-modules-from-paths-into paths (&mut seen) (&mut modules))
    modules))

(define (doc-generated-modules-from-source-paths-into
  [load-state : compiler_load.CompilerLoadSessionState]
  [job-state : tc.TcJobState]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState]
  [paths : ast.AstDeclPathList]
  [seen : (&mut seen doc_path_map.Map)]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : doc_expand.ResultDocExpandedModules
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) (Ok (doc_module_vec.new))]
    [(Cons path rest)
      (let
        [rest : ast.AstDeclPathList rest]
        (if (doc_path_map.insert-if-absent-ref!
          seen
          (owned_view.compiler-owned-shared-view path)
          1)
          (let
            [docs : doc_extract.DocExtraction
              (doc_extract.doc-extract-file
                (owned_view.compiler-owned-shared-view path))]
            [head-modules
              (try
                (doc_expand.doc-expanded-generated-modules-from-source-docs-with-state-and-pools-and-intern-state
                  (owned_view.compiler-owned-shared-view load-state)
                  job-state
                  path
                  docs
                  (owned_view.compiler-owned-shared-view stdlib-roots)
                  pools
                  (owned_view.compiler-owned-shared-view intern-state)))]
            [tail-modules
              (try
                (doc-generated-modules-from-source-paths-into
                  load-state
                  job-state
                  pools
                  intern-state
                  rest
                  seen
                  stdlib-roots))]
            (Ok (doc_render.doc-module-list-append head-modules tail-modules)))
          (doc-generated-modules-from-source-paths-into
            load-state
            job-state
            pools
            intern-state
            rest
            seen
            stdlib-roots)))]))

(define (doc-generated-modules-from-source-paths
  [load-state : compiler_load.CompilerLoadSessionState]
  [job-state : tc.TcJobState]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : doc_expand.ResultDocExpandedModules
  (let
    [seen : doc_path_map.Map (doc-path-set-new)]
    (doc-generated-modules-from-source-paths-into
      load-state
      job-state
      pools
      intern-state
      paths
      (&mut seen)
      stdlib-roots)))

(define (doc-render-loaded-markdown
  [input-path : String]
  [paths : ast.AstDeclPathList]
  [generated-modules : doc_module_vec.Vec])
  (:cold) : String
  (let
    [modules : doc_module_vec.Vec
      (doc-modules-from-paths
        (ast.ast-decl-root-path-cons
          (owned_view.compiler-owned-shared-view input-path)
          paths))]
    [all-modules : doc_module_vec.Vec
      (doc_render.doc-module-list-append modules generated-modules)]
    (if (>
      (doc_render.doc-module-list-count
        (owned_view.compiler-owned-shared-view all-modules))
      1)
      (doc_render.doc-render-module-graph-markdown all-modules)
      (doc_render.doc-render-markdown (doc_extract.doc-extract-file input-path)))))

;; Compilation may elide unused dotted imports after reading their surfaces.
;; Documentation graphs instead describe the source's complete explicit import
;; closure, so temporarily make this loader session eager and restore its prior
;; mode before rendering or reporting a diagnostic.
(define (doc-load-file-with-all-import-paths
  [load-state : compiler_load.CompilerLoadSessionState]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState]
  [input-path : (& input-path str)]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : compiler_load.ResultCompilerLoadWithPaths
  (let
    [intern-state : ci.InternCompatState intern-state]
    (compiler_load.compiler-load-session-state-use-with-intern-state!
      load-state
      (owned_view.compiler-owned-shared-view intern-state))
    (ast.ast-node-pool-context-install! pools)
    (ci.intern-compat-state-install! intern-state)
    (let
      [lazy-mode : bool
        (compiler_load.compiler-load-session-state-lazy-import-mode-enabled?
          (& load-state))]
      [_eager : unit
        (compiler_load.compiler-load-session-state-lazy-import-mode-set-enabled!
          (owned_view.compiler-owned-shared-view load-state)
          false)]
      [loaded : compiler_load.ResultCompilerLoadWithPaths
        (compiler_load.compiler-load-file-with-paths-and-roots-cfg-with-pools
          (owned_view.compiler-owned-shared-view load-state)
          input-path
          (sym_i64_env.sym-i64-empty)
          (& stdlib-roots)
          (compiler_check_core.compiler-check-language-cfgs)
          pools)]
      [_publish : unit
        (begin
          ;; The stateful loader extends the explicit segmented context. Do not
          ;; overwrite it with the stale compatibility-global view on return;
          ;; publish the completed owner for the remaining legacy readers.
          (ast.ast-node-pool-context-install! pools)
          (ci.intern-compat-state-capture-from-globals! (&mut intern-state)))]
      [_restore : unit
        (compiler_load.compiler-load-session-state-lazy-import-mode-set-enabled!
          load-state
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
      (owned_view.compiler-owned-shared-view load-state)
      pools
      (owned_view.compiler-owned-shared-view intern-state)
      input-path
      (owned_view.compiler-owned-shared-view stdlib-roots))
      [(Ok decls paths _ _)
        (match (doc-generated-modules-from-source-paths
          (owned_view.compiler-owned-shared-view load-state)
          job-state
          pools
          (owned_view.compiler-owned-shared-view intern-state)
          (ast.ast-decl-root-path-cons
            (owned_view.compiler-owned-shared-view input-path)
            (owned_view.compiler-owned-shared-view paths))
          (owned_view.compiler-owned-shared-view stdlib-roots))
          [(Ok source-generated-modules)
            (let
              ;; Expansion from public source docs is authoritative and errors
              ;; above fail the command. Loaded graph expansion is best-effort:
              ;; synthetic graph docs can combine helper declarations from many
              ;; modules in ways normal source builds never do.
              [generated-modules : doc_module_vec.Vec
                (match (doc_expand.doc-expanded-generated-modules-from-loaded-decls-with-state-and-pools-and-intern-state
                  load-state
                  job-state
                  decls
                  (owned_view.compiler-owned-shared-view paths)
                  stdlib-roots
                  pools
                  intern-state)
                  [(Ok modules) modules]
                  [(Err _) (doc_module_vec.new)])]
              (doc-write-text
                output-path
                (doc-render-loaded-markdown
                  input-path
                  paths
                  (doc_render.doc-module-list-append
                    generated-modules
                    source-generated-modules)))
              (doc-print-wrote output-path)
              0)]
          [(Err message)
            (io.print-error message)
            1])]
      [(Err diag)
        (io.print-error
          (cdiag.compiler-diagnostic-render-tool-source (deref diag)))
        1])))

(define (doc-ensure-directory [path : String])
  (:cold) : bool
  (match (fs.try-mkdir-if-missing (& path))
    [(OkIoUnit) true]
    [(ErrIoUnit error)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolWrite)
          (str_cat.str-cat
            "doc: cannot create output directory '"
            path
            "': "
            (io.error-message error)
            "\n")))
      false]))

(define (doc-linux-graphical-session?)
  (:cold) : bool
  (let
    [display-name : String "DISPLAY"]
    [wayland-name : String "WAYLAND_DISPLAY"]
    (or
      (> (string.string-length (env.var-value (& display-name))) 0)
      (> (string.string-length (env.var-value (& wayland-name))) 0))))

(define (doc-windows-graphical-session?)
  (:cold) : bool
  (let
    [session-name : String "SESSIONNAME"]
    [terminal-name : String "WT_SESSION"]
    [session : String (env.var-value (& session-name))]
    (or
      (> (string.string-length (env.var-value (& terminal-name))) 0)
      (and
        (> (string.string-length session) 0)
        (not (string.eq session "Services"))))))

(define (doc-graphical-session?)
  (:cold) : bool
  (cfg windows (doc-windows-graphical-session?) (doc-linux-graphical-session?)))

(define (doc-open-program)
  (:cold) : String
  (let
    [name : String "TYPELISP_DOC_OPEN_PROGRAM"]
    (match (env.get (& name))
      [(EnvSomeString value) value]
      [(EnvNoString) (cfg windows "explorer.exe" "xdg-open")])))

(define (doc-open-generated-index [index-path : String] [display-path : String])
  (:cold) : unit
  (if (not (doc-graphical-session?))
    (cli_option.cli-tool-write-report
      (str_cat.str-cat "Open skipped; generated index: " display-path "\n"))
    (let
      [result : process.ResultProcessOutput
        (process.run
          (process.command
            (doc-open-program)
            (process.args-single
              (owned_view.compiler-owned-shared-view index-path))))]
      (if (process.result-success? result)
        (cli_option.cli-tool-write-report
          (str_cat.str-cat "Opened " display-path "\n"))
        (cli_option.cli-tool-write-report
          (str_cat.str-cat "Open failed; generated index: " display-path "\n"))))))

;: Implicit discovery can return an absolute ancestor path. Spell the index
;: relative to the current directory in status messages.
(define (doc-package-index-display-path
  [index-path : (& str)]
  [relative-index-path : (& str)]
  [manifest-dir : (& str)]
  [has-manifest : bool]) : String
  (if (or has-manifest (not (fs.path-absolute? index-path)))
    (string.copy index-path)
    (let
      [root : String (fs.path-normalize manifest-dir)]
      [cwd : String (fs.current-dir)]
      [suffix : String
        (compiler_load.compiler-load-root-relative-path (& root) (& cwd))]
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

(define (doc-generate-package-local-site
  [source-set : package_source_core.PackageSourceSet]
  [has-manifest : bool]
  [open? : bool]
  [_no-deps? : bool])
  (:cold) : i64
  (match (package_source_core.package-source-set-digest
    (owned_view.compiler-owned-shared-view source-set))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolRead)
          (str_cat.str-cat "doc: " message "\n")))
      1]
    [(Ok source-digest)
      (let
        [target-dir : String
          (fs.path-join-owned-pair
            (owned_view.compiler-owned-shared-view source-set.manifest-dir)
            "target")]
        [output-dir : String
          (fs.path-join-owned-pair
            (owned_view.compiler-owned-shared-view target-dir)
            "doc")]
        [relative-index-path : String
          (fs.path-join-many "target" "doc" "index.html")]
        [index-path : String
          (fs.path-join (& source-set.manifest-dir) (& relative-index-path))]
        [display-path : String
          (doc-package-index-display-path
            (& index-path)
            (& relative-index-path)
            (& source-set.manifest-dir)
            has-manifest)]
        [css-path : String
          (fs.path-join-owned-pair
            (owned_view.compiler-owned-shared-view output-dir)
            "typelisp-docs.css")]
        [client-path : String
          (fs.path-join-owned-pair
            (owned_view.compiler-owned-shared-view output-dir)
            "typelisp-docs.js")]
        [search-path : String
          (fs.path-join-owned-pair
            (owned_view.compiler-owned-shared-view output-dir)
            "typelisp-docs-search-index.js")]
        [manifest : compiler_load.CompilerPkgManifest
          (owned_view.compiler-owned-shared-view source-set.manifest)]
        [package-identity : String
          (doc_local_site.doc-local-site-package-identity
            (owned_view.compiler-owned-shared-view manifest.name)
            manifest.version)]
        [compiler-identity : String
          (build_identity.compiler-build-git-hash-shared-view)]
        [source-identity : String
          (doc_local_site.doc-local-site-source-identity source-digest)]
        [modules : doc_module_vec.Vec
          (doc-modules-from-package-source-set source-set)]
        (if (not (doc-ensure-directory target-dir))
          1
          (if (not (doc-ensure-directory output-dir))
            1
            (begin
              (doc-write-text css-path (doc_local_site.doc-local-site-css))
              (doc-write-text
                client-path
                (doc_local_site.doc-local-site-search-client))
              (doc-write-text
                search-path
                (doc_local_site.doc-local-site-search-index
                  compiler-identity
                  source-identity
                  package-identity
                  (owned_view.compiler-owned-shared-view modules)))
              (doc-write-text
                index-path
                (doc_local_site.doc-local-site-render-index
                  manifest.name
                  compiler-identity
                  source-identity
                  package-identity
                  modules))
              (doc-print-wrote (string.copy (& display-path)))
              (if open?
                (doc-open-generated-index index-path display-path)
                unit)
              0))))]))

(define (doc-generate-package
  [manifest-path : String]
  [has-manifest : bool]
  [output-path : DocMaybeString]
  [open? : bool]
  [no-deps? : bool])
  (:cold) : i64
  (match (package_source_core.package-source-discover-for
    "doc"
    manifest-path
    has-manifest)
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolDiscovery)
          (str_cat.str-cat message "\n")))
      1]
    [(Ok source-set)
      (match output-path
        [(Some out)
          (doc-write-text
            out
            (doc_render.doc-render-module-graph-markdown
              (doc-modules-from-package-sources source-set.sources)))
          (doc-print-wrote out)
          0]
        [(No)
          (doc-generate-package-local-site
            source-set
            has-manifest
            open?
            no-deps?)])]))

(define (doc-generate-html-file [input-path : String] [output-path : String])
  (:cold) : i64
  (let
    [source : String (cli_option.cli-tool-read-source (& input-path))]
    [html : String (doc_html.doc-html-render-source input-path source)]
    (doc-write-text output-path html)
    (doc-print-wrote output-path)
    0))

(define (doc-generate-html-module-graph
  [first-input : i64]
  [output-path : String])
  (:cold) : i64
  (let
    [modules : doc_module_vec.Vec
      (doc-read-modules first-input (- (io.arg-count) 1))]
    (doc-write-text output-path (doc_html.doc-html-render-module-graph modules))
    (doc-print-wrote output-path)
    0))

(define (doc-test-file [input-path : String] [stdlib-roots : doc_svec.Vec])
  (:cold) : i64
  (doc-test-print-file-report
    (doc_test.doc-test-run-file-with-roots input-path stdlib-roots)))

(define (doc-test-print-file-report [report : doc_test.DocTestRunReport])
  (:cold) : i64
  (let
    [advisories : String (doc_test.doc-test-run-report-advisories (& report))]
    (when
      (> (string.string-length (& advisories)) 0)
      (io.print-error advisories))
    (if (doc_test.doc-test-run-report-ok?
      (owned_view.compiler-owned-shared-view report))
      (cli_option.cli-tool-write-report
        (str_cat.str-cat
          (doc_test.doc-test-run-report-render
            (owned_view.compiler-owned-shared-view report))
          "\n"))
      (io.print-error
        (doc_test.doc-test-run-report-render
          (owned_view.compiler-owned-shared-view report))))
    (doc_test.doc-test-run-report-status report)))

(define (doc-modules-from-input-paths-before-last
  [paths : (& paths doc_svec.Vec)]
  [index : i64]
  [last-index : i64])
  (:cold) : doc_module_vec.Vec
  (let
    [modules : doc_module_vec.Vec
      (doc_module_vec.with-capacity (- last-index index))]
    (for [i (iterator.range index last-index)]
      (let
        [path : String (doc_svec.get (& paths) i "")]
        (doc_module_vec.push-ref!
          (&mut modules)
          (doc_render.DocModule.Module
            (owned_view.compiler-owned-shared-view path)
            (doc_extract.doc-extract-file path)))))
    modules))

(define (doc-generate-module-graph-from-input-paths [paths : doc_svec.Vec])
  (:cold) : i64
  (let
    [output-path : String (doc_svec.last (& paths) "")]
    [modules : doc_module_vec.Vec
      (doc-modules-from-input-paths-before-last
        paths
        0
        (- (doc_svec.len (& paths)) 1))]
    (doc-write-text
      output-path
      (doc_render.doc-render-module-graph-markdown modules))
    (doc-print-wrote output-path)
    0))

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
  [batch-list : DocMaybeString])
  (:cold) : ResultDocTestCliConfig
  (when
    (and
      options.has-profile
      (or
        (not (doc_svec.is-empty? (& input-paths)))
        (match (& batch-list)
          [(Some _) true]
          [_ false])))
    (return (Err (string.copy (& cli_option.cli-package-profile-mode-error)))))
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
                (Ok (File paths options.stdlib-roots)))])))]
    [(No)
      (cond
        [doc-test-prefix-cache-stats
          (Err "doc: --prefix-cache-stats requires --batch")]
        [(doc_svec.is-empty? (& input-paths))
          (Ok (DocTestCliConfig.Package manifest-path has-manifest options))]
        [has-manifest
          (Err "doc: cannot combine input paths with --manifest-path")]
        [else (Ok (File input-paths options.stdlib-roots))])]))

(define (doc-test-config-from [base : i64] [count : i64])
  (:cold) : ResultDocTestCliConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "doc"
        (str_cat.str-cat
          "--stdlib-root <dir> --manifest-path <file> --batch <file> --prefix-cache-stats"
          (cli_option.cli-package-profile-options))
        (+ base 1)
        count)]
    [input-paths : doc_svec.Vec (doc_svec.new)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [batch-list : DocMaybeString (No)]
    (set! doc-test-prefix-cache-stats false)
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-package-profile-option! (&mut options) (&mut args))
          unit]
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
        [(string.eq args.name "--prefix-cache-stats")
          (set! doc-test-prefix-cache-stats true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "doc: unknown flag ")]
        [else
          (doc_svec.push-ref! (&mut input-paths) (string.copy (& args.arg)))]))
    (if args.failed
      (Err args.error)
      (doc-test-config-finish
        input-paths
        manifest-path
        has-manifest
        options
        batch-list))))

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
              (str_cat.str-cat
                "--- "
                (owned_view.compiler-owned-shared-view input-path)
                "\n"))
            unit)
          (doc-test-file
            input-path
            (owned_view.compiler-owned-shared-view stdlib-roots)))]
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

(define (doc-test-package-link-inputs
  [manifest-path : (& str)]
  [manifest : compiler_load.CompilerPkgManifest]
  [profile : pkg_profile.PackageProfile]
  [target : be_state.CompilerBackendTarget])
  (:cold) : build_run_core.ResultSourceToolLinkInputs
  (let
    [path : String
      (build_cli_core.build-package-normalize-manifest-path
        (string.copy manifest-path))]
    [manifest-inputs : build_run_core.SourceToolLinkInputs
      (build_cli_core.build-package-manifest-link-inputs
        (& manifest.link)
        (compiler_load.compiler-load-dirname (string.copy (& path)))
        (build_cli_core.build-package-link-owner
          (string.copy (& manifest.name))
          (string.copy (& path)))
        target)]
    [declared-deps : compiler_load.CompilerPkgDeps
      (compiler_load.clone-compiler-pkg-deps (& manifest.deps))]
    [resolved
      (try
        (build_cli_core.build-package-resolve-manifest-deps
          (string.copy (& path))
          manifest
          (build_cli_core.BuildPackageLockPolicy.Default)))]
    [graph
      (try
        (build_cli_core.build-package-dependency-graph
          path
          (& declared-deps)
          (& resolved.deps)))]
    [dep-inputs
      (try
        (build_cli_core.build-package-graph-link-inputs
          graph.order
          profile
          target))]
    (Ok
      (build_run_core.source-tool-link-inputs-merge-with
        manifest-inputs
        dep-inputs
        false))))

(define (doc-test-package
  [manifest-path : String]
  [has-manifest : bool]
  [cli-options : cli_option.CliCompileOptions])
  (:cold) : i64
  (match (package_source_core.package-source-discover-for
    "doc"
    manifest-path
    has-manifest)
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (ToolDiscovery)
          (str_cat.str-cat message "\n")))
      1]
    [(Ok source-set)
      (let
        [target : target_cfg.CompilerTargetCfg
          (compiler_load.compiler-pkg-graph-target
            (& source-set.manifest.settings)
            (& cli-options))]
        [options : cli_option.CliCompileOptions
          (compiler_load.compiler-pkg-resolve-compile-options
            (& source-set.manifest.settings)
            (& source-set.manifest-dir)
            (target_cfg.clone-compiler-target-cfg (& target))
            (& cli-options))]
        (match (build_run_core.source-tool-build-package-deps-only!
          (& source-set.manifest-path)
          (target_cfg.clone-compiler-target-cfg (& target))
          (& cli-options)
          (& source-set.manifest.deps))
          [(Err message)
            (io.print-error
              (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message))
            1]
          [(Ok)
            (compiler_load.compiler-load-session-set-package-profile!
              (compiler_load.compiler-load-serial-test-session-state)
              (pkg_profile.clone-package-profile (& options.profile)))
            (let
              [name : String (string.copy (& source-set.manifest.name))]
              [deps : compiler_load.CompilerPkgDeps
                (compiler_load.clone-compiler-pkg-deps
                  (& source-set.manifest.deps))]
              [backend-target : be_state.CompilerBackendTarget
                (build_run_core.source-tool-backend-target
                  (target_cfg.clone-compiler-target-cfg (& target)))]
              (match (doc-test-package-link-inputs
                (& source-set.manifest-path)
                source-set.manifest
                (pkg_profile.clone-package-profile (& options.profile))
                (be_state.clone-compiler-backend-target (& backend-target)))
                [(Err message)
                  (io.print-error
                    (cdiag.compiler-diagnostic-tool-message
                      (ToolDiscovery)
                      message))
                  1]
                [(Ok link-inputs)
                  (let
                    [saved-debug : bool (ir.compiler-debug-info-enabled?)]
                    (ir.compiler-debug-info-set-enabled! options.debug)
                    (let
                      [status : i64
                        (doc-test-package-files-from
                          source-set.sources
                          options.stdlib-roots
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
                                      (& target))
                                    (& options.cfgs)
                                    options.debug)
                                  (compiler_load.compiler-pkg-graph-cfgs
                                    target
                                    (& cli-options.cfgs)
                                    cli-options.debug)
                                  cli-options.stdlib-roots)
                                link-inputs)))
                          0)]
                      (ir.compiler-debug-info-set-enabled! saved-debug)
                      status))]))]))]))

(define (doc-default-config-finish
  [input-paths : doc_svec.Vec]
  [output-path : DocMaybeString]
  [manifest-path : String]
  [has-manifest : bool]
  [open? : bool]
  [no-deps? : bool]
  [stdlib-roots : doc_svec.Vec])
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
        [else (Ok (Explicit input-paths output-path stdlib-roots))])]
    [else
      (match output-path
        [(Some out)
          (if open?
            (Err "doc: --open requires local HTML site output; omit -o")
            (Ok (Package manifest-path has-manifest (Some out) false no-deps?)))]
        [(No) (Ok (Package manifest-path has-manifest (No) open? no-deps?))])]))

(define (doc-default-config-from [base : i64] [count : i64])
  (:cold) : ResultDocDefaultCliConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "doc"
        (str_cat.str-cat
          "--stdlib-root <dir> -o <out.md> --manifest-path <file> --open --no-deps"
          (cli_option.cli-package-profile-options))
        base
        count)]
    [input-paths : doc_svec.Vec (doc_svec.new)]
    [output-path : DocMaybeString (No)]
    [manifest-path : String ""]
    [open? : bool false]
    [no-deps? : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-package-profile-option! (&mut options) (&mut args))
          unit]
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
    (if args.failed
      (Err args.error)
      (doc-default-config-finish
        input-paths
        output-path
        (string.copy (& manifest-path))
        (not (string.eq manifest-path ""))
        open?
        no-deps?
        options.stdlib-roots))))

(define (doc-invalid-args)
  (:cold) : i64
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected input and output paths"))
  1)

(define (doc-invalid-load-args)
  (:cold) : i64
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected --load input and output paths"))
  1)

(define (doc-invalid-html-args)
  (:cold) : i64
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (ToolUsage)
      "doc: expected --html input and output paths"))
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

;; The doc subcommands below take a `base` offset: `base` is the index of the
;; command-kind argument, so kind-relative arguments are at `base+1`, `base+2`,
;; ... The unified dispatcher passes base=2.
(define (doc-main-test [base : i64])
  (:cold) : i64
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-disable!)
  (match (doc-test-config-from base (io.arg-count))
    [(Ok config)
      (match config
        [(File input-paths stdlib-roots)
          (let
            [status : i64
              (begin
                (if doc-test-prefix-cache-stats
                  (tc.tc-prefix-snapshot-cache-clear!)
                  unit)
                (doc-test-files
                  input-paths
                  stdlib-roots
                  (> (doc_svec.len (& input-paths)) 1)
                  0))]
            (if doc-test-prefix-cache-stats
              (tc.tc-prefix-snapshot-cache-print-stats "doc-test-batch")
              unit)
            status)]
        [(Package manifest-path has-manifest options)
          (doc-test-package manifest-path has-manifest options)])]
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(ReadError message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolRead) message))
      1]))

(define (doc-main-html [base : i64])
  (:cold) : i64
  (if (= (io.arg-count) (+ base 3))
    (doc-generate-html-file (io.arg (+ base 1)) (io.arg (+ base 2)))
    (if (> (io.arg-count) (+ base 3))
      (doc-generate-html-module-graph (+ base 1) (io.arg (- (io.arg-count) 1)))
      (doc-invalid-html-args))))

(define (doc-main-load [base : i64])
  (:cold) : i64
  (if (< (io.arg-count) (+ base 3))
    (doc-invalid-load-args)
    (let
      [args : cli_option.CliArgs
        (cli_option.cli-args
          "doc"
          "--stdlib-root <dir>"
          (+ base 3)
          (io.arg-count))]
      [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
      (while (cli_option.cli-args-next! (&mut args))
        (unless
          (cli_option.cli-compile-option! (&mut options) (&mut args))
          (cli_option.cli-args-fail-arg! (&mut args) "doc: unknown argument ")))
      (if args.failed
        (begin
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message (ToolUsage) args.error))
          1)
        (doc-generate-loaded-file
          (io.arg (+ base 1))
          (io.arg (+ base 2))
          options.stdlib-roots)))))

(define (doc-main-default [base : i64])
  (:cold) : i64
  (match (doc-default-config-from base (io.arg-count))
    [(Ok config)
      (match config
        [(Explicit input-paths output-path stdlib-roots)
          (doc-run-explicit-default input-paths output-path stdlib-roots)]
        [(Package manifest-path has-manifest output-path open? no-deps?)
          (doc-generate-package
            manifest-path
            has-manifest
            output-path
            open?
            no-deps?)])]
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]))

(define (doc-main-dispatch [kind : i64] [base : i64])
  (:cold) : i64
  (match kind
    [1 (doc-main-test base)]
    [2 (doc-main-html base)]
    [3 (doc-main-load base)]
    [_ (doc-main-default base)]))

;; Run the `doc` command; `start` is the index of the command-kind argument.
(define (doc-run-from [start : i64] [count : i64])
  (:cold) : i64
  (if (< count (+ start 1))
    (doc-main-default start)
    (doc-main-dispatch (doc-command-kind (io.arg start)) start)))